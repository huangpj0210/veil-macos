import Darwin
import Foundation
import Testing
@testable import VeilEngine
@testable import VeilSurfaces
@testable import VeilSystem

@Suite(.serialized) struct BrowserControlHardeningTests {
    @Test func evaluationCannotUseAControlGrantFromBeforeTakeover() async throws {
        let harness = try await Harness(app: Kernel.appPath ?? "/unused", runtimeMode: .fullAccess)
        let service = harness.service
        let thread = harness.thread
        let grant = try await service.acquire(thread, deadline: .now + .seconds(1))
        try await service.control(thread: thread, action: "takeover", activePage: nil)
        await #expect(throws: BrowserService.Refusal.self) {
            try await service.checkEvaluationControl(thread, epoch: grant.epoch)
        }
        try await service.control(thread: thread, action: "return", activePage: nil)
        let next = try await service.acquire(thread, deadline: .now + .seconds(1))
        #expect(next.epoch != grant.epoch)
        await #expect(throws: BrowserService.Refusal.self) {
            try await service.checkEvaluationControl(thread, epoch: grant.epoch)
        }
        try await service.checkEvaluationControl(thread, epoch: next.epoch)
        await harness.shutdown()
    }

    @Test func delayedHandbackCannotRevokeLaterGrant() async throws {
        let harness = try await Harness(app: Kernel.appPath ?? "/unused", runtimeMode: .fullAccess)
        defer { Task { await harness.shutdown() } }
        let thread = harness.thread
        let service = harness.service
        try await service.control(thread: thread, action: "takeover", activePage: nil)
        try await service.control(thread: thread, action: "return", activePage: nil)
        let handback = try #require(await harness.processor.read { $0.browserSpaces[thread] })
        let current = try await service.acquire(thread, deadline: .now + .seconds(1))
        // Simulate the subscription catching up after acquire completed.
        service.state.withLock { $0.spaces[thread] = current }
        await service.react(.browserSpace(handback), seq: 1)
        try await service.checkEvaluationControl(thread, epoch: current.epoch)
        try await service.control(thread: thread, action: "takeover", activePage: nil)
        await #expect(throws: BrowserService.Refusal.self) {
            try await service.checkEvaluationControl(thread, epoch: current.epoch)
        }
    }

    @Test func revokedEvaluationIsNeverTransmitted() async {
        let channel = DevToolsChannel(page: 1) { _ in Issue.record("revoked operation reached the kernel") }
        await #expect(throws: CDPError.closed) {
            _ = try await channel.call("Runtime.evaluate", [:], timeout: .seconds(1)) { _ in false }
        }
    }

    @Test func invalidArgumentsDoNotCrashHost() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        defer { fixture.server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
        #expect(opened.isError == false, "\(opened.json)")
        let epoch = opened.json["epoch"]?.int ?? 0

        let stopNav = await harness.call("veil_browser_navigate", ["action": "stop"])
        #expect(stopNav.isError == true)
        #expect(stopNav.json["error"]?["code"]?.string == "invalid_argument")
        #expect(stopNav.json["error"]?["field"]?.string == "action")

        let emptyNav = await harness.call("veil_browser_navigate", ["action": ""])
        #expect(emptyNav.isError == true)
        #expect(emptyNav.json["error"]?["code"]?.string == "invalid_argument")
        #expect(emptyNav.json["error"]?["field"]?.string == "action")

        let negEpoch = await harness.call("veil_browser_act", [
            "epoch": JSON(-1),
            "steps": [["click": ["target": "css=button"]]],
        ])
        #expect(negEpoch.isError == true)
        #expect(negEpoch.json["error"]?["code"]?.string == "invalid_argument")
        #expect(negEpoch.json["error"]?["field"]?.string == "epoch")

        let hugeScroll = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["scroll": ["dx": JSON(1e300)]]],
        ])
        #expect(hugeScroll.isError == false, "\(hugeScroll.json)")

        let hugeWheel = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["pointer": ["action": "wheel", "x": 1, "y": 1, "dy": JSON(1e21)]]],
        ])
        #expect(hugeWheel.isError == false, "\(hugeWheel.json)")

        let badScroll = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["scroll": ["dx": "bad"]]],
        ])
        #expect(badScroll.isError == true)
        #expect(badScroll.json["failed"]?["code"]?.string == "invalid_argument", "\(badScroll.json)")

        let badWheel = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["pointer": ["action": "wheel", "x": 1, "y": 1, "dy": "bad"]]],
        ])
        #expect(badWheel.isError == true)
        #expect(badWheel.json["failed"]?["code"]?.string == "invalid_argument", "\(badWheel.json)")

        await harness.shutdown()
    }

    @Test func omittedEpochStillDetectsStaleEpochAfterHumanActivity() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        defer { fixture.server.stop() }
        let harness = try await Harness(app: app)

        let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
        #expect(opened.isError == false)
        let surfaceID = try #require(await harness.processor.read { state in
            state.browserPages.values.first { $0.threadID == harness.thread && $0.status == .open }?.id
        })

        // Release agent control via takeover + return so the space is idle (.none).
        try await harness.service.control(thread: harness.thread, action: "takeover", activePage: nil)
        try await harness.service.control(thread: harness.thread, action: "return", activePage: nil)
        _ = try await harness.processor.submit(.browser(.humanInput(page: surfaceID)))

        let idler = Task {
            try? await Task.sleep(for: .milliseconds(150))
            _ = try? await harness.processor.submit(.browser(.humanIdle(thread: harness.thread)))
        }
        defer { idler.cancel() }

        let stale = await harness.call("veil_browser_act", [
            "steps": [["click": ["target": "testid=count"]]],
        ])
        #expect(stale.isError == true)
        #expect(stale.json["error"]?["code"]?.string == "stale_snapshot", "\(stale.json)")
        await harness.shutdown()
    }

    @Test func takeoverCancelsInFlightWaitWithoutLeakingPageContent() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        defer { fixture.server.stop() }
        let harness = try await Harness(app: app)

        let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
        #expect(opened.isError == false)
        let epoch = opened.json["epoch"]?.int ?? 0

        let started = ContinuousClock.now
        let acting = Task {
            await harness.call("veil_browser_act", [
                "epoch": JSON(epoch),
                "steps": [["wait": ["for": "css=#never-appears", "timeoutMs": 10_000]]],
            ])
        }
        try await Task.sleep(for: .milliseconds(200))
        try await harness.service.control(thread: harness.thread, action: "takeover", activePage: nil)
        let result = await acting.value
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .seconds(4), "takeover took \(elapsed)")
        #expect(result.isError == true)
        #expect(result.json["stopped"]?["code"]?.string == "control_taken"
                || result.json["error"]?["code"]?.string == "control_taken", "\(result.json)")
        #expect(result.json["snapshot"] == nil)
        #expect(result.json["diagnostics"] == nil)
        await harness.shutdown()
    }

    @Test func popupBudgetAndNoGestureBlocking() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>Popups</title></head><body>
        <button id="burst" type="button" onclick="for (var i = 0; i < 12; i++) window.open('/blank?i=' + i)">Open popups</button>
        <script>window.open('/blank?unrequested=1');</script>
        </body></html>
        """
        let server = try LoopbackHTTPServer { req in
            if req.path == "/popup-test" {
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8))
            }
            return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data("<html><body>blank</body></html>".utf8))
        }
        defer { server.stop() }
        let harness = try await Harness(app: app)

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/popup-test")])
        #expect(opened.isError == false)
        let epoch = opened.json["epoch"]?.int ?? 0

        try await Task.sleep(for: .milliseconds(350))
        let beforeBurst = await harness.call("veil_browser_pages")
        #expect(beforeBurst.json["pages"]?.array?.count == 1, "\(beforeBurst.json)")

        let clicked = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["click": ["target": "css=#burst"]]],
        ])
        #expect(clicked.isError == false, "\(clicked.json)")
        try await Task.sleep(for: .milliseconds(400))

        let afterBurst = await harness.call("veil_browser_pages")
        let pageCount = afterBurst.json["pages"]?.array?.count ?? 0
        #expect(pageCount >= 1 && pageCount <= BrowserService.pageBudget, "pageCount=\(pageCount)")
        await harness.shutdown()
    }

    @Test func kernelCrashFinishesWatchersAndShutdownPreservesOpenPages() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        defer { fixture.server.stop() }

        // 1. Kernel crash finishes live watcher streams promptly.
        do {
            let harness = try await Harness(app: app)
            let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
            #expect(opened.isError == false)
            let surfaceID = try #require(await harness.processor.read { state in
                state.browserPages.values.first { $0.threadID == harness.thread && $0.status == .open }?.id
            })

            let stream = try await harness.service.watch(surfaceID)
            let watcherDone = Task {
                for await _ in stream {}
            }
            defer { watcherDone.cancel() }

            let kernel = try await harness.service.kernel()
            kernel.process.signalGroup(SIGKILL)

            let finishedInTime = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await watcherDone.value
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(4))
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            #expect(finishedInTime)
            await harness.shutdown()
        }

        // 2. Normal shutdown does not mark open pages as .closed in engine state.
        do {
            let harness = try await Harness(app: app)
            let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
            #expect(opened.isError == false)
            let surfaceID = try #require(await harness.processor.read { state in
                state.browserPages.values.first { $0.threadID == harness.thread && $0.status == .open }?.id
            })
            await harness.shutdown()
            let status = await harness.processor.read { $0.browserPages[surfaceID]?.status }
            #expect(status == .open)
        }
    }

    @Test func takeoverRefusesAllToolsWithoutLeakingPageListOrURLs() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        defer { fixture.server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let targetURL = fixture.base + "/index.html"
        let opened = await harness.call("veil_browser_open", ["url": JSON(targetURL)])
        #expect(opened.isError == false)

        func assertControlTakenClean(_ result: BrowserToolResult, tool: String) {
            #expect(result.isError == true, "\(tool): \(result.json)")
            #expect(result.json["error"]?["code"]?.string == "control_taken", "\(tool): \(result.json)")
            #expect(result.json["error"]?["pages"] == nil, "\(tool): leaked pages")
            #expect(result.json["pages"] == nil, "\(tool): leaked pages")
            #expect(result.json["snapshot"] == nil, "\(tool): leaked snapshot")
            #expect(!result.json.text.contains("Veil fixture"), "\(tool): leaked title")
            #expect(!result.json.text.contains(fixture.base), "\(tool): leaked url")
            #expect(!(result.text ?? "").contains("Veil fixture"), "\(tool): leaked title in text")
            #expect(!(result.text ?? "").contains(fixture.base), "\(tool): leaked url in text")
        }

        let calls: [(String, JSON)] = [
            ("veil_browser_open", ["url": JSON(targetURL)]),
            ("veil_browser_navigate", ["page": "p99", "action": "reload"]),
            ("veil_browser_pages", ["close": ["p99"]]),
            ("veil_browser_snapshot", ["page": "p99"]),
            ("veil_browser_act", ["page": "p99", "steps": [["click": ["target": "css=button"]]]]),
            ("veil_browser_screenshot", ["page": "p99"]),
            ("veil_browser_console", ["page": "p99"]),
            ("veil_browser_finish", ["keep": ["p99"]]),
            ("veil_browser_eval", ["page": "p99", "script": "return 1"]),
            ("veil_browser_query", ["page": "p99", "target": "css=button"]),
            ("veil_browser_inspect", ["page": "p99", "x": 10, "y": 10]),
            ("veil_browser_viewport", ["page": "p99", "width": 390, "height": 844]),
            ("veil_browser_present", ["visible": true]),
            ("veil_browser_clipboard", ["action": "read"]),
            ("veil_browser_assets", ["page": "p99", "action": "list"]),
            ("veil_browser_read", ["page": "p99"]),
            ("veil_browser_webmcp", ["page": "p99", "action": "list"]),
        ]

        // 1. Explicit takeover
        try await harness.service.control(thread: harness.thread, action: "takeover", activePage: nil)
        for (name, args) in calls {
            assertControlTakenClean(await harness.call(name, args), tool: "takeover/\(name)")
        }
        assertControlTakenClean(await harness.call("veil_browser_handoff", ["note": "need login"]), tool: "takeover/handoff")

        // 2. Return control, then enter explicit handoff and verify the same guarantee.
        try await harness.service.control(thread: harness.thread, action: "return", activePage: nil)
        let handoff = await harness.call("veil_browser_handoff", ["note": "Please sign in"])
        #expect(handoff.isError == false)
        for (name, args) in calls {
            assertControlTakenClean(await harness.call(name, args), tool: "handoff/\(name)")
        }
        await harness.shutdown()
    }

    @Test func openRejectsDangerousSchemesWithoutNavigating() async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        for url in ["data:text/html,<script>1</script>", "javascript:alert(1)", "blob:https://example.com/1"] {
            let result = await harness.call("veil_browser_open", ["url": JSON(url)])
            #expect(result.isError == true, "Expected \(url) to be rejected")
        }
        await harness.shutdown()
    }

    @Test func authRequiredAndCertificateErrorTriggerAutomaticHandoffDuringAgentControl() async throws {
        let harness = try await Harness(app: Kernel.appPath ?? "/unused", runtimeMode: .fullAccess)
        defer { Task { await harness.shutdown() } }
        let thread = harness.thread
        let service = harness.service
        _ = try await service.acquire(thread, deadline: .now + .seconds(1))

        let stamp = ProcessStamp(pid: getpid(), startSeconds: 1, startMicros: 0)
        let channel = DevToolsChannel(page: 1) { _ in }
        let page = LivePage(surface: SurfaceID("srf_auth1"), kernelPage: 1, threadID: thread, incognito: false,
                            driver: PageDriver(page: 1, channel: channel), kernelStamp: stamp)

        await service.automaticHandoff(page: page, reason: "signin", note: "auth.example.com")
        let space = try #require(await harness.processor.read { $0.browserSpaces[thread] })
        #expect(space.controller == .human(hold: .handoff))
        let reqID = try #require(space.handoffRequestID)
        let req = try #require(await harness.processor.read { $0.requests[reqID] })
        #expect(req.status == .open)
        #expect(req.kind == .browserHandoff)

        // When human already controls the space, a subsequent certificate error must not overwrite control.
        let beforeRequests = await harness.processor.read { $0.requests.count }
        await service.automaticHandoff(page: page, reason: "confirmation", note: "expired.example.com")
        let afterRequests = await harness.processor.read { $0.requests.count }
        #expect(beforeRequests == afterRequests)
    }
}
