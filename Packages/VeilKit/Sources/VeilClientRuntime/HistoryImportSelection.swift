import Foundation
import VeilProtocol

/// The project and source being browsed are independent of the import queue.
public struct HistoryImportSelection: Sendable {
    public enum Scope: Hashable, Sendable {
        case all, selected, project(String)
    }

    public enum Filter: Hashable, Sendable {
        case all, source(HistorySource), other

        public static let primary: [Self] = [
            .source(.codexDesktop), .source(.codexCLI), .source(.claudeDesktop), .source(.claudeCLI)
        ]

        public init(_ item: VPImportedSessionCandidate) {
            if let source = HistorySource(rawValue: item.source), source.client != .other {
                self = .source(source)
            } else {
                self = .other
            }
        }
    }

    public struct Project: Identifiable, Sendable {
        public var id: String { path }
        public let path: String
        public let sessions: [VPImportedSessionCandidate]
    }

    public private(set) var sessions: [VPImportedSessionCandidate] = []
    public private(set) var selected: Set<String> = []
    public private(set) var scope: Scope = .all
    public var filter: Filter = .all
    public var query = ""
    public var newestFirst = true
    private var imported: Set<String> = []

    public init() {}

    public mutating func load(_ items: [VPImportedSessionCandidate]) {
        sessions = items.filter { !imported.contains($0.sessionID) }
        selected.formIntersection(sessions.map(\.sessionID))
        if case let .project(path) = scope, !sessions.contains(where: { $0.projectPath == path }) {
            browse(.all)
        } else if scope == .selected && selected.isEmpty {
            browse(.all)
        }
    }

    public mutating func browse(_ scope: Scope) {
        self.scope = scope
        query = ""
        filter = .all
    }

    /// Keep like-named repositories in different directories separate.
    public var projects: [Project] {
        var paths = Set<String>()
        let grouped = Dictionary(grouping: sessions, by: \.projectPath)
        return sessions.compactMap {
            let path = $0.projectPath
            guard paths.insert(path).inserted else { return nil }
            return Project(path: path, sessions: grouped[path] ?? [])
        }
    }

    public var scoped: [VPImportedSessionCandidate] {
        switch scope {
        case .all: sessions
        case .selected: queued
        case let .project(path): sessions.filter { $0.projectPath == path }
        }
    }

    public var queued: [VPImportedSessionCandidate] {
        sessions.filter { selected.contains($0.sessionID) }
    }

    public var matching: [VPImportedSessionCandidate] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return scoped }
        return scoped.filter { item in
            item.title.localizedStandardContains(term) || item.projectPath.localizedStandardContains(term)
                || item.preview.contains { $0.text.localizedStandardContains(term) }
        }
    }

    public var visible: [VPImportedSessionCandidate] {
        let items = matching.filter { filter == .all || Filter($0) == filter }
        return newestFirst ? items : items.reversed()
    }

    public mutating func toggle(_ ids: Set<String>) {
        if ids.isSubset(of: selected) {
            selected.subtract(ids)
        } else {
            selected.formUnion(ids)
        }
        if selected.isEmpty && scope == .selected { browse(.all) }
    }

    public mutating func didImport(_ ids: [String]) {
        imported.formUnion(ids)
        load(sessions)
    }
}

extension VPImportedSessionCandidate {
    public var historySource: HistorySource? { HistorySource(rawValue: source) }

    public func canImport(using drivers: Set<String>) -> Bool {
        guard let driver = historySource?.driver else { return false }
        return drivers.contains(driver)
    }
}
