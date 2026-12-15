import Foundation
import Testing
import VeilEngine
@testable import VeilSurfaces

@Suite(.serialized) struct BrowserTabTests {
    @Test func addressMatchingPreservesRoutesAndQueryParameters() {
        #expect(BrowserService.sameAddress("https://Example.org:443", "https://example.org/"))
        #expect(BrowserService.sameAddress("http://localhost:80?x=1", "http://localhost/?x=1"))
        #expect(!BrowserService.sameAddress("https://example.org/a", "https://example.org/A"))
        #expect(!BrowserService.sameAddress("https://example.org/a", "https://example.org/a/"))
        #expect(!BrowserService.sameAddress("https://example.org/#a", "https://example.org/#b"))
        #expect(!BrowserService.sameAddress("http://localhost/?id=1", "http://localhost/?id=2"))
        #expect(!BrowserService.sameAddress("http://localhost/a%2Fb", "http://localhost/a/b"))
    }

    @Test func openReusesLiveStateAndSelectsTheRightTab() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        defer { fixture.server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        let url = JSON(fixture.base + "/")
        let first = await harness.call("veil_browser_open", ["url": url, "show": false])
        #expect(first.json["page"] == "p1" && first.json["reused"] == false)
        let changed = await harness.call("veil_browser_act", ["steps": [["click": ["target": "testid=count"]]]])
        #expect(changed.text?.contains("Clicked 1") == true)
        let parallel = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/second.html"), "newTab": true])
        #expect(parallel.json["page"] == "p2" && parallel.json["reused"] == false)

        // Omit the root slash. The first page must be selected without losing its JS state.
        let again = await harness.call("veil_browser_open", ["url": JSON(fixture.base)])
        #expect(again.json["page"] == "p1" && again.json["reused"] == true)
        #expect(again.json["navigation"]?["unchanged"] == true)
        #expect(again.text?.contains("Clicked 1") == true)
        let pages = await harness.service.spacePages(harness.thread)
        #expect(pages.count == 2)
        #expect(harness.service.presentState(for: harness.thread).surfaceID == pages.first?.id)
        let background = try #require(pages.last?.id)
        try await harness.processor.submit(.browser(.pageUpdated(page: background, url: nil, title: "background update")))
        let snapshot = await harness.call("veil_browser_snapshot")
        #expect(snapshot.json["page"] == "p1")
        let moved = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/popup.html")])
        #expect(moved.json["page"] == "p1" && moved.json["reused"] == true)
        #expect(moved.text?.contains("Popup page") == true)
        let remaining = await harness.service.spacePages(harness.thread)
        #expect(remaining.map(\.id) == pages.map(\.id))
    }

    @Test func cleanupProtectsHumanAndMarkedTabsAndValidatesTheWholeBatch() async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        let thread = harness.thread
        let touched = SurfaceID.make()
        for seed in [
            BrowserPageSeed(id: SurfaceID.make(), threadID: thread, origin: .user, url: "about:blank"),
            BrowserPageSeed(id: touched, threadID: thread, origin: .agent, url: "about:blank"),
            BrowserPageSeed(id: SurfaceID.make(), threadID: thread, origin: .agent, url: "about:blank", lifecycleMark: .deliverable),
            BrowserPageSeed(id: SurfaceID.make(), threadID: thread, origin: .agent, url: "about:blank", lifecycleMark: .handoff),
            BrowserPageSeed(id: SurfaceID.make(), threadID: thread, origin: .agent, openedBy: touched, url: "about:blank"),
        ] {
            try await harness.processor.submit(.browser(.pageOpened(seed)))
        }
        try await harness.processor.submit(.browser(.humanInput(page: touched)))
        try await harness.processor.submit(.browser(.humanIdle(thread: thread)))
        let opened = await harness.call("veil_browser_open")
        #expect(opened.json["page"] == "p6")
        let bad = await harness.call("veil_browser_pages", ["close": ["p5", "p2"]])
        #expect(bad.json["error"]?["code"] == "invalid_argument")
        let missing = await harness.call("veil_browser_pages", ["closeOthers": "p99"])
        #expect(missing.json["error"]?["code"] == "page_closed")
        let ambiguous = await harness.call("veil_browser_pages", ["close": ["p5"], "closeOthers": "p6"])
        #expect(ambiguous.json["error"]?["code"] == "invalid_argument")
        let cleaned = await harness.call("veil_browser_pages", ["closeOthers": "p6"])
        #expect(cleaned.json["closed"] == ["p5"])
        let pages = try #require(cleaned.json["pages"]?.array)
        #expect(pages.compactMap { $0["page"]?.string } == ["p1", "p2", "p3", "p4", "p6"])
        #expect(pages.first { $0["page"] == "p2" }?["closable"] == false)
        #expect(pages.last?["active"] == true && pages.last?["reusable"] == true)
        let finished = await harness.call("veil_browser_finish", ["keep": ["p3", "p4"]])
        #expect(finished.json["closed"] == ["p6"])
        #expect(finished.json["preserved"] == 2)
    }

    @Test func exactMatchCanRevisitADeliveryButNeverReplaceIt() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        defer { fixture.server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        let url = JSON(fixture.base + "/#report")
        let opened = await harness.call("veil_browser_open", ["url": url])
        #expect(opened.json["navigation"]?["url"] == url)
        let finished = await harness.call("veil_browser_finish", ["keep": ["p1"]])
        #expect(finished.json["kept"] == ["p1"])
        let again = await harness.call("veil_browser_open", ["url": url])
        #expect(again.json["page"] == "p1" && again.json["navigation"]?["unchanged"] == true)
        let other = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/#settings")])
        #expect(other.json["page"] == "p2" && other.json["reused"] == false)
        let cleaned = await harness.call("veil_browser_pages", ["closeOthers": "p1"])
        #expect(cleaned.json["closed"] == ["p2"])
        #expect(cleaned.json["pages"]?[0]?["url"] == url)
        #expect(cleaned.json["pages"]?[0]?["mark"] == "deliverable")
    }

    @Test func failedFirstNavigationDoesNotConsumeATabAndNeverClosesAReusedOne() async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        // Chromium rejects port 1 without a network request.
        let blocked: JSON = ["url": "http://127.0.0.1:1/"]
        let failed = await harness.call("veil_browser_open", blocked)
        #expect(failed.json["error"]?["code"] == "navigation_failed")
        #expect(await harness.service.spacePages(harness.thread).isEmpty)
        let blank = await harness.call("veil_browser_open")
        #expect(blank.json["page"] == "p2")
        let retry = await harness.call("veil_browser_open", blocked)
        #expect(retry.isError)
        #expect(await harness.service.spacePages(harness.thread).compactMap(\.label) == ["p2"])
    }

    @Test func reuseWorksAtCapacityButIncognitoAndTemporaryTabsStaySeparate() async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }
        let invalid = await harness.call("veil_browser_open", ["newTab": "true"])
        #expect(invalid.json["error"]?["field"] == "newTab")
        for options: JSON in [[:], ["incognito": true], ["incognito": true], ["lifecycle": "ephemeral"]] {
            let new = await harness.call("veil_browser_open", options)
            #expect(new.json["reused"] == false, "\(new.json)")
        }
        for _ in 4..<BrowserService.pageBudget {
            try await harness.processor.submit(.browser(.pageOpened(.init(id: .make(), threadID: harness.thread, origin: .user, url: "about:blank"))))
        }
        let reused = await harness.call("veil_browser_open")
        #expect(reused.json["page"] == "p1" && reused.json["reused"] == true)
        #expect(reused.json["notices"]?[0]?["code"] == "page_budget_near")
        let temporary = await harness.call("veil_browser_open", ["lifecycle": "ephemeral"])
        #expect(temporary.json["page"] == "p4" && temporary.json["reused"] == true)
        let forced = await harness.call("veil_browser_open", ["newTab": true])
        #expect(forced.json["error"]?["code"] == "page_budget_reached")
        #expect(forced.json["error"]?["pages"]?.array?.count == BrowserService.pageBudget)
    }
}
