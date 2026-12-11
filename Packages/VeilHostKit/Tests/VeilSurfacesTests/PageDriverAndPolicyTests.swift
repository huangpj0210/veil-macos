import Foundation
import os
import Testing
import VeilEngine
@testable import VeilSurfaces
import VeilSystem

@Suite(.serialized) struct PageDriverAndPolicyTests {
    @Test func pageDriverIgnoresExtensionNoiseAndResolvesNetworkIdleAcrossSPANavigation() async throws {
        let channelBox = OSAllocatedUnfairLock<DevToolsChannel?>(initialState: nil)
        let channel = DevToolsChannel(page: 1) { outbound in
            if let req = try? JSON.parse(outbound), let id = req["id"] {
                let reply: JSON = ["id": id, "result": [:]]
                channelBox.withLock { $0 }?.receive(reply.data())
            }
        }
        channelBox.withLock { $0 = channel }
        let driver = PageDriver(page: 1, channel: channel)
        await driver.start(consoleCapture: true)

        func feed(_ method: String, _ params: JSON) async throws {
            let payload: JSON = ["method": JSON(method), "params": params]
            channel.receive(payload.data())
            try await Task.sleep(for: .milliseconds(20))
        }

        try await feed("Page.frameNavigated", [
            "frame": ["id": "main", "loaderId": "L1", "url": "http://127.0.0.1:8080/"],
        ])
        try await feed("Page.lifecycleEvent", ["frameId": "main", "loaderId": "L1", "name": "DOMContentLoaded"])
        try await feed("Page.lifecycleEvent", ["frameId": "main", "loaderId": "L1", "name": "load"])

        // Internal chrome-extension://invalid/ probes must not increment inflight or emit network diagnostics.
        try await feed("Network.requestWillBeSent", [
            "requestId": "ext-1",
            "request": ["method": "GET", "url": "chrome-extension://invalid/"],
        ])
        try await feed("Network.loadingFailed", [
            "requestId": "ext-1",
            "errorText": "net::ERR_BLOCKED_BY_CLIENT",
        ])
        #expect(driver.network.inflight == 0)
        #expect(driver.diagnostics(after: 0).isEmpty)

        // Real XHR holds networkidle false until finished + 500 ms quiet.
        try await feed("Network.requestWillBeSent", [
            "requestId": "xhr-1",
            "request": ["method": "GET", "url": "http://127.0.0.1:8080/api/items"],
        ])
        #expect(driver.network.inflight == 1)
        #expect(!driver.hasReachedLoadState("networkidle"))

        try await feed("Network.loadingFinished", ["requestId": "xhr-1"])
        #expect(driver.network.inflight == 0)
        try await Task.sleep(for: .milliseconds(550))
        #expect(driver.hasReachedLoadState("networkidle"))

        // SPA history.pushState clears stale networkIdle and waits for fresh 500 ms quietness.
        try await feed("Page.lifecycleEvent", ["frameId": "main", "loaderId": "L1", "name": "networkIdle"])
        try await feed("Page.navigatedWithinDocument", ["frameId": "main", "url": "http://127.0.0.1:8080/search"])
        #expect(!driver.hasReachedLoadState("networkidle"))
        try await Task.sleep(for: .milliseconds(550))
        #expect(driver.hasReachedLoadState("networkidle"))
    }

    @Test func physicalKeyCodesResolveWindowsVirtualKeyCodes() throws {
        #expect(Keys.definition(forCode: "KeyA")?.keyCode == 65)
        #expect(Keys.definition(forCode: "Digit1")?.keyCode == 49)
        #expect(Keys.definition(forCode: "Minus")?.keyCode == 189)
        #expect(Keys.definition(forCode: "Enter")?.keyCode == 13)
        #expect(Keys.definition(forCode: "Numpad1")?.keyCode == 97)
        #expect(Keys.definition(forCode: "NumpadAdd")?.keyCode == 107)
        #expect(Keys.definition("!")?.keyCode == 0)

        let keyDefinition = Keys.definition("!")
        let codeDefinition = Keys.definition(forCode: "Digit1")
        let definition = (keyDefinition?.keyCode ?? 0) != 0 ? keyDefinition : (codeDefinition ?? keyDefinition)
        #expect(definition?.keyCode == 49)
    }

    @Test func subframesAndCustomSchemesDoNotTriggerSiteApprovalPrompts() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>Subframe Policy</title></head><body>
        <h1>Main Page</h1>
        <iframe src="bitbrowser://cc/"></iframe>
        <iframe src="http://127.0.0.1:1/unreachable-subframe"></iframe>
        <iframe src="https://subframe.invalid.example/"></iframe>
        </body></html>
        """
        let server = try LoopbackHTTPServer { _ in
            .text(200, html, type: "text/html")
        }
        defer { server.stop() }

        let harness = try await Harness(app: app, runtimeMode: .autoAcceptEdits)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/")])
        #expect(opened.isError == false, "\(opened.json.text)")

        // Wait briefly to allow iframe navigation hooks to fire in CEF.
        try await Task.sleep(for: .milliseconds(300))
        let siteRequests = await harness.processor.read { state in
            state.requests.values.filter { $0.kind == .browserSite }
        }
        #expect(siteRequests.isEmpty)
    }
}
