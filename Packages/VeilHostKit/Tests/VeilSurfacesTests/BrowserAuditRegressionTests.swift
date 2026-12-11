import Foundation
import os
import Testing
import VeilEngine
@testable import VeilSurfaces
import VeilSystem

@Suite(.serialized) struct BrowserAuditRegressionTests {
    private static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    @Test func viewportResetRestoresOriginalSizeWithoutViewer() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try LoopbackHTTPServer { _ in
            .text(200, "<!doctype html><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>Viewport</title><main>Hello</main>", type: "text/html")
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        harness.service.recordKnownViewport(for: harness.thread, width: 960, height: 680, scale: 2)
        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/"), "show": false])
        #expect(opened.isError == false, "\(opened.json)")
        let page = try #require(await harness.service.pages(in: harness.thread).first)
        #expect(page.size.width == 960 && page.size.height == 680)

        let modified = await harness.call("veil_browser_viewport", ["width": 390, "height": 500, "scale": 2])
        #expect(modified.isError == false, "\(modified.json)")
        #expect(harness.service.viewportOverride(for: page.surface)?.width == 390)

        let reset = await harness.call("veil_browser_viewport", ["reset": true])
        #expect(reset.isError == false, "\(reset.json)")
        #expect(reset.json["width"]?.int == 960)
        #expect(reset.json["height"]?.int == 680)
        #expect(harness.service.viewportOverride(for: page.surface) == nil)
        #expect(page.size.width == 960 && page.size.height == 680)

        let metrics = try await page.driver.call("Page.getLayoutMetrics")
        let layoutViewport = metrics["cssLayoutViewport"]
        #expect(layoutViewport?["clientWidth"]?.int == 960)
        #expect(layoutViewport?["clientHeight"]?.int == 680)
        await harness.shutdown()
    }

    @Test func navigateBindsLoadStateToCommittedDocumentAndFailsOnTimeout() async throws {
        guard let app = Kernel.appPath else { return }
        let gif1x1 = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/fast":
                return .text(200, "<!doctype html><title>Fast</title><h1>Fast</h1>", type: "text/html")
            case "/delayed":
                return .text(200, "<!doctype html><title>Delayed</title><h1>Committed</h1><img src='/img-450'><button>Next</button>", type: "text/html")
            case "/img-450":
                try? await Task.sleep(for: .milliseconds(450))
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "image/gif", "Cache-Control": "no-store"], body: gif1x1)
            case "/delayed-dcl":
                return .text(200, "<!doctype html><title>DCL</title><h1>DCL</h1><img src='/img-1500'>", type: "text/html")
            case "/img-1500":
                try? await Task.sleep(for: .milliseconds(1500))
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "image/gif", "Cache-Control": "no-store"], body: gif1x1)
            case "/hanging-img":
                return .text(200, "<!doctype html><title>Hanging</title><h1>Committed</h1><img src='/hang'>", type: "text/html")
            case "/hang":
                try? await Task.sleep(for: .seconds(10))
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "image/gif", "Cache-Control": "no-store"], body: gif1x1)
            default:
                return .text(404, "missing")
            }
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/fast"), "show": false])
        #expect(opened.isError == false, "\(opened.json)")
        let page = try #require(await harness.service.pages(in: harness.thread).first)

        // waitUntil: "load" must wait for the new document's subresource rather than reading old document's load state.
        let loadStart = ContinuousClock.now
        let navLoad = await harness.call("veil_browser_navigate", ["url": JSON(base + "/delayed"), "waitUntil": "load"])
        let loadMs = Self.millis(.now - loadStart)
        #expect(navLoad.isError == false, "\(navLoad.json)")
        #expect(loadMs >= 380, "expected load to wait for /img-450, took \(loadMs) ms")
        let readyState = try await page.driver.call("Runtime.evaluate", ["expression": "document.readyState", "returnByValue": true])
        #expect(readyState["result"]?["value"]?.string == "complete")

        // waitUntil: "domcontentloaded" resolves once DOMContentLoaded fires without waiting for the 1500 ms image.
        let dclStart = ContinuousClock.now
        let navDCL = await harness.call("veil_browser_navigate", ["url": JSON(base + "/delayed-dcl"), "waitUntil": "domcontentloaded"])
        let dclMs = Self.millis(.now - dclStart)
        #expect(navDCL.isError == false, "\(navDCL.json)")
        #expect(dclMs < 1200, "domcontentloaded waited unnecessarily: \(dclMs) ms")

        // Timeout on waitForLoad must throw `timeout` (when committed) or `page_unresponsive` (when uncommitted), never return success.
        do {
            _ = try await harness.service.load(page, url: base + "/hanging-img", waitUntil: "load", limit: .milliseconds(450))
            Issue.record("Expected timeout error on hanging subresource")
        } catch let failure as StepFailure {
            #expect(failure.code == "timeout", "unexpected code: \(failure.code)")
            #expect(failure.details["committed"]?.bool == true)
        }

        let baseline = page.driver.navigationBaseline()
        do {
            try await harness.service.waitForLoad(page, waitUntil: "load", expectation: .newDocument, after: baseline, limit: .milliseconds(150))
            Issue.record("Expected page_unresponsive when uncommitted navigation times out")
        } catch let failure as StepFailure {
            #expect(failure.code == "page_unresponsive", "unexpected code: \(failure.code)")
            #expect(failure.details["committed"]?.bool == false)
        }
        await harness.shutdown()
    }

    @Test func cursorCuesNeverThrottleAgentActionsWithWatchingViewers() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try LoopbackHTTPServer { _ in
            .text(200, "<!doctype html><title>Cursor</title><button id='click' onclick='window.c=(window.c||0)+1'>Click</button>", type: "text/html")
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/"), "show": false])
        #expect(opened.isError == false, "\(opened.json)")
        let page = try #require(await harness.service.pages(in: harness.thread).first)
        let steps = JSON.array(Array(repeating: ["click": ["target": "css=#click"]], count: 6))

        let baselineStart = ContinuousClock.now
        let baseline = await harness.call("veil_browser_act", ["steps": steps, "snapshot": "none"])
        let baselineMs = Self.millis(.now - baselineStart)
        #expect(baseline.isError == false)
        #expect(baselineMs < 1200, "baseline 6 clicks took \(baselineMs) ms")

        let stream = try await harness.service.watch(page.surface, layer: true)
        let watcher = Task { for await _ in stream {} }
        let watchedStart = ContinuousClock.now
        let watched = await harness.call("veil_browser_act", ["steps": steps, "snapshot": "none"])
        let watchedMs = Self.millis(.now - watchedStart)
        watcher.cancel()
        _ = await watcher.value
        #expect(watched.isError == false)
        #expect(watchedMs < baselineMs + 450 && watchedMs < 1500, "watched 6 clicks blocked for \(watchedMs) ms (baseline \(baselineMs) ms)")
        await harness.shutdown()
    }

    @Test func viewportSnapshotScalesWithViewportNotOffscreenDOMAndDiffDetectsReorder() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/small", "/large":
                let rows = request.path == "/small" ? 100 : 5000
                let body = """
                <!doctype html><meta charset="utf-8"><title>Snapshot fixture</title>
                <main><h1>Snapshot fixture</h1><p>Visible summary</p><button>Inspect sample</button><div style="height:1200px"></div>
                """ + (0..<rows).map { "<div><button data-testid='row-\($0)'>Row \($0)</button></div>" }.joined() + "</main>"
                return .text(200, body, type: "text/html")
            case "/reorder":
                let body = """
                <!doctype html><title>Reorder</title>
                <main><button id="swap" onclick="document.querySelector('#rows').prepend(document.querySelector('#b'))">Swap</button>
                <div id="rows"><button id="a">Alpha</button><button id="b">Beta</button></div></main>
                """
                return .text(200, body, type: "text/html")
            default:
                return .text(404, "missing")
            }
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/small"), "show": false])
        #expect(opened.isError == false)

        let smallInteractive = await harness.call("veil_browser_snapshot", ["scope": "viewport", "detail": "interactive", "maxChars": 500])
        let smallFull = await harness.call("veil_browser_snapshot", ["scope": "viewport", "detail": "full", "maxChars": 1000])

        let navLarge = await harness.call("veil_browser_navigate", ["url": JSON(base + "/large"), "waitUntil": "load"])
        #expect(navLarge.isError == false)

        let tInteractive = ContinuousClock.now
        let largeInteractive = await harness.call("veil_browser_snapshot", ["scope": "viewport", "detail": "interactive", "maxChars": 500])
        let largeInteractiveMs = Self.millis(.now - tInteractive)
        #expect(largeInteractive.isError == false)
        #expect(largeInteractiveMs < 500, "large viewport interactive snapshot took \(largeInteractiveMs) ms")
        #expect(largeInteractive.text?.contains("button \"Inspect sample\"") == true, "\(largeInteractive.text ?? "")")
        #expect(!((largeInteractive.text ?? "").contains("Row 0")), "offscreen row leaked into viewport snapshot")
        #expect((smallInteractive.text ?? "").contains("button \"Inspect sample\""))

        let tFull = ContinuousClock.now
        let largeFull = await harness.call("veil_browser_snapshot", ["scope": "viewport", "detail": "full", "maxChars": 1000])
        let largeFullMs = Self.millis(.now - tFull)
        #expect(largeFull.isError == false)
        #expect(largeFullMs < 500, "large viewport full snapshot took \(largeFullMs) ms")
        #expect(largeFull.text?.contains("heading \"Snapshot fixture\"") == true, "\(largeFull.text ?? "")")
        #expect(largeFull.text?.contains("Visible summary") == true, "\(largeFull.text ?? "")")
        #expect(largeFull.text?.contains("button \"Inspect sample\"") == true, "\(largeFull.text ?? "")")
        #expect((smallFull.text ?? "").contains("Visible summary"))

        // Sibling reorder must not be reported as unchanged by SnapshotDiff.
        let navReorder = await harness.call("veil_browser_navigate", ["url": JSON(base + "/reorder"), "waitUntil": "load"])
        #expect(navReorder.isError == false)
        let before = await harness.call("veil_browser_snapshot", ["scope": "page"])
        #expect(before.isError == false)
        let swapped = await harness.call("veil_browser_act", ["steps": [["click": ["target": "css=#swap"]]], "snapshot": "none"])
        #expect(swapped.isError == false)
        let diff = await harness.call("veil_browser_snapshot", ["scope": "page", "diff": true])
        #expect(diff.isError == false)
        #expect(diff.json["unchanged"]?.bool == false, "reordered sibling reported unchanged: \(diff.text ?? "")")
        let diffText = diff.text ?? ""
        #expect(diffText.contains("Alpha") && diffText.contains("Beta"), "unexpected diff output: \(diffText)")
        await harness.shutdown()
    }

    @Test func layerFallbackRecoveryStopsVideoStreamingAndSymlinkProfilePersists() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try LoopbackHTTPServer { _ in
            .text(200, "<!doctype html><title>Layer & Profile</title><main>Persist</main>", type: "text/html")
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        // 1. Layer fallback recovery stops encoding immediately.
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/"), "show": false])
        #expect(opened.isError == false)
        let page = try #require(await harness.service.pages(in: harness.thread).first)
        let stream = try await harness.service.watch(page.surface, layer: true)
        let viewer = Task { for await _ in stream {} }
        let deadline = ContinuousClock.now + .seconds(8)
        while page.state.withLock({ $0.layer?.context ?? 0 }) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let original = try #require(page.state.withLock { $0.layer })
        if original.context > 0 {
            #expect(page.state.withLock { $0.streaming } == false)
            harness.service.layerReported(page, ["context": 0, "width": JSON(original.width), "height": JSON(original.height), "scale": JSON(original.scale)])
            #expect(page.state.withLock { $0.streaming } == true)
            harness.service.layerReported(page, ["context": JSON(Int(original.context)), "width": JSON(original.width), "height": JSON(original.height), "scale": JSON(original.scale)])
            #expect(page.state.withLock { $0.streaming } == false)
        }
        viewer.cancel()
        _ = await viewer.value
        await harness.shutdown()

        // 2. Persistent profile through /var symlink persists localStorage across kernel restarts (BRW-06).
        let symlinkRoot = NSTemporaryDirectory() + "veil-symlink-profile-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: symlinkRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: symlinkRoot) }

        func makeService() throws -> BrowserService {
            let store = try EngineStore(path: symlinkRoot + "/host.sqlite")
            let access = SurfaceAccessStore(store: store)
            try access.setModes(SurfaceAccessModes(browser: .allow, device: .ask))
            let processor = try CommandProcessor(
                store: store,
                config: EngineConfig(worktreesRoot: symlinkRoot + "/wt", scratchRoot: symlinkRoot + "/scratch"),
                bootID: "test",
                effects: nil
            )
            return BrowserService(
                configuration: BrowserKernelConfiguration(
                    appPath: app,
                    rootDirectory: symlinkRoot + "/browser",
                    downloadsDirectory: symlinkRoot + "/downloads"
                ),
                processor: processor,
                environment: { ProcessInfo.processInfo.environment },
                accessStore: access
            )
        }

        let firstService = try makeService()
        let firstSurface = try await firstService.openForPerson(thread: nil, url: base + "/")
        let firstPage = try #require(firstService.live(firstSurface))
        let waitDeadline = ContinuousClock.now + .seconds(5)
        while !firstPage.driver.hasReachedLoadState("load") && ContinuousClock.now < waitDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        _ = try await firstPage.driver.call("Runtime.evaluate", [
            "expression": "localStorage.setItem('veil_persist', 'ok-42'); localStorage.getItem('veil_persist')",
            "returnByValue": true,
        ])
        await firstService.shutdown()

        let secondService = try makeService()
        defer { Task { await secondService.shutdown() } }
        let secondSurface = try await secondService.openForPerson(thread: nil, url: base + "/")
        let secondPage = try #require(secondService.live(secondSurface))
        let secondDeadline = ContinuousClock.now + .seconds(5)
        while !secondPage.driver.hasReachedLoadState("load") && ContinuousClock.now < secondDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let readBack = try await secondPage.driver.call("Runtime.evaluate", [
            "expression": "localStorage.getItem('veil_persist')",
            "returnByValue": true,
        ])
        #expect(readBack["result"]?["value"]?.string == "ok-42")
        await secondService.shutdown()
    }

    @Test func effectiveNavigationPolicyPreservesAllowAllWithDeniedHostsAndCancelsTimedOutPermissions() async throws {
        let dir = NSTemporaryDirectory() + "veil-batch3-policy-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let store = try EngineStore(path: dir + "/host.sqlite")
        let access = SurfaceAccessStore(store: store)
        let processor = try CommandProcessor(
            store: store,
            config: EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch"),
            bootID: "test",
            effects: nil
        )
        let instance = InstanceID.make()
        let caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        try await processor.submit(.upsertInstances([
            InstanceRecord(id: instance, driver: "replay", authMode: .vendorCLI, state: .ready, capabilities: caps, models: []),
        ]))
        let projDir = dir + "/proj"
        try FileManager.default.createDirectory(atPath: projDir, withIntermediateDirectories: true)
        guard case let .project(projectID, _) = try await processor.submit(.addProject(rootPath: projDir, name: "p", git: GitInfo(isRepository: false))).result,
              case let .thread(thread, _) = try await processor.submit(.createThread(NewThread(
                  projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: instance),
                  runtimeMode: .fullAccess, initialMessage: MessageInput(text: "go")))).result else {
            Issue.record("failed setup"); return
        }
        let service = BrowserService(
            configuration: BrowserKernelConfiguration(appPath: dir + "/fake.app", rootDirectory: dir + "/b", downloadsDirectory: dir + "/d"),
            processor: processor,
            environment: { [:] },
            accessStore: access
        )
        defer { Task { await service.shutdown() } }

        try service.settingsStore.setSettings(BrowserHostSettingsRecord(
            defaultBrowsePolicy: .allow,
            siteRules: [BrowserSiteRuleRecord(pattern: "blocked.example.com", browse: .deny)]
        ))
        let policy = await service.effectiveNavigationPolicy(for: thread, controller: .agent(thread))
        #expect(policy["allowAll"]?.bool == true)
        #expect(policy["deniedHosts"]?.array?.compactMap { $0.string } == ["blocked.example.com"])

        let surface = SurfaceID.make()
        _ = try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: surface, threadID: thread, origin: .agent, url: "https://example.com"))))
        _ = try await processor.submit(.browser(.requestPermission(page: surface, prompt: 42, origin: "example.com", permissions: ["webmcp:ping"])))
        let req = try #require(await processor.read { $0.requests.values.first { $0.nativeID == "browser-permission:\(surface.rawValue):42" } })
        let approved = await service.waitForTimedPermissionApproval(req, timeout: .milliseconds(50))
        #expect(approved == false)
        let after = await processor.read { $0.requests[req.id]?.status }
        #expect(after == .resolved)
        await service.shutdown()
    }

    @Test func waitForCursorArrivalCancellationAndShutdownNeverHang() async throws {
        let dir = NSTemporaryDirectory() + "veil-batch3-cursor-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let store = try EngineStore(path: dir + "/host.sqlite")
        let access = SurfaceAccessStore(store: store)
        let processor = try CommandProcessor(store: store, config: EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch"), bootID: "test", effects: nil)
        let service = BrowserService(
            configuration: BrowserKernelConfiguration(appPath: dir + "/fake.app", rootDirectory: dir + "/b", downloadsDirectory: dir + "/d"),
            processor: processor,
            environment: { [:] },
            accessStore: access
        )
        let surface = SurfaceID.make()
        let channel = DevToolsChannel(page: 1) { _ in }
        let page = LivePage(surface: surface, kernelPage: 1, threadID: nil, driver: PageDriver(page: 1, channel: channel))
        let watcherID = UUID()
        let (_, cont) = AsyncStream<WatchEvent>.makeStream()
        page.state.withLock { $0.watchers[watcherID] = cont }
        service.state.withLock { $0.pages[surface] = page }

        let cancelledDone = OSAllocatedUnfairLock(initialState: false)
        let cancelledTask = Task {
            await service.waitForCursorArrival(surface: surface, moveSeq: 1, maxWait: .seconds(10))
            cancelledDone.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(30))
        cancelledTask.cancel()
        for _ in 0..<50 where !cancelledDone.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cancelledDone.withLock { $0 })

        let shutdownDone = OSAllocatedUnfairLock(initialState: false)
        _ = Task {
            await service.waitForCursorArrival(surface: surface, moveSeq: 2, maxWait: .seconds(10))
            shutdownDone.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(30))
        await service.shutdown()
        for _ in 0..<50 where !shutdownDone.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(shutdownDone.withLock { $0 })
    }

    @Test func redirectValidationBlocksDisallowedRedirectHopsAndCapsBytes() async throws {
        let hitTarget = OSAllocatedUnfairLock(initialState: false)
        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/redirect":
                return LoopbackHTTPServer.Response(status: 302, headers: ["Location": "/forbidden"], body: Data())
            case "/forbidden":
                hitTarget.withLock { $0 = true }
                return .text(200, "secret")
            case "/large":
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "application/octet-stream"], body: Data(repeating: 65, count: 4096))
            default:
                return .text(404, "missing")
            }
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        await #expect(throws: StepFailure.self) {
            _ = try await ActionRunner.fetchValidatedData(
                from: URL(string: base + "/redirect")!,
                timeoutSeconds: 5,
                maxBytes: 4096,
                validateURL: { next in
                    if next.contains("/forbidden") {
                        throw StepFailure("site_not_allowed", ["reason": "redirect_blocked"])
                    }
                }
            )
        }
        #expect(hitTarget.withLock { $0 } == false)

        await #expect(throws: StepFailure.self) {
            _ = try await ActionRunner.fetchValidatedData(
                from: URL(string: base + "/large")!,
                timeoutSeconds: 5,
                maxBytes: 128,
                validateURL: { _ in }
            )
        }
    }

    @Test func readNodeRedactsPasswordAndSensitiveAutocompleteValues() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><body>
          <input id="pw" type="password" value="s3cr3t-pw">
          <input id="otp" autocomplete="shipping one-time-code" value="998877">
          <input id="pub" type="text" value="visible-text">
        </body></html>
        """
        let server = try LoopbackHTTPServer { _ in .text(200, html, type: "text/html") }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/"), "show": false])
        #expect(opened.isError == false, "\(opened.json)")
        let page = try #require(await harness.service.pages(in: harness.thread).first)
        let frame = try #require(page.driver.mainFrame)

        for (selector, expected) in [("#pw", "•••"), ("#otp", "•••"), ("#pub", "visible-text")] {
            let doc = try await page.driver.call("DOM.getDocument", ["depth": 1])
            let rootID = try #require(doc["root"]?["nodeId"]?.int)
            let queried = try await page.driver.call("DOM.querySelector", ["nodeId": JSON(rootID), "selector": JSON(selector)])
            let nodeID = try #require(queried["nodeId"]?.int)
            let described = try await page.driver.call("DOM.describeNode", ["nodeId": JSON(nodeID)])
            let backendID = try #require(described["node"]?["backendNodeId"]?.int)
            let read = try await page.driver.helper("readNode", node: backendID, frame: frame.id, [JSON("VALUE")])
            #expect(read["value"]?.string == expected)
            #expect(read["attr"]?.string == expected)
        }
        await harness.shutdown()
    }
}
