import Foundation
import os
import VeilEngine

/// Three-state policy used across host-owned browser rules and permissions.
public enum BrowserPolicySetting: String, Codable, Sendable, CaseIterable {
    case ask
    case allow
    case deny

    public init?(_ raw: String?) {
        guard let raw else { return nil }
        self.init(rawValue: raw)
    }
}

/// Per-host or wildcard domain rule (`example.com`, `*.github.com`).
/// A `nil` field inherits the host default (or global setting for WebMCP).
public struct BrowserSiteRuleRecord: Codable, Sendable, Equatable {
    public var pattern: String
    public var browse: BrowserPolicySetting?
    public var download: BrowserPolicySetting?
    public var webmcp: BrowserPolicySetting?

    public init(
        pattern: String,
        browse: BrowserPolicySetting? = nil,
        download: BrowserPolicySetting? = nil,
        webmcp: BrowserPolicySetting? = nil
    ) {
        self.pattern = pattern
        self.browse = browse
        self.download = download
        self.webmcp = webmcp
    }
}

/// Per-origin override for browser page permissions (`camera`, `microphone`, etc.).
public struct BrowserPermissionOverrideRecord: Codable, Sendable, Equatable {
    public var origin: String
    public var permission: String
    public var policy: BrowserPolicySetting

    public init(origin: String, permission: String, policy: BrowserPolicySetting) {
        self.origin = origin
        self.permission = permission
        self.policy = policy
    }
}

/// Host-persisted built-in browser configuration.
public struct BrowserHostSettingsRecord: Codable, Sendable, Equatable {
    public var downloadDirectory: String
    public var webMcpEnabled: Bool
    public var defaultBrowsePolicy: BrowserPolicySetting
    public var defaultDownloadPolicy: BrowserPolicySetting
    public var siteRules: [BrowserSiteRuleRecord]
    public var permissionDefaults: [String: BrowserPolicySetting]
    public var permissionOverrides: [BrowserPermissionOverrideRecord]

    public init(
        downloadDirectory: String = "",
        webMcpEnabled: Bool = true,
        defaultBrowsePolicy: BrowserPolicySetting = .ask,
        defaultDownloadPolicy: BrowserPolicySetting = .ask,
        siteRules: [BrowserSiteRuleRecord] = [],
        permissionDefaults: [String: BrowserPolicySetting] = [:],
        permissionOverrides: [BrowserPermissionOverrideRecord] = []
    ) {
        self.downloadDirectory = downloadDirectory
        self.webMcpEnabled = webMcpEnabled
        self.defaultBrowsePolicy = defaultBrowsePolicy
        self.defaultDownloadPolicy = defaultDownloadPolicy
        self.siteRules = siteRules
        self.permissionDefaults = permissionDefaults
        self.permissionOverrides = permissionOverrides
    }

    public static let `default` = BrowserHostSettingsRecord()
}

/// Persists host browser settings in `EngineStore` and resolves site/permission rules.
public final class BrowserSettingsStore: Sendable {
    public static let settingsKey = "browser.host.settings"
    public static let profilesKey = "browser.profiles"

    let store: EngineStore
    private let lock = OSAllocatedUnfairLock()

    public init(store: EngineStore) {
        self.store = store
    }

    public static func sanitizeProfile(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "default", !trimmed.hasPrefix("ephemeral"),
              trimmed.count <= 48,
              trimmed.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
              }) else {
            return nil
        }
        return trimmed
    }

    public func listProfiles() -> [String] {
        let custom = lock.withLock {
            ((try? store.setting(Self.profilesKey, as: [String].self)) ?? [])
                .compactMap { Self.sanitizeProfile($0) }
        }
        var seen: Set<String> = ["default"]
        return ["default"] + custom.filter { seen.insert($0).inserted }
    }

    public func registerProfile(_ raw: String?) {
        guard let name = Self.sanitizeProfile(raw) else { return }
        lock.withLock {
            var existing = (try? store.setting(Self.profilesKey, as: [String].self)) ?? []
            guard !existing.contains(name) else { return }
            existing.append(name)
            try? store.setSetting(Self.profilesKey, Array(existing.prefix(32)))
        }
    }

    public func removeProfile(_ raw: String) -> String? {
        guard let name = Self.sanitizeProfile(raw) else { return nil }
        lock.withLock {
            var existing = (try? store.setting(Self.profilesKey, as: [String].self)) ?? []
            existing.removeAll { $0 == name }
            try? store.setSetting(Self.profilesKey, existing)
        }
        return name
    }

    public func settings() -> BrowserHostSettingsRecord {
        lock.withLock {
            (try? store.setting(Self.settingsKey, as: BrowserHostSettingsRecord.self)) ?? .default
        }
    }

    public func setSettings(_ next: BrowserHostSettingsRecord) throws {
        let normalized = Self.normalize(next)
        try lock.withLock {
            try store.setSetting(Self.settingsKey, normalized)
        }
    }

    // MARK: Resolution

    public func browsePolicy(for host: String) -> BrowserPolicySetting {
        let current = settings()
        let lowered = Self.stripBrackets(host.lowercased())
        for rule in Self.matchingRules(for: lowered, in: current.siteRules) {
            if let policy = rule.browse { return policy }
        }
        return current.defaultBrowsePolicy
    }

    public func downloadPolicy(for host: String) -> BrowserPolicySetting {
        let current = settings()
        let lowered = Self.stripBrackets(host.lowercased())
        for rule in Self.matchingRules(for: lowered, in: current.siteRules) {
            if let policy = rule.download { return policy }
        }
        return current.defaultDownloadPolicy
    }

    public func webMcpPolicy(for host: String) -> BrowserPolicySetting {
        let current = settings()
        let lowered = Self.stripBrackets(host.lowercased())
        if !lowered.isEmpty {
            for rule in Self.matchingRules(for: lowered, in: current.siteRules) {
                if let policy = rule.webmcp { return policy }
            }
        }
        return current.webMcpEnabled ? .allow : .deny
    }

    public func permissionPolicy(origin: String, permission: String) -> BrowserPolicySetting {
        let current = settings()
        let normalizedPerm = permission.trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = Self.normalizeOriginHost(origin) {
            if let matched = current.permissionOverrides.first(where: {
                $0.permission == normalizedPerm && $0.origin == host
            }) {
                return matched.policy
            }
        }
        return current.permissionDefaults[normalizedPerm] ?? .ask
    }

    // MARK: Normalization & Matching

    public static func normalize(_ record: BrowserHostSettingsRecord) -> BrowserHostSettingsRecord {
        var out = record
        out.downloadDirectory = record.downloadDirectory.trimmingCharacters(in: .whitespacesAndNewlines)

        var seenPatterns: Set<String> = []
        var cleanRules: [BrowserSiteRuleRecord] = []
        for rule in record.siteRules {
            guard let pattern = normalizePattern(rule.pattern), seenPatterns.insert(pattern).inserted else { continue }
            cleanRules.append(BrowserSiteRuleRecord(
                pattern: pattern,
                browse: rule.browse,
                download: rule.download,
                webmcp: rule.webmcp
            ))
        }
        out.siteRules = cleanRules

        var cleanDefaults: [String: BrowserPolicySetting] = [:]
        for (perm, policy) in record.permissionDefaults {
            let trimmed = perm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            cleanDefaults[trimmed] = policy
        }
        out.permissionDefaults = cleanDefaults

        var seenOverrides: Set<String> = []
        var cleanOverrides: [BrowserPermissionOverrideRecord] = []
        for item in record.permissionOverrides {
            guard let origin = normalizeOriginHost(item.origin) else { continue }
            let perm = item.permission.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !perm.isEmpty else { continue }
            let key = "\(origin)|\(perm)"
            guard seenOverrides.insert(key).inserted else { continue }
            cleanOverrides.append(BrowserPermissionOverrideRecord(origin: origin, permission: perm, policy: item.policy))
        }
        out.permissionOverrides = cleanOverrides
        return out
    }

    /// Normalizes a site rule pattern (`example.com`, `*.github.com`, or a pasted URL).
    public static func normalizePattern(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if trimmed.contains("://"), let url = URL(string: trimmed), let host = url.host?.lowercased() {
            trimmed = host
        } else if let slash = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slash])
        }
        trimmed = stripBrackets(trimmed)
        if !trimmed.contains(":"), let colon = trimmed.firstIndex(of: ":") {
            trimmed = String(trimmed[..<colon])
        } else if let colon = trimmed.lastIndex(of: ":"), !trimmed.contains("::"),
                  Int(trimmed[trimmed.index(after: colon)...]) != nil {
            trimmed = String(trimmed[..<colon])
        }
        guard !trimmed.isEmpty, trimmed != "*" else { return nil }
        if trimmed.hasPrefix("*.") {
            let domain = String(trimmed.dropFirst(2))
            guard !domain.isEmpty, !domain.contains("*"), !domain.hasPrefix("."), !domain.hasSuffix(".") else { return nil }
            return "*." + domain
        }
        guard !trimmed.contains("*"), !trimmed.hasPrefix("."), !trimmed.hasSuffix(".") else { return nil }
        return trimmed
    }

    public static func normalizeOriginHost(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if trimmed.contains("://"), let url = URL(string: trimmed), let host = url.host?.lowercased() {
            trimmed = host
        } else if let slash = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slash])
        }
        trimmed = stripBrackets(trimmed)
        if let colon = trimmed.lastIndex(of: ":"), !trimmed.contains("::"),
           Int(trimmed[trimmed.index(after: colon)...]) != nil {
            trimmed = String(trimmed[..<colon])
        }
        guard !trimmed.isEmpty, !trimmed.contains("*") else { return nil }
        return trimmed
    }

    public static func hostMatches(host: String, pattern: String) -> Bool {
        let loweredHost = stripBrackets(host.lowercased())
        let loweredPattern = pattern.lowercased()
        guard !loweredHost.isEmpty, !loweredPattern.isEmpty else { return false }
        if loweredPattern.hasPrefix("*.") {
            let domain = String(loweredPattern.dropFirst(2))
            guard !domain.isEmpty else { return false }
            return loweredHost == domain || loweredHost.hasSuffix("." + domain)
        }
        return loweredHost == loweredPattern
    }

    private static func matchingRules(for host: String, in rules: [BrowserSiteRuleRecord]) -> [BrowserSiteRuleRecord] {
        rules
            .filter { hostMatches(host: host, pattern: $0.pattern) }
            .sorted { lhs, rhs in
                let lhsExact = !lhs.pattern.hasPrefix("*.")
                let rhsExact = !rhs.pattern.hasPrefix("*.")
                if lhsExact != rhsExact { return lhsExact }
                return lhs.pattern.count > rhs.pattern.count
            }
    }

    private static func stripBrackets(_ host: String) -> String {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }
}

/// Recorded page visit in the built-in browser.
public struct BrowserHistoryRecord: Codable, Sendable, Equatable {
    public var id: String
    public var url: String
    public var title: String
    public var visitedAtMs: Int64
    public var visitCount: UInt32

    public init(id: String, url: String, title: String, visitedAtMs: Int64, visitCount: UInt32) {
        self.id = id
        self.url = url
        self.title = title
        self.visitedAtMs = visitedAtMs
        self.visitCount = visitCount
    }
}

/// Recorded download initiated in or saved by the built-in browser.
public struct BrowserDownloadRecord: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var path: String
    public var url: String
    public var state: String
    public var receivedBytes: Int64
    public var totalBytes: Int64
    public var createdAtMs: Int64

    public init(
        id: String,
        name: String,
        path: String,
        url: String,
        state: String,
        receivedBytes: Int64,
        totalBytes: Int64,
        createdAtMs: Int64
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.url = url
        self.state = state
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.createdAtMs = createdAtMs
    }
}

/// Persists bounded browsing history and download history on the host.
public final class BrowserDataStore: Sendable {
    public static let historyKey = "browser.data.history"
    public static let downloadsKey = "browser.data.downloads"
    static let maxHistoryEntries = 500
    static let maxDownloadEntries = 200

    let store: EngineStore
    private let lock = OSAllocatedUnfairLock()

    public init(store: EngineStore) {
        self.store = store
    }

    public func recordVisit(url: String, title: String, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock {
            var list = loadHistoryLocked()
            if let index = list.firstIndex(where: { $0.url == trimmed }) {
                var existing = list.remove(at: index)
                existing.visitedAtMs = nowMs
                existing.visitCount &+= 1
                if !cleanTitle.isEmpty { existing.title = cleanTitle }
                list.insert(existing, at: 0)
            } else {
                list.insert(BrowserHistoryRecord(
                    id: UUID().uuidString.lowercased(),
                    url: trimmed,
                    title: cleanTitle,
                    visitedAtMs: nowMs,
                    visitCount: 1
                ), at: 0)
                if list.count > Self.maxHistoryEntries {
                    list.removeLast(list.count - Self.maxHistoryEntries)
                }
            }
            try? store.setSetting(Self.historyKey, list)
        }
    }

    public func updateTitle(url: String, title: String) {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !cleanTitle.isEmpty else { return }
        lock.withLock {
            var list = loadHistoryLocked()
            guard let index = list.firstIndex(where: { $0.url == trimmedURL }), list[index].title != cleanTitle else { return }
            list[index].title = cleanTitle
            try? store.setSetting(Self.historyKey, list)
        }
    }

    public func recordDownload(_ record: BrowserDownloadRecord) {
        lock.withLock {
            var list = loadDownloadsLocked()
            if let index = list.firstIndex(where: { $0.id == record.id }) {
                var existing = list[index]
                if !record.name.isEmpty { existing.name = record.name }
                if !record.path.isEmpty { existing.path = record.path }
                if !record.url.isEmpty { existing.url = record.url }
                existing.state = record.state
                existing.receivedBytes = max(existing.receivedBytes, record.receivedBytes)
                if record.totalBytes > 0 { existing.totalBytes = record.totalBytes }
                list[index] = existing
            } else {
                list.insert(record, at: 0)
                if list.count > Self.maxDownloadEntries {
                    list.removeLast(list.count - Self.maxDownloadEntries)
                }
            }
            try? store.setSetting(Self.downloadsKey, list)
        }
    }

    public func listHistory(query: String = "", limit: Int = 200) -> [BrowserHistoryRecord] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cap = max(1, min(limit, Self.maxHistoryEntries))
        return lock.withLock {
            let list = loadHistoryLocked()
            let filtered = q.isEmpty ? list : list.filter {
                $0.url.localizedCaseInsensitiveContains(q) || $0.title.localizedCaseInsensitiveContains(q)
            }
            return Array(filtered.prefix(cap))
        }
    }

    public func listDownloads(query: String = "", limit: Int = 200) -> [BrowserDownloadRecord] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cap = max(1, min(limit, Self.maxDownloadEntries))
        return lock.withLock {
            let list = loadDownloadsLocked()
            let filtered = q.isEmpty ? list : list.filter {
                $0.name.localizedCaseInsensitiveContains(q)
                    || $0.url.localizedCaseInsensitiveContains(q)
                    || $0.path.localizedCaseInsensitiveContains(q)
            }
            return Array(filtered.prefix(cap))
        }
    }

    @discardableResult
    public func deleteHistory(ids: Set<String>) -> Int {
        guard !ids.isEmpty else { return 0 }
        return lock.withLock {
            var list = loadHistoryLocked()
            let before = list.count
            list.removeAll { ids.contains($0.id) }
            let removed = before - list.count
            if removed > 0 { try? store.setSetting(Self.historyKey, list) }
            return removed
        }
    }

    @discardableResult
    public func clearHistory() -> Int {
        lock.withLock {
            let count = loadHistoryLocked().count
            if count > 0 { try? store.setSetting(Self.historyKey, [BrowserHistoryRecord]()) }
            return count
        }
    }

    @discardableResult
    public func deleteDownloads(ids: Set<String>) -> Int {
        guard !ids.isEmpty else { return 0 }
        return lock.withLock {
            var list = loadDownloadsLocked()
            let before = list.count
            list.removeAll { ids.contains($0.id) }
            let removed = before - list.count
            if removed > 0 { try? store.setSetting(Self.downloadsKey, list) }
            return removed
        }
    }

    @discardableResult
    public func clearDownloads() -> Int {
        lock.withLock {
            let count = loadDownloadsLocked().count
            if count > 0 { try? store.setSetting(Self.downloadsKey, [BrowserDownloadRecord]()) }
            return count
        }
    }

    private func loadHistoryLocked() -> [BrowserHistoryRecord] {
        (try? store.setting(Self.historyKey, as: [BrowserHistoryRecord].self)) ?? []
    }

    private func loadDownloadsLocked() -> [BrowserDownloadRecord] {
        (try? store.setting(Self.downloadsKey, as: [BrowserDownloadRecord].self)) ?? []
    }
}
