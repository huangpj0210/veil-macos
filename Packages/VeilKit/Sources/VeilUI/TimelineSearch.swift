import Observation
import SwiftUI
import VeilProtocol

/// Case-insensitive in-thread search across timeline messages, tool calls, commands, plans, and notices.
public enum TimelineSearch {
    public static func matchingRowIDs(in rows: [TimelineRow], query: String, workspaceRoot: String? = nil) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let locale = Locale.current
        return rows.compactMap { row in
            matches(row, needle: needle, workspaceRoot: workspaceRoot, locale: locale) ? row.id : nil
        }
    }

    public static func matches(_ row: TimelineRow, needle: String, workspaceRoot: String? = nil, locale: Locale = .current) -> Bool {
        switch row {
        case let .user(item):
            return contains(item.text, needle, locale: locale)
                || item.attachments.contains { contains($0.fileName, needle, locale: locale) }
        case let .assistant(item):
            return contains(item.text, needle, locale: locale)
        case let .activity(group):
            return group.items.contains { itemMatches($0, needle: needle, workspaceRoot: workspaceRoot, locale: locale) }
        case let .plan(item):
            return contains(item.plan.explanation, needle, locale: locale)
                || item.plan.steps.contains { contains($0.text, needle, locale: locale) }
        case let .notice(item):
            if item.kind == .error, item.hasError {
                return contains(VeilLabels.error(item.error), needle, locale: locale)
            }
            return contains(NoticeRowView.text(item.notice, status: item.status), needle, locale: locale)
        case .agentSwitch:
            return false
        }
    }

    private static func itemMatches(_ item: VPItem, needle: String, workspaceRoot: String?, locale: Locale) -> Bool {
        switch item.kind {
        case .reasoning:
            return contains(item.text, needle, locale: locale)
        case .command:
            return contains(item.command.command, needle, locale: locale)
                || contains(item.command.outputSummary, needle, locale: locale)
        case .fileChange:
            return item.fileChanges.contains { contains($0.path, needle, locale: locale) }
        case .toolCall:
            let label = ToolCallPresentation.label(for: item.toolCall, status: item.status, workspaceRoot: workspaceRoot)
            return contains(label, needle, locale: locale)
                || contains(item.toolCall.tool, needle, locale: locale)
                || contains(item.toolCall.server, needle, locale: locale)
                || contains(item.toolCall.argumentsSummary, needle, locale: locale)
                || contains(item.toolCall.resultSummary, needle, locale: locale)
        case .webSearch:
            return contains(item.text, needle, locale: locale)
        default:
            return false
        }
    }

    private static func contains(_ haystack: String, _ needle: String, locale: Locale) -> Bool {
        !haystack.isEmpty && haystack.range(of: needle, options: .caseInsensitive, locale: locale) != nil
    }
}

/// Keeps in-thread find state outside SwiftUI's timeline body so streaming deltas only
/// re-evaluate changed rows and never subscribe the parent timeline to `Row.value`.
@MainActor @Observable
public final class TimelineFindController {
    private static let asyncScanThreshold = 128

    public private(set) var isOpen = false
    public var query = ""
    public private(set) var matches: [String] = []
    public private(set) var currentIndex = 0

    @ObservationIgnored private var activeNeedle = ""
    @ObservationIgnored private var activeWorkspaceRoot: String?
    @ObservationIgnored private var activeLocale = Locale.current
    @ObservationIgnored private var evaluatedVersions: [String: UInt64] = [:]
    @ObservationIgnored private var matchedRowIDs: Set<String> = []
    @ObservationIgnored private var orderedRowIDs: [String] = []
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDirtyRows: [String: (version: UInt64, value: TimelineRow)] = [:]

    public init() {}

    public func open(presentation: TimelinePresentation, workspaceRoot: String?) {
        isOpen = true
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            setQuery(query, presentation: presentation, workspaceRoot: workspaceRoot)
        }
    }

    public func close() {
        scanTask?.cancel()
        scanTask = nil
        scanGeneration &+= 1
        isOpen = false
        query = ""
        matches = []
        currentIndex = 0
        clearCaches()
    }

    public func setQuery(
        _ newQuery: String,
        presentation: TimelinePresentation,
        workspaceRoot: String?,
        preserveAnchor: Bool = false,
        onFirstMatch: ((String) -> Void)? = nil
    ) {
        if query != newQuery { query = newQuery }
        let needle = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOpen, !needle.isEmpty else {
            scanTask?.cancel()
            scanTask = nil
            scanGeneration &+= 1
            clearCaches()
            if !matches.isEmpty { matches = [] }
            if currentIndex != 0 { currentIndex = 0 }
            return
        }
        if !preserveAnchor, needle == activeNeedle, workspaceRoot == activeWorkspaceRoot,
           scanTask == nil, !evaluatedVersions.isEmpty || presentation.rows.isEmpty {
            return
        }

        let anchorID = preserveAnchor && matches.indices.contains(currentIndex) ? matches[currentIndex] : nil
        scanTask?.cancel()
        scanTask = nil
        scanGeneration &+= 1
        let gen = scanGeneration
        let locale = Locale.current
        activeNeedle = needle
        activeWorkspaceRoot = workspaceRoot
        activeLocale = locale
        pendingDirtyRows.removeAll()

        let snapshot = presentation.rows.map { (id: $0.id, version: $0.version, value: $0.unobservedValue) }
        orderedRowIDs = snapshot.map(\.id)

        if snapshot.count <= Self.asyncScanThreshold {
            var nextVersions: [String: UInt64] = [:]
            var nextMatched: Set<String> = []
            var nextMatches: [String] = []
            nextVersions.reserveCapacity(snapshot.count)
            for entry in snapshot {
                nextVersions[entry.id] = entry.version
                if TimelineSearch.matches(entry.value, needle: needle, workspaceRoot: workspaceRoot, locale: locale) {
                    nextMatched.insert(entry.id)
                    nextMatches.append(entry.id)
                }
            }
            evaluatedVersions = nextVersions
            matchedRowIDs = nextMatched
            publishMatches(nextMatches, anchorID: anchorID, onFirstMatch: preserveAnchor ? nil : onFirstMatch)
            return
        }

        let worker = Task.detached(priority: .userInitiated) {
            Self.scanRows(snapshot, needle: needle, workspaceRoot: workspaceRoot, locale: locale)
        }
        scanTask = Task { [weak self] in
            let scanned = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, let (nextVersions, nextMatched) = scanned,
                  !Task.isCancelled, self.scanGeneration == gen, self.isOpen else {
                return
            }
            self.scanTask = nil
            self.evaluatedVersions = nextVersions
            self.matchedRowIDs = nextMatched
            if !self.pendingDirtyRows.isEmpty {
                let pending = self.pendingDirtyRows
                self.pendingDirtyRows.removeAll()
                for (id, entry) in pending where self.evaluatedVersions[id] != entry.version {
                    self.evaluatedVersions[id] = entry.version
                    if TimelineSearch.matches(entry.value, needle: needle, workspaceRoot: workspaceRoot, locale: locale) {
                        self.matchedRowIDs.insert(id)
                    } else {
                        self.matchedRowIDs.remove(id)
                    }
                }
            }
            let nextMatches = self.orderedRowIDs.filter { self.matchedRowIDs.contains($0) }
            self.publishMatches(nextMatches, anchorID: anchorID, onFirstMatch: preserveAnchor ? nil : onFirstMatch)
        }
    }

    nonisolated private static func scanRows(
        _ snapshot: [(id: String, version: UInt64, value: TimelineRow)],
        needle: String,
        workspaceRoot: String?,
        locale: Locale
    ) -> ([String: UInt64], Set<String>)? {
        var nextVersions: [String: UInt64] = [:]
        var nextMatched: Set<String> = []
        nextVersions.reserveCapacity(snapshot.count)
        for entry in snapshot {
            if Task.isCancelled { return nil }
            nextVersions[entry.id] = entry.version
            if TimelineSearch.matches(entry.value, needle: needle, workspaceRoot: workspaceRoot, locale: locale) {
                nextMatched.insert(entry.id)
            }
        }
        return Task.isCancelled ? nil : (nextVersions, nextMatched)
    }

    public func applyPatchedRows(_ changedRows: [TimelinePresentation.Row], workspaceRoot: String?) {
        guard isOpen, !activeNeedle.isEmpty else { return }
        if scanTask != nil {
            for row in changedRows {
                pendingDirtyRows[row.id] = (row.version, row.unobservedValue)
            }
            return
        }
        var membershipChanged = false
        for row in changedRows {
            let id = row.id
            let version = row.version
            guard evaluatedVersions[id] != version else { continue }
            evaluatedVersions[id] = version
            let didMatch = TimelineSearch.matches(row.unobservedValue, needle: activeNeedle, workspaceRoot: workspaceRoot, locale: activeLocale)
            if didMatch {
                if matchedRowIDs.insert(id).inserted { membershipChanged = true }
            } else {
                if matchedRowIDs.remove(id) != nil { membershipChanged = true }
            }
        }
        guard membershipChanged else { return }
        let anchorID = matches.indices.contains(currentIndex) ? matches[currentIndex] : nil
        let nextMatches = orderedRowIDs.filter { matchedRowIDs.contains($0) }
        publishMatches(nextMatches, anchorID: anchorID, onFirstMatch: nil)
    }

    public func applyRebuiltPresentation(_ presentation: TimelinePresentation, workspaceRoot: String?) {
        guard isOpen, !activeNeedle.isEmpty else { return }
        if workspaceRoot != activeWorkspaceRoot || scanTask != nil {
            setQuery(query, presentation: presentation, workspaceRoot: workspaceRoot, preserveAnchor: true)
            return
        }
        let rows = presentation.rows
        var nextVersions: [String: UInt64] = [:]
        var nextMatched: Set<String> = []
        var nextOrderedIDs: [String] = []
        var nextMatches: [String] = []
        nextVersions.reserveCapacity(rows.count)
        nextOrderedIDs.reserveCapacity(rows.count)
        nextMatched.reserveCapacity(matchedRowIDs.count)

        for row in rows {
            let id = row.id
            let version = row.version
            nextOrderedIDs.append(id)
            nextVersions[id] = version
            let isMatch: Bool
            if evaluatedVersions[id] == version {
                isMatch = matchedRowIDs.contains(id)
            } else {
                isMatch = TimelineSearch.matches(row.unobservedValue, needle: activeNeedle, workspaceRoot: workspaceRoot, locale: activeLocale)
            }
            if isMatch {
                nextMatched.insert(id)
                nextMatches.append(id)
            }
        }
        orderedRowIDs = nextOrderedIDs
        evaluatedVersions = nextVersions
        matchedRowIDs = nextMatched
        if nextMatches != matches {
            let anchorID = matches.indices.contains(currentIndex) ? matches[currentIndex] : nil
            publishMatches(nextMatches, anchorID: anchorID, onFirstMatch: nil)
        }
    }

    /// Wait out a background scan, including a replacement started by a
    /// concurrent snapshot. Never move selection for an abandoned search.
    public func selectNewMatch(excluding known: Set<String>, query expected: String) async -> String? {
        while let scanTask, isOpen, query == expected, !Task.isCancelled { await scanTask.value }
        guard isOpen, query == expected, !Task.isCancelled,
              let index = matches.lastIndex(where: { !known.contains($0) }) else { return nil }
        currentIndex = index
        return matches[index]
    }

    public func step(_ delta: Int) -> String? {
        guard !matches.isEmpty else { return nil }
        let count = matches.count
        let wrapped = ((currentIndex + delta) % count + count) % count
        currentIndex = wrapped
        return matches[wrapped]
    }

    private func publishMatches(_ nextMatches: [String], anchorID: String?, onFirstMatch: ((String) -> Void)?) {
        matches = nextMatches
        if let anchorID, let preservedIndex = nextMatches.firstIndex(of: anchorID) {
            currentIndex = preservedIndex
        } else if nextMatches.isEmpty {
            currentIndex = 0
        } else if anchorID != nil {
            currentIndex = min(currentIndex, nextMatches.count - 1)
        } else {
            currentIndex = 0
            if let first = nextMatches.first {
                onFirstMatch?(first)
            }
        }
    }

    private func clearCaches() {
        activeNeedle = ""
        activeWorkspaceRoot = nil
        evaluatedVersions.removeAll()
        matchedRowIDs.removeAll()
        orderedRowIDs.removeAll()
        pendingDirtyRows.removeAll()
    }
}

/// Compact floating find bar (`⌘F`) for jumping across matches inside a thread timeline.
public struct TimelineFindBar: View {
    @Binding var query: String
    let matchCount: Int
    let currentIndex: Int
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void
    @FocusState private var focused: Bool

    public init(query: Binding<String>, matchCount: Int, currentIndex: Int,
                onPrevious: @escaping () -> Void, onNext: @escaping () -> Void, onClose: @escaping () -> Void) {
        _query = query
        self.matchCount = matchCount
        self.currentIndex = currentIndex
        self.onPrevious = onPrevious
        self.onNext = onNext
        self.onClose = onClose
    }

    private var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var counterText: String {
        guard hasQuery else { return "" }
        return matchCount > 0 ? "\(currentIndex + 1)/\(matchCount)" : "0/0"
    }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.tertiaryText)
            TextField(VeilLabels.string("timeline.find.placeholder"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .frame(width: 170)
                .focused($focused)
                .onSubmit { onNext() }
            if !counterText.isEmpty {
                Text(verbatim: counterText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(matchCount > 0 ? VeilTheme.secondaryText : VeilTheme.tertiaryText)
                    .monospacedDigit()
            }
            Button(action: onPrevious) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)
            .help(Text("timeline.find.previous", bundle: .module))
            .accessibilityLabel(Text("timeline.find.previous", bundle: .module))

            Button(action: onNext) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)
            .help(Text("timeline.find.next", bundle: .module))
            .accessibilityLabel(Text("timeline.find.next", bundle: .module))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("timeline.find.close", bundle: .module))
            .accessibilityLabel(Text("timeline.find.close", bundle: .module))
        }
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        .onAppear { focused = true }
        .onExitCommand { onClose() }
    }
}
