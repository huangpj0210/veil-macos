import Foundation
import Testing
import VeilEngine
import VeilSurfaces
import VeilSystem

@Suite(.serialized) struct BrowserSettingsTests {
    @Test func patternNormalizationAndSpecificityResolution() throws {
        let dir = NSTemporaryDirectory() + "veil-browser-settings-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let engine = try EngineStore(path: dir + "/host.sqlite")
        let store = BrowserSettingsStore(store: engine)

        #expect(BrowserSettingsStore.normalizePattern("https://Docs.GitHub.com/repo") == "docs.github.com")
        #expect(BrowserSettingsStore.normalizePattern("*.Example.COM") == "*.example.com")
        #expect(BrowserSettingsStore.normalizePattern("*") == nil)
        #expect(BrowserSettingsStore.normalizePattern("*.*.com") == nil)
        #expect(BrowserSettingsStore.normalizePattern("bad host.com") == nil)

        let record = BrowserHostSettingsRecord(
            downloadDirectory: "  /tmp/custom-dl  ",
            webMcpEnabled: false,
            defaultBrowsePolicy: .ask,
            defaultDownloadPolicy: .ask,
            siteRules: [
                BrowserSiteRuleRecord(pattern: "*.example.com", browse: .allow, download: .deny, webmcp: .allow),
                BrowserSiteRuleRecord(pattern: "https://sub.example.com/path", browse: .deny, download: nil, webmcp: nil),
                BrowserSiteRuleRecord(pattern: "*.example.com", browse: .deny), // duplicate ignored
                BrowserSiteRuleRecord(pattern: "*", browse: .allow), // invalid ignored
            ],
            permissionDefaults: ["camera": .deny, "notifications": .ask],
            permissionOverrides: [
                BrowserPermissionOverrideRecord(origin: "https://meet.example.com:8443", permission: "camera", policy: .allow),
            ]
        )
        try store.setSettings(record)

        let loaded = store.settings()
        #expect(loaded.downloadDirectory == "/tmp/custom-dl")
        #expect(loaded.siteRules.count == 2)

        // Exact match overrides wildcard for browse, inherits wildcard for download/webmcp
        #expect(store.browsePolicy(for: "sub.example.com") == .deny)
        #expect(store.downloadPolicy(for: "sub.example.com") == .deny)
        #expect(store.webMcpPolicy(for: "sub.example.com") == .allow)

        // Wildcard matches apex and other subdomains
        #expect(store.browsePolicy(for: "api.example.com") == .allow)
        #expect(store.browsePolicy(for: "example.com") == .allow)

        // Unmatched falls back to defaults
        #expect(store.browsePolicy(for: "other.org") == .ask)
        #expect(store.downloadPolicy(for: "other.org") == .ask)
        #expect(store.webMcpPolicy(for: "other.org") == .deny)

        // Permission defaults and per-origin overrides
        #expect(store.permissionPolicy(origin: "https://meet.example.com", permission: "camera") == .allow)
        #expect(store.permissionPolicy(origin: "https://other.org", permission: "camera") == .deny)
        #expect(store.permissionPolicy(origin: "https://other.org", permission: "microphone") == .ask)
    }

    @Test func browserDataStoreHistoryAndDownloadsLifecycle() throws {
        let dir = NSTemporaryDirectory() + "veil-browser-data-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let engine = try EngineStore(path: dir + "/host.sqlite")
        let dataStore = BrowserDataStore(store: engine)

        // Ignores non-http(s) URLs
        dataStore.recordVisit(url: "about:blank", title: "Blank", nowMs: 100)
        #expect(dataStore.listHistory().isEmpty)

        dataStore.recordVisit(url: "https://example.com/a", title: "", nowMs: 1000)
        dataStore.updateTitle(url: "https://example.com/a", title: "Page A")
        dataStore.recordVisit(url: "https://example.com/b", title: "Page B", nowMs: 2000)
        dataStore.recordVisit(url: "https://example.com/a", title: "", nowMs: 3000)

        let history = dataStore.listHistory()
        #expect(history.count == 2)
        #expect(history[0].url == "https://example.com/a")
        #expect(history[0].title == "Page A")
        #expect(history[0].visitCount == 2)

        let filteredHistory = dataStore.listHistory(query: "Page B")
        #expect(filteredHistory.count == 1)

        dataStore.recordDownload(BrowserDownloadRecord(
            id: "dl-1",
            name: "report.pdf",
            path: "/tmp/report.pdf",
            url: "https://example.com/report.pdf",
            state: "started",
            receivedBytes: 0,
            totalBytes: 1024,
            createdAtMs: 1000
        ))
        dataStore.recordDownload(BrowserDownloadRecord(
            id: "dl-1",
            name: "",
            path: "/tmp/report.pdf",
            url: "https://example.com/report.pdf",
            state: "complete",
            receivedBytes: 1024,
            totalBytes: 0,
            createdAtMs: 1500
        ))
        let downloads = dataStore.listDownloads()
        #expect(downloads.count == 1)
        #expect(downloads[0].name == "report.pdf")
        #expect(downloads[0].state == "complete")
        #expect(downloads[0].totalBytes == 1024)

        #expect(dataStore.deleteHistory(ids: [history[0].id]) == 1)
        #expect(dataStore.listHistory().count == 1)
        #expect(dataStore.clearHistory() == 1)
        #expect(dataStore.listHistory().isEmpty)

        #expect(dataStore.deleteDownloads(ids: ["dl-1"]) == 1)
        #expect(dataStore.listDownloads().isEmpty)
    }

    @Test func hostSiteRulesDenyEvenFullAccessAndAllowSkipsPrompt() async throws {
        let harness = try await LocalAccessHarness(runtimeMode: .fullAccess)
        defer { Task { await harness.shutdown() } }

        try harness.service.settingsStore.setSettings(BrowserHostSettingsRecord(
            defaultBrowsePolicy: .ask,
            siteRules: [
                BrowserSiteRuleRecord(pattern: "blocked.example.com", browse: .deny),
                BrowserSiteRuleRecord(pattern: "*.allowed.example", browse: .allow),
            ]
        ))

        let denied = await harness.call("veil_browser_open", ["url": "https://blocked.example.com/"])
        #expect(denied.json["error"]?["code"]?.string == "site_not_allowed")
        #expect(denied.json["error"]?["reason"]?.string == "host_denied")

        // Switch to supervised mode; *.allowed.example skips site prompt and proceeds to kernel check.
        let supHarness = try await LocalAccessHarness(runtimeMode: .autoAcceptEdits)
        defer { Task { await supHarness.shutdown() } }
        try supHarness.access.setModes(SurfaceAccessModes(browser: .allow, device: .ask))
        try supHarness.service.settingsStore.setSettings(BrowserHostSettingsRecord(
            defaultBrowsePolicy: .ask,
            siteRules: [
                BrowserSiteRuleRecord(pattern: "*.allowed.example", browse: .allow),
            ]
        ))
        let allowed = await supHarness.call("veil_browser_open", ["url": "https://sub.allowed.example/"])
        #expect(allowed.json["error"]?["code"]?.string == "engine_unavailable")
    }

    @Test func webMcpGlobalAndPerSiteOverrideEnforcement() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>WebMCP Policy</title></head><body>
        <script>
          window.navigator.modelContext = {
            async getTools() {
              return [{ name: 'ping', description: 'Read', annotations: { readOnlyHint: true }, inputSchema: { type: 'object' } }];
            },
            async callTool(name) { return { ok: name }; }
          };
        </script>
        </body></html>
        """
        let server = try LoopbackHTTPServer { _ in
            LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8))
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        try harness.service.settingsStore.setSettings(BrowserHostSettingsRecord(webMcpEnabled: false))
        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false)

        let blocked = await harness.call("veil_browser_webmcp", ["action": "list"])
        #expect(blocked.isError == true)
        #expect(blocked.json["error"]?["code"]?.string == "site_not_allowed")
        #expect(blocked.json["error"]?["reason"]?.string == "webmcp_disabled")

        // Per-site rule overrides global disabled
        try harness.service.settingsStore.setSettings(BrowserHostSettingsRecord(
            webMcpEnabled: false,
            siteRules: [BrowserSiteRuleRecord(pattern: "127.0.0.1", webmcp: .allow)]
        ))
        let allowed = await harness.call("veil_browser_webmcp", ["action": "list"])
        #expect(allowed.isError == false)
        #expect(allowed.json["tools"]?.array?.count == 1)

        // Recorded visit & clearData verification
        let history = harness.service.dataStore.listHistory()
        #expect(history.contains { $0.url.hasPrefix(base) })
        let cleared = await harness.service.clearData(
            clearHistory: true,
            clearDownloads: false,
            clearSiteData: true,
            deleteHistoryIDs: [],
            deleteDownloadIDs: []
        )
        #expect(cleared.removedHistory >= 1)
        #expect(cleared.clearedSiteData == true)
        #expect(harness.service.dataStore.listHistory().isEmpty)

        await harness.shutdown()
    }
}

private final class LocalAccessHarness: @unchecked Sendable {
    let directory: String
    let processor: CommandProcessor
    let service: BrowserService
    let access: SurfaceAccessStore
    let thread: ThreadID

    init(runtimeMode: RuntimeMode) async throws {
        directory = NSTemporaryDirectory() + "veil-browser-settings-harness-" + UUID().uuidString
        let projectPath = directory + "/project"
        try FileManager.default.createDirectory(atPath: projectPath, withIntermediateDirectories: true)
        let store = try EngineStore(path: directory + "/host.sqlite")
        access = SurfaceAccessStore(store: store)
        processor = try CommandProcessor(
            store: store,
            config: EngineConfig(worktreesRoot: directory + "/wt", scratchRoot: directory + "/scratch"),
            bootID: "test",
            effects: nil
        )
        let instance = InstanceID.make()
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        caps.mcp = .http
        try await processor.submit(.upsertInstances([
            InstanceRecord(id: instance, driver: "replay", authMode: .vendorCLI, state: .ready, capabilities: caps, models: []),
        ]))
        guard case let .project(projectID, _) = try await processor.submit(.addProject(rootPath: projectPath, name: "fixture", git: GitInfo(isRepository: false))).result,
              case let .thread(threadID, _) = try await processor.submit(.createThread(NewThread(
                  projectID: projectID,
                  workspaceMode: .main,
                  selection: ModelSelection(instance: instance),
                  runtimeMode: runtimeMode,
                  initialMessage: MessageInput(text: "go")
              ))).result else {
            throw CancellationError()
        }
        thread = threadID
        let executable = directory + "/fake-browser.app/Contents/MacOS"
        try FileManager.default.createDirectory(atPath: executable, withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(toFile: executable + "/veil-browser", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable + "/veil-browser")
        service = BrowserService(
            configuration: BrowserKernelConfiguration(
                appPath: directory + "/fake-browser.app",
                rootDirectory: directory + "/browser",
                downloadsDirectory: directory + "/downloads"
            ),
            processor: processor,
            environment: { ProcessInfo.processInfo.environment },
            accessStore: access
        )
    }

    func call(_ tool: String, _ arguments: JSON = [:]) async -> BrowserToolResult {
        await service.callTool(tool, arguments: arguments, thread: thread)
    }

    func shutdown() async {
        await service.shutdown()
        try? FileManager.default.removeItem(atPath: directory)
    }
}
