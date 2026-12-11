import Foundation
import Testing
import VeilEngine
import VeilSurfaces

/// SRF-08: host/project policy and first-use consent for agent browser use.
/// These tests do not need the kernel: once access is granted the missing
/// kernel produces `engine_unavailable`, which proves the gate let the call through.
@Suite(.serialized) struct SurfaceAccessTests {
    @Test func hostAndProjectResolution() {
        #expect(SurfaceAccessResolution.resolve(host: .deny, project: .allow) == .deny)
        #expect(SurfaceAccessResolution.resolve(host: .allow, project: .ask) == .ask)
        #expect(SurfaceAccessResolution.resolve(host: .ask, project: .allow) == .ask, "a checked-in project file cannot waive first-use confirmation")
        #expect(SurfaceAccessResolution.resolve(host: .ask, project: nil) == .ask)
        #expect(SurfaceAccessResolution.resolve(host: .allow, project: nil) == .allow)
    }

    @Test func firstUseAsksAndConsentIsRememberedPerProject() async throws {
        let harness = try await AccessHarness()
        defer { Task { await harness.shutdown() } }
        let call = Task { await harness.call("veil_browser_open", ["url": "about:blank"]) }
        let request = try await harness.waitForAccessRequest()
        #expect(request.kind == .surfaceAccess)
        #expect(request.risk == .medium)
        #expect(request.reason == "browser")
        #expect(request.nativeID.hasPrefix("surface-access:browser:project:"))
        #expect(await harness.threadStatus() == .waitingApproval)
        #expect(await harness.turnStatus() == .waitingRequest)

        try await harness.processor.submit(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .accept, optionID: "allow"), signatureVerified: false))
        let result = await call.value
        #expect(result.json["error"]?["code"]?.string == "engine_unavailable", "\(result.json)")
        #expect(harness.hasGrant)

        let count = await harness.requestCount()
        let again = await harness.call("veil_browser_open", ["url": "about:blank"])
        #expect(again.json["error"]?["code"]?.string == "engine_unavailable")
        #expect(await harness.requestCount() == count, "the remembered yes does not ask again")
    }

    @Test func decliningFirstUseDoesNotRememberConsent() async throws {
        let harness = try await AccessHarness()
        defer { Task { await harness.shutdown() } }
        let call = Task { await harness.call("veil_browser_open", ["url": "about:blank"]) }
        let request = try await harness.waitForAccessRequest()
        try await harness.processor.submit(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .decline, optionID: "deny"), signatureVerified: false))
        let result = await call.value
        #expect(result.json["error"]?["code"]?.string == "surface_not_allowed", "\(result.json)")
        #expect(!harness.hasGrant)
    }

    @Test func hostDenyIsAbsoluteAndProjectMayNarrowHostAllow() async throws {
        let harness = try await AccessHarness()
        defer { Task { await harness.shutdown() } }
        try harness.writeProjectConfig(#"{"browser":{"access":"allow"}}"#)
        try harness.access.setModes(SurfaceAccessModes(browser: .deny, device: .ask))
        var result = await harness.call("veil_browser_open", ["url": "about:blank"])
        #expect(result.json["error"]?["code"]?.string == "surface_not_allowed")

        try harness.writeProjectConfig(#"{"browser":{"access":"deny"}}"#)
        try harness.access.setModes(SurfaceAccessModes(browser: .allow, device: .ask))
        result = await harness.call("veil_browser_open", ["url": "about:blank"])
        #expect(result.json["error"]?["code"]?.string == "surface_not_allowed")
        #expect(await harness.requestCount() == 0, "a configured denial never becomes an approval request")
    }
    @Test func externalSiteApprovalContinuesOriginalOpen() async throws {
        let harness = try await AccessHarness()
        defer { Task { await harness.shutdown() } }
        try harness.access.setModes(SurfaceAccessModes(browser: .allow, device: .ask))
        let call = Task { await harness.call("veil_browser_open", ["url": "https://example.com/"]) }
        let request = try await harness.waitForSiteRequest("example.com")
        #expect(request.kind == .browserSite)
        #expect(request.risk == .medium)
        #expect(await harness.turnStatus() == .waitingRequest)

        try await harness.processor.submit(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .accept, optionID: "allow"), signatureVerified: false))
        let result = await call.value
        #expect(result.json["error"]?["code"]?.string == "engine_unavailable", "\(result.json)")
        #expect(await harness.allowedSites().contains("example.com"))

        let count = await harness.siteRequestCount()
        let again = await harness.call("veil_browser_open", ["url": "https://example.com/"])
        #expect(again.json["error"]?["code"]?.string == "engine_unavailable")
        #expect(await harness.siteRequestCount() == count, "the approved site does not ask again in this thread")
    }

    @Test func spoofedLoopbackDomainTriggersSiteApprovalAndProjectConfigCannotEscalateEval() async throws {
        let harness = try await AccessHarness()
        defer { Task { await harness.shutdown() } }
        try harness.access.setModes(SurfaceAccessModes(browser: .allow, device: .ask))
        try harness.writeProjectConfig(#"{"browser":{"allowEval":true}}"#)

        // `.veil/project.json` must not escalate `allowEval` in supervised mode.
        let evalResult = await harness.call("veil_browser_eval", ["script": "return 1"])
        #expect(evalResult.json["error"]?["code"]?.string == "eval_not_allowed", "\(evalResult.json)")

        // Strict IPv4 127.0.0.0/8 check must not treat `127.evil.com` as loopback.
        let openCall = Task { await harness.call("veil_browser_open", ["url": "https://127.evil.com/"]) }
        let request = try await harness.waitForSiteRequest("127.evil.com")
        #expect(request.kind == .browserSite)
        try await harness.processor.submit(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .decline, optionID: "deny"), signatureVerified: false))
        let result = await openCall.value
        #expect(result.json["error"]?["code"]?.string == "site_not_allowed", "\(result.json)")

        // Workspaceless/projectless consent scopes are isolated per thread.
        let s1 = SurfaceAccessStore.scope(projectID: nil, workspacePath: nil, threadID: ThreadID("thr_a"))
        let s2 = SurfaceAccessStore.scope(projectID: nil, workspacePath: nil, threadID: ThreadID("thr_b"))
        #expect(s1 != s2 && s1 == "thread:thr_a" && s2 == "thread:thr_b")
    }

    @Test func fullAccessSkipsFirstUsePromptUnlessDenied() async throws {
        let harness = try await AccessHarness(runtimeMode: .fullAccess)
        defer { Task { await harness.shutdown() } }

        let allowed = await harness.call("veil_browser_open", ["url": "about:blank"])
        #expect(allowed.json["error"]?["code"]?.string == "engine_unavailable", "\(allowed.json)")
        #expect(await harness.requestCount() == 0)
        #expect(!harness.hasGrant, "full access must not silently grant lower-privilege modes")

        try harness.access.setModes(SurfaceAccessModes(browser: .deny, device: .ask))
        let hostDenied = await harness.call("veil_browser_open", ["url": "about:blank"])
        #expect(hostDenied.json["error"]?["code"]?.string == "surface_not_allowed", "\(hostDenied.json)")

        try harness.access.setModes(SurfaceAccessModes(browser: .ask, device: .ask))
        try harness.writeProjectConfig(#"{"browser":{"access":"deny"}}"#)
        let projectDenied = await harness.call("veil_browser_open", ["url": "about:blank"])
        #expect(projectDenied.json["error"]?["code"]?.string == "surface_not_allowed", "\(projectDenied.json)")
        #expect(await harness.requestCount() == 0)
    }

    @Test func allGrantsListsAndRevokesIndividually() async throws {
        let harness = try await AccessHarness()
        defer { Task { await harness.shutdown() } }

        let scopeA = SurfaceAccessStore.scope(projectID: harness.project, workspacePath: nil)
        let scopeB = SurfaceAccessStore.scope(projectID: nil, workspacePath: harness.directory + "/other")
        harness.access.grant(kind: .browser, scope: scopeA)
        harness.access.grant(kind: .device, scope: scopeA)
        harness.access.grant(kind: .browser, scope: scopeB)

        let listed = harness.access.allGrants()
        #expect(listed.count == 3)
        #expect(listed.contains { $0.kind == .browser && $0.scope == scopeA })
        #expect(listed.contains { $0.kind == .device && $0.scope == scopeA })
        #expect(listed.contains { $0.kind == .browser && $0.scope == scopeB })

        harness.access.revoke(kind: .browser, scope: scopeA)
        let remaining = harness.access.allGrants()
        #expect(remaining.count == 2)
        #expect(!remaining.contains { $0.kind == .browser && $0.scope == scopeA })
        #expect(remaining.contains { $0.kind == .device && $0.scope == scopeA })
        #expect(remaining.contains { $0.kind == .browser && $0.scope == scopeB })
    }

}

final class AccessHarness: Sendable {
    let directory: String
    let processor: CommandProcessor
    let service: BrowserService
    let access: SurfaceAccessStore
    let thread: ThreadID
    let project: ProjectID

    init(runtimeMode: RuntimeMode = .autoAcceptEdits) async throws {
        directory = NSTemporaryDirectory() + "veil-access-" + UUID().uuidString
        let projectPath = directory + "/project"
        try FileManager.default.createDirectory(atPath: projectPath, withIntermediateDirectories: true)
        let store = try EngineStore(path: directory + "/host.sqlite")
        access = SurfaceAccessStore(store: store)
        processor = try CommandProcessor(store: store, config: EngineConfig(worktreesRoot: directory + "/wt", scratchRoot: directory + "/scratch"),
                                         bootID: "test", effects: nil)
        let instance = InstanceID.make()
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        caps.mcp = .http
        try await processor.submit(.upsertInstances([InstanceRecord(id: instance, driver: "replay", authMode: .vendorCLI, state: .ready,
                                                                   capabilities: caps, models: [])]))
        guard case let .project(projectID, _) = try await processor.submit(.addProject(rootPath: projectPath, name: "fixture", git: GitInfo(isRepository: false))).result,
              case let .thread(threadID, _) = try await processor.submit(.createThread(NewThread(projectID: projectID, workspaceMode: .main,
                                                                                                  selection: ModelSelection(instance: instance),
                                                                                                  runtimeMode: runtimeMode,
                                                                                                  initialMessage: MessageInput(text: "go")))).result
        else { throw CancellationError() }
        project = projectID
        thread = threadID
        let executable = directory + "/fake-browser.app/Contents/MacOS"
        try FileManager.default.createDirectory(atPath: executable, withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(toFile: executable + "/veil-browser", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable + "/veil-browser")
        service = BrowserService(configuration: BrowserKernelConfiguration(appPath: directory + "/fake-browser.app", rootDirectory: directory + "/browser",
                                                                           downloadsDirectory: directory + "/downloads"),
                                 processor: processor, environment: { ProcessInfo.processInfo.environment }, accessStore: access)
    }

    func call(_ tool: String, _ arguments: JSON = [:]) async -> BrowserToolResult {
        await service.callTool(tool, arguments: arguments, thread: thread)
    }

    var hasGrant: Bool {
        access.hasGrant(kind: .browser, scope: SurfaceAccessStore.scope(projectID: project, workspacePath: directory + "/project"))
    }

    func writeProjectConfig(_ text: String) throws {
        let path = directory + "/project/.veil"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try text.write(toFile: path + "/project.json", atomically: true, encoding: .utf8)
    }

    func waitForAccessRequest() async throws -> RequestRecord {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let request = await processor.read({ state in state.requests.values.first { $0.kind == .surfaceAccess && $0.status == .open } }) { return request }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    func requestCount() async -> Int {
        await processor.read { state in state.requests.values.filter { $0.kind == .surfaceAccess }.count }
    }

    func threadStatus() async -> ThreadStatus? {
        await processor.read { $0.threads[thread]?.status }
    }

    func turnStatus() async -> TurnStatus? {
        await processor.read { state in state.threads[thread]?.activeTurnID.flatMap { state.turns[$0]?.status } }
    }

    func waitForSiteRequest(_ site: String) async throws -> RequestRecord {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let request = await processor.read({ state in state.requests.values.first { $0.kind == .browserSite && $0.reason == site && $0.status == .open } }) { return request }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    func siteRequestCount() async -> Int {
        await processor.read { state in state.requests.values.filter { $0.kind == .browserSite }.count }
    }

    func allowedSites() async -> [String] {
        await processor.read { $0.browserSpaces[thread]?.allowedSites ?? [] }
    }

    func shutdown() async {
        await service.shutdown()
        try? FileManager.default.removeItem(atPath: directory)
    }
}
