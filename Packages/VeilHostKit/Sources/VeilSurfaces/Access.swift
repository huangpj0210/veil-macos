import Foundation
import os
import VeilEngine

/// Host/project policy for agent use of host-owned surfaces (SRF-08).
public enum SurfaceAccessMode: String, Codable, Sendable, CaseIterable {
    case ask
    case allow
    case deny

    public init?(_ raw: String?) {
        guard let raw else { return nil }
        self.init(rawValue: raw)
    }
}

public struct SurfaceAccessModes: Codable, Sendable, Equatable {
    public var browser: SurfaceAccessMode
    public var device: SurfaceAccessMode

    public init(browser: SurfaceAccessMode = .ask, device: SurfaceAccessMode = .ask) {
        self.browser = browser
        self.device = device
    }

    public static let `default` = SurfaceAccessModes()

    public func mode(_ kind: SurfaceAccessKind) -> SurfaceAccessMode {
        switch kind {
        case .browser: browser
        case .device: device
        }
    }
}

/// Resolves host and project settings. Project configuration may only narrow
/// the host setting: it is checked into the repository and must never become a
/// way to bypass the person's first-use confirmation on this host.
public enum SurfaceAccessResolution: Sendable, Equatable {
    case ask
    case allow
    case deny

    public static func resolve(host: SurfaceAccessMode, project: SurfaceAccessMode?) -> SurfaceAccessResolution {
        if host == .deny || project == .deny { return .deny }
        if host == .ask || project == .ask { return .ask }
        return .allow
    }
}

/// A single persisted surface consent record on the host (SRF-08).
public struct SurfaceAccessGrantRecord: Sendable, Equatable {
    public let kind: SurfaceAccessKind
    public let scope: String
    public let grantedAt: String
}

/// First-use consent remembered on this host. Keys are scoped to a project
/// when there is one, and to the workspace otherwise, so one project's yes
/// never becomes another project's yes.
public final class SurfaceAccessStore: Sendable {
    public static let modesKey = "surface.access.modes"
    public static let grantsKey = "surface.access.grants"

    let store: EngineStore
    private let lock = OSAllocatedUnfairLock()

    public init(store: EngineStore) { self.store = store }

    public func modes() -> SurfaceAccessModes {
        lock.withLock {
            (try? store.setting(Self.modesKey, as: SurfaceAccessModes.self)) ?? .default
        }
    }

    public func setModes(_ modes: SurfaceAccessModes) throws {
        try lock.withLock {
            try store.setSetting(Self.modesKey, modes)
        }
    }

    public static func scope(projectID: ProjectID?, workspacePath: String?, threadID: ThreadID? = nil) -> String {
        if let projectID { return "project:\(projectID.rawValue)" }
        if let workspacePath, !workspacePath.isEmpty {
            let resolved = URL(fileURLWithPath: workspacePath).resolvingSymlinksInPath().path
            return "workspace:\(resolved)"
        }
        if let threadID { return "thread:\(threadID.rawValue)" }
        return "thread:ephemeral:\(UUID().uuidString)"
    }

    public static func grantKey(kind: SurfaceAccessKind, scope: String) -> String { "\(kind.rawValue):\(scope)" }

    public func hasGrant(kind: SurfaceAccessKind, scope: String) -> Bool {
        lock.withLock {
            grantsLocked()[Self.grantKey(kind: kind, scope: scope)] != nil
        }
    }

    public func grant(kind: SurfaceAccessKind, scope: String) {
        lock.withLock {
            var all = grantsLocked()
            all[Self.grantKey(kind: kind, scope: scope)] = ISO8601DateFormatter().string(from: Date())
            try? store.setSetting(Self.grantsKey, all)
        }
    }

    public func allGrants() -> [SurfaceAccessGrantRecord] {
        lock.withLock {
            grantsLocked().compactMap { key, grantedAt -> SurfaceAccessGrantRecord? in
                guard let colon = key.firstIndex(of: ":") else { return nil }
                let kindRaw = String(key[..<colon])
                let scope = String(key[key.index(after: colon)...])
                guard let kind = SurfaceAccessKind(rawValue: kindRaw), !scope.isEmpty else { return nil }
                return SurfaceAccessGrantRecord(kind: kind, scope: scope, grantedAt: grantedAt)
            }
            .sorted {
                if $0.grantedAt != $1.grantedAt { return $0.grantedAt > $1.grantedAt }
                if $0.scope != $1.scope { return $0.scope < $1.scope }
                return $0.kind.rawValue < $1.kind.rawValue
            }
        }
    }

    public func revoke(kind: SurfaceAccessKind, scope: String) {
        lock.withLock {
            var all = grantsLocked()
            if all.removeValue(forKey: Self.grantKey(kind: kind, scope: scope)) != nil {
                try? store.setSetting(Self.grantsKey, all)
            }
        }
    }

    public func revokeScope(_ scope: String) {
        lock.withLock {
            var all = grantsLocked()
            let keys = SurfaceAccessKind.allCases.map { Self.grantKey(kind: $0, scope: scope) }
            var removed = false
            for key in keys where all.removeValue(forKey: key) != nil {
                removed = true
            }
            if removed {
                try? store.setSetting(Self.grantsKey, all)
            }
        }
    }

    func grants() -> [String: String] {
        lock.withLock { grantsLocked() }
    }

    private func grantsLocked() -> [String: String] {
        (try? store.setting(Self.grantsKey, as: [String: String].self)) ?? [:]
    }
}
