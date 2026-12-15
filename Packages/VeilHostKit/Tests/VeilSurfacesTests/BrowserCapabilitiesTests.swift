import Foundation
import Testing
@testable import VeilEngine
@testable import VeilSurfaces
@testable import VeilSystem

@Suite(.serialized) struct BrowserCapabilitiesTests {
    @Test func snapshotDiffCombinedScreenshotAndUnchanged() async throws {
        guard let app = Kernel.appPath else { return }
        let items = (1...14).map { "<li>Static catalog row number \($0) for diff compaction</li>" }.joined()
        let html = """
        <!doctype html><html><head><title>Diff Page</title></head><body>
        <h1>Inventory</h1>
        <ul>\(items)</ul>
        <button id="inc" onclick="document.getElementById('status').textContent='Updated value'">Bump</button>
        <p id="status">Initial value</p>
        </body></html>
        """
        let server = try LoopbackHTTPServer { _ in
            LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8))
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false, "\(opened.json.text)")
        #expect(opened.text?.contains("Initial value") == true, "\(opened.text ?? "")")
        let epoch = opened.json["epoch"]?.int ?? 0

        // Immediate diff snapshot + screenshot detects (unchanged) against open baseline and returns PNG.
        let same = await harness.call("veil_browser_snapshot", ["diff": true, "includeScreenshot": true])
        #expect(same.isError == false, "\(same.json.text)")
        #expect(same.image?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(same.json["diff"]?.bool == true)
        #expect(same.json["unchanged"]?.bool == true)
        #expect(same.text?.contains("(unchanged)") == true)

        // Mutate DOM via act with snapshot="diff" -> compact incremental diff.
        let diffActed = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["click": ["target": "css=#inc"]]],
            "snapshot": "diff",
        ])
        #expect(diffActed.isError == false, "\(diffActed.json.text)")
        #expect(diffActed.json["diff"]?.bool == true, "\(diffActed.json.text)")
        #expect(diffActed.text?.contains("[diff]") == true, "\(diffActed.text ?? "")")
        #expect(diffActed.text?.contains("Updated value") == true, "\(diffActed.text ?? "")")

        // Act with snapshot="both" -> full snapshot + PNG screenshot in one batch.
        let bothActed = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["scroll": ["dx": 0, "dy": 0]]],
            "snapshot": "both",
        ])
        #expect(bothActed.isError == false, "\(bothActed.json.text)")
        #expect(bothActed.image?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(bothActed.text?.contains("Updated value") == true, "\(bothActed.text ?? "")")
        await harness.shutdown()
    }

    @Test func extendedLocatorsActionsAndEvalFreeQuery() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>Locators & Query</title></head>
        <body style="height:2400px">
          <label for="agree">Accept Terms</label>
          <input id="agree" type="checkbox" />
          <input placeholder="Search docs" value="swift-6" />
          <button class="item" style="display:none">Hidden Action</button>
          <button class="item" onclick="document.getElementById('log').textContent='saved'">Save Draft</button>
          <button class="item" onclick="document.getElementById('log').textContent='last'">Finish All</button>
          <input id="sel" value="hello veil browser" />
          <div id="log">idle</div>
        </body></html>
        """
        let server = try LoopbackHTTPServer { _ in
            LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8))
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false, "\(opened.json.text)")
        let epoch = opened.json["epoch"]?.int ?? 0

        // Query label=, placeholder=, >> visible >> hasText=, and >> last without requiring eval.
        let qPlaceholder = await harness.call("veil_browser_query", [
            "target": "placeholder=\"Search docs\"",
            "properties": ["count", "value", "visible", "enabled"],
        ])
        #expect(qPlaceholder.isError == false, "\(qPlaceholder.json.text)")
        #expect(qPlaceholder.json["count"]?.int == 1)
        #expect(qPlaceholder.json["matches"]?[0]?["value"]?.string == "swift-6")

        let qFiltered = await harness.call("veil_browser_query", [
            "target": "css=button.item >> visible >> hasText=Save",
            "properties": ["count", "text"],
        ])
        #expect(qFiltered.isError == false, "\(qFiltered.json.text)")
        #expect(qFiltered.json["count"]?.int == 1)
        #expect(qFiltered.json["matches"]?[0]?["innerText"]?.string == "Save Draft")

        let qLast = await harness.call("veil_browser_query", [
            "target": "css=button.item >> visible >> last",
            "properties": ["count", "text"],
        ])
        #expect(qLast.isError == false, "\(qLast.json.text)")
        #expect(qLast.json["matches"]?[0]?["innerText"]?.string == "Finish All")

        // Check / uncheck / setChecked + selectText + durationMs + directional scroll.
        let acted = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [
                ["check": ["target": "label=\"Accept Terms\""]],
                ["selectText": ["target": "css=#sel", "text": "veil"]],
                ["click": ["target": "css=button.item >> visible >> hasText=Save", "durationMs": 80]],
                ["scroll": ["direction": "down", "pages": 1]],
            ],
            "snapshot": "none",
        ])
        #expect(acted.isError == false, "\(acted.json.text)")
        #expect(acted.json["receipts"]?[0]?["checked"]?.bool == true)
        #expect(acted.json["receipts"]?[1]?["start"]?.int == 6)
        #expect(acted.json["receipts"]?[1]?["end"]?.int == 10)

        let uncheck = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["setChecked": ["target": "label=\"Accept Terms\"", "checked": false]]],
            "snapshot": "none",
        ])
        #expect(uncheck.isError == false, "\(uncheck.json.text)")
        #expect(uncheck.json["receipts"]?[0]?["checked"]?.bool == false)

        let qChecked = await harness.call("veil_browser_query", [
            "target": "label=\"Accept Terms\"",
            "properties": ["checked"],
        ])
        #expect(qChecked.json["matches"]?[0]?["checked"]?.bool == false)
        await harness.shutdown()
    }

    @Test func coordinateInspectorShadowDOMAndPointCrop() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>Inspector</title>
        <style>body{margin:0}#host{position:fixed;left:40px;top:40px;width:160px;height:48px}</style>
        </head><body>
          <div id="host" data-v-inspector="Button.vue:2:5"></div>
          <div style="position:fixed;left:40px;top:120px;width:160px">
            <div style="height:40px" data-astro-source-file="Header.astro" data-astro-source-loc="1:4">Astro</div>
            <div style="height:40px" data-insp-path="Link.tsx:1:8:div">Link</div>
            <div style="height:40px" data-insp-path="../outside.tsx:2:3:div">Outside</div>
            <div style="height:40px">Plain</div>
          </div>
          <script>
            const sr = document.getElementById('host').attachShadow({ mode: 'open' });
            sr.innerHTML = '<button aria-label="Shadow Trigger" style="width:160px;height:48px">Go Shadow</button>';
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

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false, "\(opened.json.text)")

        try "<template>\n<button/>\n</template>".write(toFile: harness.directory + "/project/Button.vue", atomically: true, encoding: .utf8)
        let inspected = await harness.call("veil_browser_inspect", [
            "x": 100,
            "y": 64,
            "annotateScreenshot": true,
        ])
        #expect(inspected.isError == false, "\(inspected.json.text)")
        #expect(inspected.image?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        let first = inspected.json["elements"]?[0]
        #expect(first?["sourceMarker"] == nil)
        #expect(!inspected.json.text.contains("Button.vue"))
        #expect(first?["ariaName"]?.string == "Shadow Trigger", "\(inspected.json.text)")
        #expect((first?["candidates"]?.array?.isEmpty == false), "\(inspected.json.text)")

        // Viewer-side point inspection also returns normalized box + PNG crop.
        let surface = try #require(await harness.processor.read { state in
            state.browserPages.values.first { $0.threadID == harness.thread && $0.status == .open }?.id
        })
        let liveSize = harness.service.live(surface)?.size ?? (width: 1280, height: 800, scale: 1)
        let point = try await harness.service.inspectPointForPerson(
            surface,
            normalizedX: 100.0 / Double(liveSize.width),
            normalizedY: 64.0 / Double(liveSize.height),
            includeCrop: true
        )
        #expect(point.name == "Shadow Trigger")
        #expect(point.sourceLocation == "Button.vue:2:5")
        #expect(point.cropPNG?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        for path in ["project/Header.astro", "project/Link.tsx", "outside.tsx"] {
            try Data().write(to: URL(fileURLWithPath: harness.directory + "/" + path))
        }
        let expected: [String?] = ["Header.astro:1:4", "Link.tsx:1:8", nil, nil]
        for (i, location) in expected.enumerated() {
            let pick = try await harness.service.inspectPointForPerson(
                surface, normalizedX: 100.0 / Double(liveSize.width),
                normalizedY: Double(140 + 40 * i) / Double(liveSize.height), includeCrop: false
            )
            #expect(pick.sourceLocation == location)
            #expect(!pick.selector.isEmpty && pick.cropPNG == nil)
        }
        await harness.shutdown()
    }

    @Test func viewportOverridePresentAndConsoleLevels() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>Console & Viewport</title></head><body>
        <script>
          console.debug('dbg-trace-line');
          console.info('info-note-line');
          console.log('log-line');
          console.warn('warn-line');
          console.error('err-line');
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

        // Open with show:false so presentRequested stays hidden until veil_browser_present shows it.
        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/"), "show": false])
        #expect(opened.isError == false, "\(opened.json.text)")
        #expect(harness.service.presentState(for: harness.thread).visible == false)

        let shown = await harness.call("veil_browser_present", ["visible": true])
        #expect(shown.isError == false, "\(shown.json.text)")
        #expect(shown.json["visible"]?.bool == true)
        #expect(harness.service.presentState(for: harness.thread).visible == true)

        let vp = await harness.call("veil_browser_viewport", ["width": 390, "height": 844, "scale": 2])
        #expect(vp.isError == false, "\(vp.json.text)")
        let surface = try #require(await harness.processor.read { state in
            state.browserPages.values.first { $0.threadID == harness.thread && $0.status == .open }?.id
        })
        #expect(harness.service.viewportOverride(for: surface)?.width == 390)
        #expect(harness.service.viewportOverride(for: surface)?.height == 844)

        let reset = await harness.call("veil_browser_viewport", ["reset": true])
        #expect(reset.isError == false, "\(reset.json.text)")
        #expect(harness.service.viewportOverride(for: surface) == nil)

        // All console levels including debug + filter substring.
        let consoleAll = await harness.call("veil_browser_console", ["levels": ["debug", "info", "warn", "error"], "limit": 20])
        #expect(consoleAll.isError == false, "\(consoleAll.json.text)")
        let joined = (consoleAll.json["entries"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
        #expect(joined.contains("dbg-trace-line"), "got: \(joined)")
        #expect(joined.contains("warn-line"), "got: \(joined)")
        #expect(joined.contains("err-line"), "got: \(joined)")

        let filtered = await harness.call("veil_browser_console", ["filter": "dbg-trace"])
        #expect(filtered.json["entries"]?.array?.count == 1)
        await harness.shutdown()
    }

    @Test func isolatedVirtualClipboardAndTurnCleanup() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>Clipboard</title></head><body>
        <input id="box" placeholder="Paste target" />
        </body></html>
        """
        let server = try LoopbackHTTPServer { _ in
            LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8))
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false, "\(opened.json.text)")
        let epoch = opened.json["epoch"]?.int ?? 0

        let write = await harness.call("veil_browser_clipboard", ["action": "write", "text": "isolated-thread-payload"])
        #expect(write.isError == false, "\(write.json.text)")

        let pasted = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["paste": ["target": "css=#box", "format": "text"]]],
            "snapshot": "none",
        ])
        #expect(pasted.isError == false, "\(pasted.json.text)")

        let qBox = await harness.call("veil_browser_query", ["target": "css=#box", "properties": ["value"]])
        #expect(qBox.json["matches"]?[0]?["value"]?.string == "isolated-thread-payload")

        // Terminal turn clears the thread's isolated clipboard automatically.
        await harness.service.react(.turn(TurnRecord(
            id: TurnID("t-done"),
            threadID: harness.thread,
            ordinal: 1,
            status: .completed,
            driver: "codex",
            selection: ModelSelection(instance: InstanceID("pin_test")),
            isRouted: false,
            inputItemIDs: [],
            queuedAt: Date()
        )))
        let readAfter = await harness.call("veil_browser_clipboard", ["action": "read"])
        #expect(readAfter.json["text"]?.string == "")
        await harness.shutdown()
    }

    @Test func assetsBundleDownloadWaitAndReadTool() async throws {
        guard let app = Kernel.appPath else { return }
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let html = """
        <!doctype html><html><head><title>Article & Assets</title></head><body>
        <main><article><h1>Quarterly Report</h1><p>Revenue rose 24 percent across core workspaces.</p></article></main>
        <img id="logo" src="/logo.png" alt="Logo" />
        <a id="dl" href="/note.txt" download="note.txt">Download Note</a>
        </body></html>
        """
        let server = try LoopbackHTTPServer { req in
            switch req.path {
            case "/logo.png":
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "image/png"], body: pngBytes)
            case "/note.txt":
                return LoopbackHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "text/plain", "Content-Disposition": "attachment; filename=\"note.txt\""],
                    body: Data("downloaded file body".utf8)
                )
            default:
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8))
            }
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false, "\(opened.json.text)")
        let epoch = opened.json["epoch"]?.int ?? 0

        let readable = await harness.call("veil_browser_read", ["format": "markdown"])
        #expect(readable.isError == false, "\(readable.json.text)")
        #expect(readable.text?.contains("Quarterly Report") == true)
        #expect(readable.text?.contains("Revenue rose 24 percent") == true)

        let listed = await harness.call("veil_browser_assets", ["action": "list"])
        #expect(listed.isError == false, "\(listed.json.text)")
        let inventoryID = try #require(listed.json["inventoryId"]?.string)
        #expect((listed.json["assets"]?.array?.contains { ($0["url"]?.string ?? "").contains("/logo.png") }) == true, "\(listed.json.text)")

        let bundled = await harness.call("veil_browser_assets", ["action": "bundle", "inventoryId": JSON(inventoryID)])
        #expect(bundled.isError == false, "\(bundled.json.text)")
        #expect((bundled.json["downloaded"]?.array?.count ?? 0) >= 1, "\(bundled.json.text)")
        let manifestPath = try #require(bundled.json["manifestPath"]?.string)
        #expect(FileManager.default.fileExists(atPath: manifestPath))

        // Wait for download completion and downloadMedia direct save.
        let downloaded = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [
                ["click": ["target": "css=#dl"]],
                ["wait": ["event": "download", "timeoutMs": 10_000]],
                ["downloadMedia": ["target": "css=#logo"]],
            ],
            "snapshot": "none",
        ])
        #expect(downloaded.isError == false, "\(downloaded.json.text)")
        #expect(downloaded.json["receipts"]?[1]?["download"]?["name"]?.string == "note.txt", "\(downloaded.json.text)")
        let mediaPath = try #require(downloaded.json["receipts"]?[2]?["download"]?["path"]?.string)
        #expect(FileManager.default.fileExists(atPath: mediaPath))
        await harness.shutdown()
    }

    @Test func webmcpListCallNoticeAndCursorAckSync() async throws {
        guard let app = Kernel.appPath else { return }
        let html = """
        <!doctype html><html><head><title>WebMCP Page</title></head><body>
        <script>
          window.navigator.modelContext = {
            async getTools() {
              return [
                { name: 'ping', description: 'Read status', annotations: { readOnlyHint: true }, inputSchema: { type: 'object', properties: { q: { type: 'string' } } } },
                { name: 'write_item', description: 'Mutate item', inputSchema: { type: 'object' } }
              ];
            },
            async callTool(name, input) {
              return { tool: name, received: input };
            }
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

        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false, "\(opened.json.text)")

        let listed = await harness.call("veil_browser_webmcp", ["action": "list"])
        #expect(listed.isError == false, "\(listed.json.text)")
        #expect(listed.json["tools"]?.array?.count == 2, "\(listed.json.text)")

        let called = await harness.call("veil_browser_webmcp", [
            "action": "call",
            "name": "ping",
            "input": ["q": "hello"],
        ])
        #expect(called.isError == false, "\(called.json.text)")
        #expect(called.json["result"]?["tool"]?.string == "ping", "\(called.json.text)")
        #expect(called.json["result"]?["received"]?["q"]?.string == "hello")

        // Cursor arrival ack wakes active watcher wait cleanly.
        let surface = try #require(await harness.processor.read { state in
            state.browserPages.values.first { $0.threadID == harness.thread && $0.status == .open }?.id
        })
        let stream = try await harness.service.watch(surface)
        let watcher = Task { for await _ in stream {} }
        defer { watcher.cancel() }

        let seq = harness.service.nextCursorMoveSeq()
        Task {
            try? await Task.sleep(for: .milliseconds(25))
            harness.service.ackCursorArrival(surface, moveSeq: seq)
        }
        await harness.service.waitForCursorArrival(surface: surface, moveSeq: seq)
        await harness.shutdown()
    }

    @Test func openDefaultsToPresentAndRejectsInvalidShowAndHandoffPresents() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try LoopbackHTTPServer { _ in
            .text(200, "<!doctype html><title>Auto Present</title><p>Ready</p>", type: "text/html")
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"

        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        // Omitting `show` defaults to presenting the newly opened page immediately.
        let opened = await harness.call("veil_browser_open", ["url": JSON(base + "/")])
        #expect(opened.isError == false, "\(opened.json.text)")
        let surface = try #require(await harness.processor.read { state in
            state.browserPages.values.first { $0.threadID == harness.thread && $0.status == .open }?.id
        })
        let stateAfterOpen = harness.service.presentState(for: harness.thread)
        #expect(stateAfterOpen.visible == true)
        #expect(stateAfterOpen.seq >= 1)
        #expect(stateAfterOpen.surfaceID == surface)

        // Invalid non-boolean `show` argument is rejected.
        let badShow = await harness.call("veil_browser_open", ["url": JSON(base + "/"), "show": "yes"])
        #expect(badShow.isError == true)
        #expect(badShow.json["error"]?["code"]?.string == "invalid_argument")

        // Hide the panel via veil_browser_present, then verify veil_browser_handoff surfaces it again.
        let hidden = await harness.call("veil_browser_present", ["visible": false])
        #expect(hidden.isError == false)
        #expect(harness.service.presentState(for: harness.thread).visible == false)

        let handoffTask = Task {
            await harness.call("veil_browser_handoff", ["reason": "signin", "note": "Sign in"])
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if harness.service.presentState(for: harness.thread).visible { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(harness.service.presentState(for: harness.thread).visible == true)
        #expect(harness.service.presentState(for: harness.thread).surfaceID == surface)

        _ = try? await harness.service.control(thread: harness.thread, action: "return", activePage: surface)
        _ = await handoffTask.value
        await harness.shutdown()
    }
}
