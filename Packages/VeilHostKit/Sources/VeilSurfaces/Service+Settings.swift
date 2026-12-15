import CVeilFile
import Darwin
import Foundation
import VeilEngine
import VeilProtocol

extension BrowserService {
    public var defaultDownloadsDirectory: String {
        configuration?.downloadsDirectory ?? NSTemporaryDirectory()
    }

    func resolvedDownloadsDirectory(forSurface surface: SurfaceID) -> String {
        let custom = expandPath(settingsStore.settings().downloadDirectory)
        if !custom.isEmpty { return custom }
        return (defaultDownloadsDirectory as NSString).appendingPathComponent(surface.rawValue)
    }

    func resolvedThreadDownloadsDirectory(_ thread: ThreadID) -> String {
        let custom = expandPath(settingsStore.settings().downloadDirectory)
        if !custom.isEmpty { return custom }
        return (defaultDownloadsDirectory as NSString).appendingPathComponent("thread-\(thread.rawValue)")
    }

    private func expandPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).expandingTildeInPath
    }

    // MARK: Browsing Data

    public func clearData(
        clearHistory: Bool,
        clearDownloads: Bool,
        clearSiteData: Bool,
        deleteHistoryIDs: [String],
        deleteDownloadIDs: [String]
    ) async -> (removedHistory: Int, removedDownloads: Int, clearedSiteData: Bool) {
        var removedHistory = 0
        var removedDownloads = 0
        var clearedSiteData = false
        if clearSiteData || clearHistory {
            let clearedPersistent = await clearPersistentBrowserData(clearSiteData: clearSiteData, clearHistory: clearHistory)
            clearedSiteData = clearSiteData && clearedPersistent
        }

        if clearHistory {
            removedHistory = dataStore.clearHistory()
        } else if !deleteHistoryIDs.isEmpty {
            removedHistory = dataStore.deleteHistory(ids: Set(deleteHistoryIDs))
        }

        if clearDownloads {
            removedDownloads = dataStore.clearDownloads()
        } else if !deleteDownloadIDs.isEmpty {
            removedDownloads = dataStore.deleteDownloads(ids: Set(deleteDownloadIDs))
        }

        return (removedHistory, removedDownloads, clearedSiteData)
    }

    private func clearPersistentBrowserData(clearSiteData: Bool, clearHistory: Bool) async -> Bool {
        do {
            return try await persistentDataGate.run {
                state.withLock { $0.clearingSiteData += 1 }
                defer {
                    state.withLock { $0.clearingSiteData = max(0, $0.clearingSiteData - 1) }
                }

                let (current, launching) = state.withLock { ($0.kernel, $0.launching) }
                var kernels: [BrowserKernel] = []
                if let current { kernels.append(current) }
                if let launching, let launched = try? await launching.value, !kernels.contains(where: { $0 === launched }) {
                    kernels.append(launched)
                }
                if kernels.isEmpty, let settled = state.withLock({ $0.kernel }) {
                    kernels.append(settled)
                }
                for kernel in kernels {
                    await kernel.shutdown()
                    let status = await kernel.process.wait()
                    kernelExited(status, kernelStamp: kernel.process.stamp)
                }
                guard let root = configuration?.rootDirectory else { return true }
                return Self.removePersistentBrowserData(rootDirectory: root, clearSiteData: clearSiteData, clearHistory: clearHistory)
            }
        } catch {
            return false
        }
    }

    static func removePersistentSiteData(rootDirectory: String) -> Bool {
        removePersistentBrowserData(rootDirectory: rootDirectory, clearSiteData: true, clearHistory: false)
    }

    static func removePersistentBrowserData(rootDirectory: String, clearSiteData: Bool, clearHistory: Bool) -> Bool {
        // Only remove known Chromium stores. Pin each directory before descending
        // so a replaced profile or an intermediate symlink cannot redirect cleanup.
        guard clearSiteData || clearHistory else { return true }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let root = Darwin.open(rootDirectory, flags)
        guard root >= 0 else { return errno == ENOENT }
        defer { Darwin.close(root) }

        func databaseFiles(_ names: [String]) -> [String] {
            names.flatMap { name in ["", "-journal", "-wal", "-shm"].map { name + $0 } }
        }
        let network = databaseFiles(["Cookies", "Trust Tokens", "Reporting and NEL", "Shared Dictionary"]) +
            ["Network Persistent State", "TransportSecurity", "SCT Auditing Pending Reports"]
        var entries: [String] = []
        if clearHistory {
            entries += databaseFiles(["Favicons", "History", "Network Action Predictor", "Shortcuts", "Top Sites"])
            entries += ["History Provider Cache", "Visited Links"]
        }
        if clearSiteData {
            entries += network
            entries += databaseFiles(["QuotaManager", "SharedStorage", "DIPS", "InterestGroups", "Attribution Reporting"])
            entries += [
                "Cache", "Code Cache", "GPUCache", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache",
                "Local Storage", "Session Storage", "IndexedDB", "Service Worker", "File System",
                "WebStorage", "Storage", "databases", "blob_storage", "Application Cache", "Shared Dictionary",
            ]
        }
        var success = true
        func remove(_ names: [String], in directory: Int32) {
            for name in names {
                if removefileat(directory, name, nil, UInt32(REMOVEFILE_RECURSIVE)) != 0, errno != ENOENT {
                    success = false
                }
            }
        }
        func withDirectory(_ name: String, in parent: Int32, removeLeafLink: Bool = false, body: (Int32) -> Void) {
            let fd = openat(parent, name, flags)
            guard fd >= 0 else {
                if errno == ENOENT { return }
                var info = stat()
                if removeLeafLink, fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                   info.st_mode & S_IFMT == S_IFLNK, unlinkat(parent, name, 0) == 0 { return }
                success = false
                return
            }
            defer { Darwin.close(fd) }
            body(fd)
        }
        func clearProfile(_ directory: Int32) {
            remove(entries, in: directory)
            if clearSiteData {
                withDirectory("Network", in: directory) { remove(network, in: $0) }
            }
        }
        for name in ["profile-default", "Default"] {
            withDirectory(name, in: root, removeLeafLink: true, body: clearProfile)
        }
        withDirectory("profiles", in: root) {
            withDirectory("default", in: $0, removeLeafLink: true, body: clearProfile)
        }
        return success
    }

    func recordKernelDownload(page: LivePage, event: JSON) {
        let rawID = event["id"]?.int ?? 0
        let id = "surface:\(page.surface.rawValue):\(rawID)"
        let path = event["path"]?.string ?? ""
        let rawName = event["name"]?.string ?? ""
        let name = rawName.isEmpty ? (path as NSString).lastPathComponent : rawName
        let url = event["url"]?.string ?? ""
        let state = event["state"]?.string ?? "started"
        let received = Int64(event["received"]?.double ?? 0)
        let total = Int64(event["total"]?.double ?? 0)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        dataStore.recordDownload(BrowserDownloadRecord(
            id: id,
            name: name,
            path: path,
            url: url,
            state: state,
            receivedBytes: received,
            totalBytes: total,
            createdAtMs: nowMs
        ))
    }

    func recordToolDownload(name: String, path: String, url: String, bytes: Int) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        dataStore.recordDownload(BrowserDownloadRecord(
            id: "tool:\(UUID().uuidString.lowercased())",
            name: name,
            path: path,
            url: url,
            state: "complete",
            receivedBytes: Int64(bytes),
            totalBytes: Int64(bytes),
            createdAtMs: nowMs
        ))
    }

    // MARK: Policies & Permissions

    func effectiveNavigationPolicy(for thread: ThreadID?, controller: BrowserController?) async -> JSON {
        let settings = settingsStore.settings()
        var deniedSeen: Set<String> = []
        let deniedPatterns = settings.siteRules
            .filter { $0.browse == .deny }
            .compactMap { rule -> String? in
                let lowered = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !lowered.isEmpty, deniedSeen.insert(lowered).inserted else { return nil }
                return lowered
            }
        guard let thread, controller == .agent(thread), let context = await context(thread) else {
            var policy: [String: JSON] = ["allowAll": true]
            if !deniedPatterns.isEmpty {
                policy["deniedHosts"] = .array(deniedPatterns.map { JSON.string($0) })
            }
            return .object(policy)
        }
        let allowedPatterns = settings.siteRules.filter { $0.browse == .allow }.map(\.pattern)

        if context.runtimeMode == .fullAccess || settings.defaultBrowsePolicy == .allow {
            var policy: [String: JSON] = ["allowAll": true]
            if !deniedPatterns.isEmpty {
                policy["deniedHosts"] = .array(deniedPatterns.map { JSON.string($0) })
            }
            return .object(policy)
        }

        let spaceAllowed = await processor.read { $0.browserSpaces[thread]?.allowedSites ?? [] }
        var merged: [String] = []
        var seen: Set<String> = []
        for candidate in context.declaredSites + spaceAllowed + allowedPatterns {
            let lowered = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lowered.isEmpty, seen.insert(lowered).inserted else { continue }
            let isDenied = deniedPatterns.contains { pattern in
                BrowserSettingsStore.hostMatches(host: lowered, pattern: pattern)
                    || lowered == pattern
            }
            if !isDenied {
                merged.append(lowered)
            }
        }
        var policy: [String: JSON] = [
            "allowAll": false,
            "hosts": .array(merged.map { JSON.string($0) }),
        ]
        if !deniedPatterns.isEmpty {
            policy["deniedHosts"] = .array(deniedPatterns.map { JSON.string($0) })
        }
        return .object(policy)
    }

    /// Waits for a one-off browser permission request and declines it if the timeout expires.
    func waitForTimedPermissionApproval(_ request: RequestRecord, timeout: Duration = .seconds(30)) async -> Bool {
        let approved = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.waitForApproval(request) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !approved, let current = await processor.read({ state in
            state.requests[request.id].flatMap { $0.status == .open ? $0 : nil }
        }) {
            let decision: RequestDecision
            if let option = current.options.first(where: { $0.kind == .cancel }) ?? current.options.first(where: { $0.kind == .decline }) {
                decision = RequestDecision(kind: option.kind, optionID: option.id)
            } else {
                decision = RequestDecision(kind: .decline)
            }
            _ = try? await processor.submit(.respondToRequest(requestID: request.id, decision: decision))
        }
        return approved
    }

    public func refreshPolicies() async {
        let spaces = await processor.read { Array($0.browserSpaces.values) }
        for space in spaces {
            let policy = await effectiveNavigationPolicy(for: space.threadID, controller: space.controller)
            let pages = await pages(in: space.threadID)
            for page in pages {
                var message = policy.object ?? [:]
                message["op"] = "policy"
                message["page"] = JSON(page.kernelPage)
                kernel(for: page)?.control(.object(message))
            }
        }
    }

    func checkSiteWithSettings(_ url: String, thread: ThreadID) async throws {
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased() else {
            if url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "about:blank" { return }
            throw StepFailure("invalid_argument", ["field": "url", "expected": "an http or https URL"])
        }
        guard let context = await context(thread) else { throw StepFailure("site_not_allowed") }
        if Self.isLoopbackHost(host) { return }
        let browsePolicy = settingsStore.browsePolicy(for: host)
        if browsePolicy == .deny {
            throw StepFailure("site_not_allowed", ["site": JSON(host), "reason": "host_denied"])
        }
        if context.runtimeMode == .fullAccess || browsePolicy == .allow { return }
        let allowed = await processor.read { $0.browserSpaces[thread]?.allowedSites ?? [] }
        if Self.siteMatches(host, declared: context.declaredSites) || allowed.contains(host) { return }
        _ = try? await processor.submit(.browser(.requestSite(thread: thread, site: host)))
        guard let requestID = await processor.read({ $0.browserSpaces[thread]?.siteRequests[host] }),
              let request = await processor.read({ $0.requests[requestID] }) else {
            throw StepFailure("site_not_allowed", ["site": JSON(host)])
        }
        guard await waitForApproval(request) else {
            throw StepFailure("site_not_allowed", ["site": JSON(host), "request": JSON(request.id.rawValue)])
        }
    }

    func checkDownloadSite(_ url: String, thread: ThreadID, page: SurfaceID) async throws {
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased() else {
            throw StepFailure("invalid_argument", ["field": "url", "expected": "an http or https URL"])
        }
        guard let context = await context(thread) else { throw StepFailure("site_not_allowed") }
        let browsePolicy = settingsStore.browsePolicy(for: host)
        if browsePolicy == .deny {
            throw StepFailure("site_not_allowed", ["site": JSON(host), "reason": "host_denied"])
        }
        let downloadPolicy = settingsStore.downloadPolicy(for: host)
        switch downloadPolicy {
        case .deny:
            throw StepFailure("site_not_allowed", ["site": JSON(host), "reason": "download_denied"])
        case .allow:
            return
        case .ask:
            if Self.isLoopbackHost(host) || context.runtimeMode == .fullAccess { return }
            if browsePolicy == .allow {
                let promptID = -Int(nextCursorMoveSeq() & 0x3FFF_FFFF) - 1
                _ = try? await processor.submit(.browser(.requestPermission(page: page, prompt: promptID, origin: host, permissions: ["download"])))
                let nativeID = "browser-permission:\(page.rawValue):\(promptID)"
                guard let req = await processor.read({ state in state.requests.values.first { $0.nativeID == nativeID && $0.status == .open } }) else {
                    throw StepFailure("site_not_allowed", ["site": JSON(host), "reason": "download_denied"])
                }
                let approved = await waitForTimedPermissionApproval(req)
                guard approved else {
                    throw StepFailure("site_not_allowed", ["site": JSON(host), "reason": "download_denied"])
                }
                return
            }
            try await checkSite(url, thread: thread)
        }
    }

    func handlePermissionPrompt(_ page: LivePage, _ event: JSON) async {
        let prompt = event["id"]?.int ?? 0
        let permissions = event["permissions"]?.array?.compactMap(\.string) ?? []
        let origin = event["origin"]?.string ?? ""
        let kernel = kernel(for: page)

        let record = await processor.read { $0.browserPages[page.surface] }
        let thread = record?.threadID
        let context: BrowserThreadContext?
        if let thread {
            context = await self.context(thread)
        } else {
            context = nil
        }

        if let context, permissions.contains(where: { context.declaredPermissions[$0] == false }) {
            kernel?.control(["op": "permission", "page": JSON(page.kernelPage), "id": JSON(prompt), "accept": false])
            return
        }

        if !permissions.isEmpty {
            let resolved = permissions.map { settingsStore.permissionPolicy(origin: origin, permission: $0) }
            if resolved.contains(.deny) {
                kernel?.control(["op": "permission", "page": JSON(page.kernelPage), "id": JSON(prompt), "accept": false])
                return
            }
            if resolved.allSatisfy({ $0 == .allow }) {
                kernel?.control(["op": "permission", "page": JSON(page.kernelPage), "id": JSON(prompt), "accept": true])
                return
            }
        }

        guard thread != nil, let context else {
            kernel?.control(["op": "permission", "page": JSON(page.kernelPage), "id": JSON(prompt), "accept": false])
            return
        }
        if context.runtimeMode == .fullAccess {
            kernel?.control(["op": "permission", "page": JSON(page.kernelPage), "id": JSON(prompt), "accept": true])
            return
        }
        _ = try? await processor.submit(.browser(.requestPermission(page: page.surface, prompt: prompt, origin: origin, permissions: permissions)))
    }

    func resolveWebMcpPolicy(for url: String) -> BrowserPolicySetting {
        let host = URL(string: url)?.host ?? ""
        return settingsStore.webMcpPolicy(for: host)
    }

    /// Triggers an automatic human-control handoff when the page hits an OS/browser-level
    /// HTTP authentication prompt or TLS certificate error during agent control (BRW-12).
    func automaticHandoff(page: LivePage, reason: String, note: String) async {
        guard let thread = page.threadID else { return }
        let space = await processor.read { $0.browserSpaces[thread] }
        guard space?.controller == .agent(thread) else { return }
        abortRecording(for: thread, reason: "control_taken")
        await setHumanControlled(true, in: thread)
        let boundedNote = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        _ = try? await processor.submit(.browser(.handoff(thread: thread, reason: reason, note: boundedNote)))
        await advanceFloors(in: thread)
        await setPresent(true, thread: thread, surface: page.surface)
    }
}
