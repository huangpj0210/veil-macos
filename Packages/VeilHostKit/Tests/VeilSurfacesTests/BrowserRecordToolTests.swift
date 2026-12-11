@preconcurrency import AVFoundation
import Foundation
import os
import Testing
import VeilEngine
@testable import VeilSurfaces
import VeilSystem

@Suite(.serialized) struct BrowserRecordToolTests {
    private static let animatedHTML = """
    <!doctype html>
    <html><head><title>Animated Fixture</title></head>
    <body style="margin:0;background:#111;color:#fff;font-family:sans-serif">
      <button id="toggle" data-testid="toggle" onclick="window.state='clicked'; this.textContent='Clicked'; document.body.style.background='#1a3a6a'">Click me</button>
      <canvas id="c" width="640" height="360"></canvas>
      <script>
        const ctx = document.getElementById('c').getContext('2d');
        let x = 0;
        function draw() {
          ctx.fillStyle = '#18181b';
          ctx.fillRect(0, 0, 640, 360);
          ctx.fillStyle = window.state === 'clicked' ? '#22c55e' : '#38bdf8';
          ctx.fillRect(x, 120, 90, 90);
          x = (x + 12) % 550;
          requestAnimationFrame(draw);
        }
        requestAnimationFrame(draw);
      </script>
    </body></html>
    """

    private func makeAnimatedServer() throws -> LoopbackHTTPServer {
        try LoopbackHTTPServer { request in
            switch request.path {
            case "/", "/index.html": .text(200, Self.animatedHTML, type: "text/html")
            default: .text(404, "missing")
            }
        }
    }

    @Test func captureRecordsAnimatedPageAndStopsKernelStream() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try makeAnimatedServer()
        defer { server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/index.html")])
        #expect(opened.isError == false, "\(opened.json)")

        let captured = await harness.call("veil_browser_record", [
            "action": "capture",
            "durationMs": 700,
            "fps": 15,
            "maxWidth": 800,
        ])
        #expect(captured.isError == false, "\(captured.json)")
        let path = try #require(captured.json["path"]?.string)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect((captured.json["frames"]?.int ?? 0) >= 1)
        #expect((captured.json["width"]?.int ?? 0) <= 800)
        #expect((captured.json["durationMs"]?.int ?? 0) >= 400)
        #expect(captured.json["delivered"]?.string == "file")
        #expect(captured.resource == nil)

        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        #expect(try await asset.load(.isPlayable))

        let pages = await harness.service.pages(in: harness.thread)
        let live = try #require(pages.first)
        let streamingAfter = live.state.withLock { $0.streaming || !$0.videoSinks.isEmpty }
        #expect(streamingAfter == false)
    }

    @Test func startActStopRecordsWithStepTimelineAndResources() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try makeAnimatedServer()
        defer { server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/index.html")])
        #expect(opened.isError == false, "\(opened.json)")
        let epoch = opened.json["epoch"]?.int ?? 1

        let started = await harness.call("veil_browser_record", ["action": "start", "fps": 15])
        #expect(started.isError == false, "\(started.json)")
        #expect(started.json["status"]?.string == "recording")

        let status = await harness.call("veil_browser_record", ["action": "status"])
        #expect(status.isError == false, "\(status.json)")
        #expect(status.json["active"]?["recordingId"]?.string == started.json["recordingId"]?.string)

        let acted = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["click": ["target": "testid=toggle", "label": "Click toggle"]]],
        ])
        #expect(acted.isError == false, "\(acted.json)")

        let stopped = await harness.service.callTool(
            "veil_browser_record",
            arguments: ["action": "stop"],
            thread: harness.thread,
            inlineVideoResource: true
        )
        #expect(stopped.isError == false, "\(stopped.json)")
        let path = try #require(stopped.json["path"]?.string)
        let uri = try #require(stopped.json["uri"]?.string)
        #expect(FileManager.default.fileExists(atPath: path))
        let timeline = stopped.json["timeline"]?.array ?? []
        #expect(timeline.contains { $0["kind"]?.string == "step" && $0["detail"]?["action"]?.string == "click" })
        #expect(stopped.json["delivered"]?.string == "inline_and_file")
        #expect(stopped.resource?.mimeType == "video/mp4")

        let listed = try await harness.service.listRecordings(for: harness.thread)
        #expect(listed.contains { $0.uri == uri })
        let read = try await harness.service.readRecording(uri: uri, for: harness.thread)
        #expect(!read.data.isEmpty)
    }

    @Test func actWithRecordOptionProducesVideoAndReceipts() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try makeAnimatedServer()
        defer { server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/index.html")])
        #expect(opened.isError == false, "\(opened.json)")
        let epoch = opened.json["epoch"]?.int ?? 1

        let acted = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["click": ["target": "testid=toggle", "label": "Toggle box"]]],
            "record": ["fps": 15, "maxDurationMs": 45_000, "preRollMs": 150, "postRollMs": 300],
        ])
        #expect(acted.isError == false, "\(acted.json)")
        #expect(acted.json["receipts"]?.array?.count == 1)
        #expect(acted.json["video"]?["truncated"] == nil)

        let actTool = try #require(BrowserCatalog.tools.first { $0.name == "veil_browser_act" })
        let recordProps = actTool.schema["properties"]?["record"]?["anyOf"]?[1]?["properties"]
        #expect(recordProps?["maxDurationMs"]?["type"]?.string == "integer")

        let pages = await harness.service.pages(in: harness.thread)
        let live = try #require(pages.first)
        let recordRecord = try #require(await harness.processor.read { $0.browserPages.values.first { $0.threadID == harness.thread } })
        let defaultScoped = try await harness.service.beginActRecording(
            thread: harness.thread,
            record: recordRecord,
            live: live,
            epoch: UInt64(epoch),
            rawRecord: ["fps": 15],
            batchTimeoutSeconds: 60
        )
        if case let .scoped(rec, _, _, _) = defaultScoped {
            #expect(rec.options.maxDurationMs == 60_000)
        } else {
            Issue.record("expected scoped recording handle")
        }
        harness.service.abortActRecording(defaultScoped, reason: "test")
        let path = try #require(acted.json["video"]?["path"]?.string)
        #expect(FileManager.default.fileExists(atPath: path))
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        #expect(try await asset.load(.isPlayable))

        #expect(live.state.withLock { !$0.streaming && $0.videoSinks.isEmpty })
    }

    @Test func takeoverDuringRecordingAbortsAndDeletesFile() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try makeAnimatedServer()
        defer { server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/index.html")])
        #expect(opened.isError == false, "\(opened.json)")

        let started = await harness.call("veil_browser_record", ["action": "start"])
        #expect(started.isError == false, "\(started.json)")
        try await Task.sleep(for: .milliseconds(200))

        try await harness.service.control(thread: harness.thread, action: "takeover", activePage: nil, device: nil)
        try await Task.sleep(for: .milliseconds(100))

        let stopped = await harness.call("veil_browser_record", ["action": "stop"])
        #expect(stopped.isError == true)
        #expect(stopped.json["error"]?["code"]?.string == "control_taken")
        #expect(stopped.json["path"] == nil)
        #expect(stopped.resource == nil)

        let recordingsDir = (harness.service.threadDownloadsDirectory(harness.thread) as NSString).appendingPathComponent("recordings")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: recordingsDir)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func recordingBroadcastsLivePageAndOverlayIndicatorState() async throws {
        guard let app = Kernel.appPath else { return }
        let server = try makeAnimatedServer()
        defer { server.stop() }
        let harness = try await Harness(app: app)
        defer { Task { await harness.shutdown() } }

        let opened = await harness.call("veil_browser_open", ["url": JSON("http://127.0.0.1:\(server.port)/index.html")])
        #expect(opened.isError == false, "\(opened.json)")

        let pages = await harness.service.pages(in: harness.thread)
        let live = try #require(pages.first)
        #expect(live.liveState().recording == false)
        #expect(live.liveState().recordingStartedAtMs == 0)

        let events = try await harness.service.watch(live.surface)
        let stateBox = OSAllocatedUnfairLock(initialState: (pageRecording: false, overlayRecording: false, startedMs: Int64(0)))
        let reader = Task {
            for await event in events {
                switch event {
                case let .page(pageState):
                    stateBox.withLock {
                        $0.pageRecording = pageState.recording
                        if pageState.recording { $0.startedMs = pageState.recordingStartedAtMs }
                    }
                case let .overlay(overlayState):
                    stateBox.withLock {
                        $0.overlayRecording = overlayState.recording
                        if overlayState.recording { $0.startedMs = overlayState.recordingStartedAtMs }
                    }
                default:
                    break
                }
            }
        }
        defer { reader.cancel() }

        let started = await harness.call("veil_browser_record", ["action": "start", "fps": 15])
        #expect(started.isError == false, "\(started.json)")
        #expect(live.liveState().recording == true)
        #expect(live.liveState().recordingStartedAtMs > 0)

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let snap = stateBox.withLock { $0 }
            if snap.pageRecording && snap.overlayRecording && snap.startedMs > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let activeSnap = stateBox.withLock { $0 }
        #expect(activeSnap.pageRecording == true)
        #expect(activeSnap.overlayRecording == true)
        #expect(activeSnap.startedMs > 0)

        let stopped = await harness.call("veil_browser_record", ["action": "stop"])
        #expect(stopped.isError == false, "\(stopped.json)")
        #expect(live.liveState().recording == false)
        #expect(live.liveState().recordingStartedAtMs == 0)

        let stopDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < stopDeadline {
            let snap = stateBox.withLock { $0 }
            if !snap.pageRecording && !snap.overlayRecording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let finalSnap = stateBox.withLock { $0 }
        #expect(finalSnap.pageRecording == false)
        #expect(finalSnap.overlayRecording == false)
    }
}
