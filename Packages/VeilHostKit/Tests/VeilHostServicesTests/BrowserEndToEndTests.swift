import CoreMedia
import Foundation
import os
import Testing
import VeilMedia
import VideoToolbox
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

/// The whole path (architecture §8.6, §10.4): a scripted agent calls the
/// browser tools over the host's HTTP MCP endpoint, the host drives the real
/// kernel, and results land on the timeline. Skipped without a built kernel.
@Suite(.serialized) struct BrowserEndToEndTests {
    static var kernel: String? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let path = ProcessInfo.processInfo.environment["VEIL_BROWSER_APP"] ?? root.appendingPathComponent(".build/browser/veil-browser.app").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    @Test func agentUsesTheBrowserThroughMCP() async throws {
        guard let app = Self.kernel else { return }
        let site = try LoopbackHTTPServer { request in
            request.path == "/" ? .text(200, "<!doctype html><title>Shop</title><button onclick=\"document.title='Bought'\">Buy now</button>", type: "text/html")
                : .text(404, "missing")
        }
        defer { site.stop() }
        let base = "http://127.0.0.1:\(site.port)/"
        let script = ReplayScript(turns: [[
            .tool(id: "t1", name: "veil_browser_open", arguments: "{\"url\": \"\(base)\"}"),
            .tool(id: "t2", name: "veil_browser_act", arguments: "{\"epoch\": 1, \"steps\": [{\"click\": {\"target\": \"role=button[name=\\\"Buy now\\\"]\", \"label\": \"Buy it\"}}]}"),
            .tool(id: "t3", name: "veil_browser_finish", arguments: "{\"keep\": [\"p1\"]}"),
            .message(id: "m", text: "Done."),
        ]])
        let env = Fixture()
        var configuration = env.configuration(script: script)
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        try await host.probeProviders()
        let client = try await env.client()
        let settings: VPHostSettings = try await client.call(.settingsGet)
        var allowed = settings
        allowed.browserAccess = .allow
        let _: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with { $0.settings = allowed })
        let instances = await host.context.processor.read { Array($0.instances.values) }
        let project = try await addProjectAt(client, path: try await env.repository())
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instances[0].id.rawValue }
            $0.initialMessage = .with { $0.text = "Buy the thing" }
        })
        let thread = ThreadID(created.threadID)
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            if await host.context.processor.read({ $0.threads[thread]?.activeTurnID == nil && $0.threads[thread]?.queuedTurnIDs.isEmpty == true && $0.threads[thread]?.lastTurnID != nil }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let items = try host.context.store.items(in: thread, before: nil, limit: 50, maxTextBytes: 100_000).items.map(\.item)
        let tools = items.filter { $0.kind == .toolCall }
        #expect(tools.count == 3)
        #expect(tools.allSatisfy { $0.status == .completed }, "\(tools.map { $0.toolCall?.resultSummary ?? "" })")
        #expect(tools.first?.toolCall?.resultSummary?.contains("button \"Buy now\" [@") == true)
        #expect(tools.dropFirst().first?.toolCall?.resultSummary?.contains("\"ok\":true") == true)
        #expect(tools.last?.toolCall?.resultSummary?.contains("\"kept\":[\"p1\"]") == true)
        let page = await host.context.processor.read { state in state.browserPages.values.first { $0.threadID == thread } }
        #expect(page?.title == "Bought")
        let space = await host.context.processor.read { $0.browserSpaces[thread] }
        #expect(space?.lifecycle == .ended)
        #expect(space?.controller == BrowserController.none)
        client.close()
        await host.shutdown()
    }

    /// SRF-08 over the real path: the first MCP browser call waits for a VP
    /// approval, and accepting it lets the same tool call continue.
    @Test func firstBrowserUseIsApprovedOverVP() async throws {
        guard let app = Self.kernel else { return }
        let site = try LoopbackHTTPServer { request in
            request.path == "/" ? .text(200, "<!doctype html><title>First use</title><p>Hello</p>", type: "text/html") : .text(404, "missing")
        }
        defer { site.stop() }
        let base = "http://127.0.0.1:\(site.port)/"
        let script = ReplayScript(turns: [[
            .tool(id: "t1", name: "veil_browser_open", arguments: "{\"url\": \"\(base)\"}"),
            .tool(id: "t2", name: "veil_browser_open", arguments: "{\"url\": \"\(base)#comparison\", \"newTab\": true}"),
            .tool(id: "t3", name: "veil_browser_open", arguments: "{\"url\": \"\(base)\"}"),
            .message(id: "m", text: "Done."),
        ]])
        let env = Fixture()
        var configuration = env.configuration(script: script)
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        try await host.probeProviders()
        let client = try await env.client()
        let instances = await host.context.processor.read { Array($0.instances.values) }
        let project = try await addProjectAt(client, path: try await env.repository())
        _ = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instances[0].id.rawValue }
            $0.initialMessage = .with { $0.text = "Open the page" }
        }) as VPThreadCreateResponse

        var requestID = ""
        let askDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < askDeadline, requestID.isEmpty {
            requestID = await host.context.processor.read { state in
                state.requests.values.first { $0.kind == .surfaceAccess && $0.status == .open }?.id.rawValue ?? ""
            }
            if requestID.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(!requestID.isEmpty)
        let approvedID = RequestID(validating: requestID)
        #expect(approvedID != nil)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = requestID
            $0.decision = .with { $0.kind = .accept; $0.optionID = "allow" }
        })

        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if await host.context.processor.read({ state in
                state.threads.values.first { $0.projectID?.rawValue == project }?.activeTurnID == nil
            }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let thread = await host.context.processor.read { state in state.threads.values.first { $0.projectID?.rawValue == project }?.id }
        let items = try host.context.store.items(in: try #require(thread), before: nil, limit: 20, maxTextBytes: 100_000).items.map(\.item)
        let tool = items.first { $0.kind == .toolCall }
        #expect(tool?.status == .completed, "\(tool?.toolCall?.resultSummary ?? "")")
        #expect(tool?.toolCall?.resultSummary?.contains("First use") == true)
        // No finish call. MCP selected the original page and VP should expose
        // only that tab after the turn, even though both tabs had the same title.
        let calls = items.filter { $0.kind == .toolCall }
        #expect(calls.count == 3 && calls.allSatisfy { $0.status == .completed })
        #expect(calls.last?.toolCall?.resultSummary?.contains("\"reused\":true") == true)
        let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest.with { $0.threadID = thread?.rawValue ?? "" })
        #expect(list.spaces.first?.pages.map(\.label) == ["p1"])
        #expect(list.spaces.first?.presentSurfaceID == list.spaces.first?.pages.first?.surfaceID)
        let requestStatus = await host.context.processor.read { state in approvedID.flatMap { state.requests[$0]?.status } }
        #expect(requestStatus == .resolved)
        client.close()
        await host.shutdown()
    }

    @Test func personWatchesAPageOverVP() async throws {
        guard let app = Self.kernel else { return }
        let env = Fixture()
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()
        let html = """
        <!doctype html><style>h1{font-size:80px}@media(max-width:640px){h1{font-size:40px}}</style>
        <h1>Hello</h1><script>
        const id = Math.random()
        function report() {
          document.title = 'Watch ' + id + ' ' + innerWidth + 'x' + innerHeight + ' ' + getComputedStyle(document.querySelector('h1')).fontSize
        }
        addEventListener('resize', report)
        report()
        </script>
        """
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
        })
        let (_, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = opened.surfaceID })
        var config = false, keyframe = false, update = false
        var decoded: (Int, Int)?
        let assembler = H264SampleAssembler()
        let deadline = ContinuousClock.now + .seconds(15)
        for try await event in events {
            switch event {
            case let .frame(frame):
                if frame.flags & 2 != 0 {
                    config = assembler.configure(frame.payload)
                } else if frame.flags & 1 != 0, config, let sample = assembler.sample(frame.payload, ptsMicros: frame.ptsUs) {
                    keyframe = true
                    decoded = Self.decode(sample)
                }
            case .item: update = true
            case .meta: break
            }
            if (config && keyframe && update) || ContinuousClock.now > deadline { break }
        }
        #expect(config && keyframe && update)
        // What the viewer's display layer gets must decode: the client assembles samples correctly.
        let size = assembler.dimensions
        #expect(decoded.map { $0.0 == Int(size.width) && $0.1 == Int(size.height) } == true, "decoded \(String(describing: decoded)) vs \(size)")
        // BRW-03: observe the page's CSS layout, including on a Retina display.
        func title(matching suffix: String) async throws -> String {
            let deadline = ContinuousClock.now + .seconds(5)
            while true {
                let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
                let value = list.userPages.first?.title ?? ""
                if value.hasSuffix(suffix) || ContinuousClock.now >= deadline { return value }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        let before = try await title(matching: " 1280x800 80px")
        #expect(before.hasPrefix("Watch ") && before.hasSuffix(" 1280x800 80px"))
        let (sid, again) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = opened.surfaceID })
        _ = sid
        let _: VPEmpty = try await client.call(.surfaceConfigure, VPSurfaceConfigureRequest.with { $0.surfaceID = opened.surfaceID; $0.width = 600; $0.height = 700; $0.scale = 2 })
        var frames = 0
        for try await event in again { if case .frame = event { frames += 1 }; if frames >= 2 { break } }
        // The media query changed the layout without reloading the document.
        let after = try await title(matching: " 600x700 40px")
        #expect(after == before.replacingOccurrences(of: " 1280x800 80px", with: " 600x700 40px"))
        client.close()
        await host.shutdown()
    }

    @Test func surfaceOpenWithInitialViewportProducesMatchingFirstFrame() async throws {
        guard let app = Self.kernel else { return }
        let env = Fixture()
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()
        let html = "<!doctype html><body style='margin:0;background:rgb(255,0,0)'></body>"
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
            $0.width = 560
            $0.height = 753
            $0.scale = 2
        })
        let (_, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = opened.surfaceID })
        let assembler = H264SampleAssembler()
        var decoded: (Int, Int)?
        let deadline = ContinuousClock.now + .seconds(15)
        for try await event in events {
            if case let .frame(frame) = event {
                if frame.flags & 2 != 0 {
                    assembler.configure(frame.payload)
                } else if frame.flags & 1 != 0, assembler.isConfigured,
                          let sample = assembler.sample(frame.payload, ptsMicros: frame.ptsUs) {
                    decoded = Self.decode(sample)
                    break
                }
            }
            if ContinuousClock.now > deadline { break }
        }
        #expect(decoded?.0 == 1120 && decoded?.1 == 1506, "expected 1120x1506 first frame, got \(String(describing: decoded))")

        // A redundant configure with the same size must not shrink or stall the stream.
        let _: VPEmpty = try await client.call(.surfaceConfigure, VPSurfaceConfigureRequest.with {
            $0.surfaceID = opened.surfaceID
            $0.width = 560
            $0.height = 753
            $0.scale = 2
        })
        let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
        #expect(list.userPages.contains { $0.surfaceID == opened.surfaceID })
        client.close()
        await host.shutdown()
    }

    /// Live resize (dragging the panel): every new size reaches the viewer as a frame of that size, fast.
    @Test func resizingFollowsTheDrag() async throws {
        guard let app = Self.kernel else { return }
        let env = Fixture()
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "data:text/html,<body style='margin:0;background:linear-gradient(90deg,red,blue)'><h1>Resize</h1>"
        })
        let (_, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = opened.surfaceID })
        let widths = Array(stride(from: 600, through: 900, by: 30))
        let sent = OSAllocatedUnfairLock(initialState: [Int: ContinuousClock.Instant]())
        let (started, start) = AsyncStream<Void>.makeStream()
        let driver = Task {
            var signal = started.makeAsyncIterator()
            guard await signal.next() != nil else { return }
            for width in widths {
                sent.withLock { $0[width * 2] = .now }
                let _: VPEmpty = try await client.call(.surfaceConfigure, VPSurfaceConfigureRequest.with {
                    $0.surfaceID = opened.surfaceID; $0.width = UInt32(width); $0.height = 700; $0.scale = 2
                })
                try await Task.sleep(for: .milliseconds(33))
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            client.close()
        }
        var lags: [Duration] = []
        let assembler = H264SampleAssembler()
        var playing = false
        do {
            for try await event in events {
                guard case let .frame(frame) = event else { continue }
                if frame.flags & 2 != 0 {
                    guard assembler.configure(frame.payload), playing else { continue }
                    let width = Int(assembler.dimensions.width)
                    if let asked = sent.withLock({ $0.removeValue(forKey: width) }) { lags.append(.now - asked) }
                    if width == widths.last! * 2 { break }
                } else if !playing, frame.flags & 1 != 0, assembler.sample(frame.payload, ptsMicros: frame.ptsUs) != nil {
                    // Measure a drag on a live stream, independently of CEF and encoder startup.
                    playing = true
                    start.yield()
                }
            }
            start.finish()
            try await driver.value
        } catch {
            start.finish()
            driver.cancel()
            Issue.record(error)
        }
        timeout.cancel()
        #expect(playing, "no initial video keyframe before the drag")
        #expect(Int(assembler.dimensions.width) == widths.last! * 2)
        let worst = lags.max() ?? .seconds(99)
        let average = lags.isEmpty ? .seconds(99) : lags.reduce(.zero, +) / lags.count
        print("resize: \(lags.count)/\(widths.count) sizes seen, average \(average), worst \(worst)")
        // Paced to the renderer, latest size wins: several sizes show during the drag, each soon after it was asked for.
        #expect(lags.count >= 4, "only \(lags.count) sizes painted during the drag")
        #expect(average < .milliseconds(150), "average lag \(average)")
        client.close()
        await host.shutdown()
    }

    /// A viewer on this Mac hosts the kernel's layer (architecture §10.4.1):
    /// it gets a context id instead of video, nothing is encoded, and every new
    /// size of a drag is on screen soon after it was asked for.
    @Test func resizingFollowsTheDragOnTheLayer() async throws {
        guard let app = Self.kernel else { return }
        let env = Fixture()
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "data:text/html,<body style='margin:0;background:linear-gradient(90deg,red,blue)'><h1>Resize</h1>"
        })
        let (_, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = opened.surfaceID; $0.layer = true })
        let widths = Array(stride(from: 600, through: 900, by: 30))
        let sent = OSAllocatedUnfairLock(initialState: [Int: ContinuousClock.Instant]())
        let (started, start) = AsyncStream<Void>.makeStream()
        let driver = Task {
            for await _ in started { break }
            for width in widths {
                sent.withLock { $0[width * 2] = .now }
                let _: VPEmpty = try await client.call(.surfaceConfigure, VPSurfaceConfigureRequest.with {
                    $0.surfaceID = opened.surfaceID; $0.width = UInt32(width); $0.height = 700; $0.scale = 2
                })
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            client.close()
        }
        var lags: [Duration] = []
        var context: UInt32 = 0
        var videoFrames = 0
        var last = VPSurfaceLayer()
        var finalReports = 0
        do {
            for try await event in events {
                switch event {
                case .frame:
                    videoFrames += 1
                    continue
                case let .meta(meta) where meta.kind == "layer":
                    let layer = try VPSurfaceLayer(serializedBytes: meta.payload)
                    if context == 0, layer.contextID != 0, layer.width > 0 { start.yield() }
                    context = layer.contextID
                    last = layer
                    if let asked = sent.withLock({ $0.removeValue(forKey: Int(layer.width)) }) { lags.append(.now - asked) }
                default:
                    continue
                }
                if last.width == UInt32(widths.last! * 2), last.height == 1400 {
                    finalReports += 1
                    if finalReports == 2 { break }
                    // Resync a static page after a missed final layer report.
                    let _: VPEmpty = try await client.call(.surfaceConfigure, VPSurfaceConfigureRequest.with {
                        $0.surfaceID = opened.surfaceID; $0.width = UInt32(widths.last!); $0.height = 700; $0.scale = 2
                    })
                }
            }
        } catch {}
        timeout.cancel()
        try? await driver.value
        let worst = lags.max() ?? .seconds(99)
        let average = lags.isEmpty ? .seconds(99) : lags.reduce(.zero, +) / lags.count
        print("layer resize: context \(context), \(lags.count)/\(widths.count) sizes shown, average \(average), worst \(worst), \(videoFrames) video frames")
        #expect(context != 0)
        #expect(finalReports == 2)
        #expect(last.width == UInt32(widths.last! * 2) && last.height == 1400, "last shown \(last.width)x\(last.height)")
        #expect(videoFrames == 0, "a layer viewer should not get video")
        #expect(lags.count >= 6, "only \(lags.count) sizes shown during the drag")
        #expect(average < .milliseconds(50), "average lag \(average)")
        client.close()
        await host.shutdown()
    }

    /// During a resize, Chromium's native windowed screencast must never emit
    /// letterboxed frames with black bars on any edge.
    @Test func resizingNeverSendsLetterboxedFrames() async throws {
        guard let app = Self.kernel else { return }
        let env = Fixture()
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "data:text/html,<body style='margin:0;background:linear-gradient(90deg,red,blue)'>"
        })
        let (_, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = opened.surfaceID })
        let steps = (0..<30).map { (600 + $0 * 10, 700 - $0 * 5) }
        let final = "\(steps.last!.0 * 2)x\(steps.last!.1 * 2)"
        let (started, start) = AsyncStream<Void>.makeStream()
        let driver = Task {
            for await _ in started { break }
            try await Task.sleep(for: .milliseconds(300))
            for (width, height) in steps {
                let _: VPEmpty = try await client.call(.surfaceConfigure, VPSurfaceConfigureRequest.with {
                    $0.surfaceID = opened.surfaceID; $0.width = UInt32(width); $0.height = UInt32(height); $0.scale = 2
                })
                try await Task.sleep(for: .milliseconds(33))
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            client.close()
        }
        let inspector = FrameEdges()
        var frames = 0
        var letterboxed: [String] = []
        var sawFinal = false
        do {
            for try await event in events {
                guard case let .frame(frame) = event, let (size, edges) = inspector.decode(frame) else { continue }
                if frames == 0 { start.yield() }
                frames += 1
                if edges.contains(true) { letterboxed.append("\(size) black edges \(edges)") }
                if size == final { sawFinal = true; break }
            }
        } catch {}
        timeout.cancel()
        try? await driver.value
        print("letterbox: \(frames) frames, \(letterboxed.count) letterboxed")
        #expect(sawFinal, "never saw the final size \(final)")
        #expect(letterboxed.isEmpty, "\(letterboxed)")
        client.close()
        await host.shutdown()
    }

    /// Decodes a watch stream in order and reports, per frame, whether each edge (top, bottom, left, right) is black.
    final class FrameEdges {
        private let assembler = H264SampleAssembler()
        private var session: VTDecompressionSession?
        private var format: CMFormatDescription?

        func decode(_ frame: VPMediaFrame) -> (String, [Bool])? {
            if frame.flags & 2 != 0 {
                assembler.configure(frame.payload)
                return nil
            }
            guard let sample = assembler.sample(frame.payload, ptsMicros: frame.ptsUs, isKeyframe: frame.flags & 1 != 0),
                  let current = CMSampleBufferGetFormatDescription(sample) else { return nil }
            if session == nil || format.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: current) }) == true {
                if let session { VTDecompressionSessionInvalidate(session) }
                session = nil
                let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
                VTDecompressionSessionCreate(allocator: nil, formatDescription: current, decoderSpecification: nil,
                                             imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
                format = current
            }
            guard let session else { return nil }
            nonisolated(unsafe) var result: (String, [Bool])?
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                if status == noErr, let image { result = Self.edges(image) }
            }
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            return result
        }

        static func edges(_ buffer: CVPixelBuffer) -> (String, [Bool]) {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
            let size = "\(width)x\(height)"
            guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self), width > 4, height > 4 else { return (size, []) }
            func black(_ points: [(Int, Int)]) -> Bool {
                points.allSatisfy { x, y in
                    let pixel = base + y * row + x * 4
                    return pixel[0] < 24 && pixel[1] < 24 && pixel[2] < 24
                }
            }
            let across = (0..<16).map { ($0 * (width - 1) / 15) }
            let down = (0..<16).map { ($0 * (height - 1) / 15) }
            return (size, [black(across.map { ($0, 1) }), black(across.map { ($0, height - 2) }),
                           black(down.map { (1, $0) }), black(down.map { (width - 2, $0) })])
        }

        deinit { if let session { VTDecompressionSessionInvalidate(session) } }
    }

    /// Decodes one sample with VideoToolbox and returns the image size.
    static func decode(_ sample: CMSampleBuffer) -> (Int, Int)? {
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: nil,
                                           outputCallback: nil, decompressionSessionOut: &session) == noErr, let session else { return nil }
        defer { VTDecompressionSessionInvalidate(session) }
        nonisolated(unsafe) var size: (Int, Int)?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image { size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)) }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return status == noErr ? size : nil
    }

    @Test func personTypesAndClicksWindowedPageOverVP() async throws {
        guard let app = Self.kernel else { return }
        let env = Fixture()
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()
        let html = """
        <!doctype html><html><head><title>Ready</title></head><body style="margin:0">
        <input id="q" style="position:fixed;left:20px;top:20px;width:200px;height:40px" onfocus="document.title='focused'" oninput="document.title='typed:'+this.value">
        <button id="go" style="position:fixed;left:20px;top:80px;width:120px;height:40px" onclick="document.title='clicked:'+document.getElementById('q').value">Go</button>
        </body></html>
        """
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
            $0.width = 640
            $0.height = 480
            $0.scale = 2
        })
        let (_, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = opened.surfaceID; $0.layer = true })
        let waitWatch = ContinuousClock.now + .seconds(10)
        for try await event in events {
            if case let .meta(meta) = event, meta.kind == "layer",
               let layer = try? VPSurfaceLayer(serializedBytes: meta.payload), layer.contextID != 0 {
                break
            }
            if ContinuousClock.now > waitWatch { break }
        }

        func waitTitle(_ expected: String, limit: Duration = .seconds(5)) async throws -> String {
            var current = ""
            let deadline = ContinuousClock.now + limit
            while ContinuousClock.now < deadline {
                let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
                current = list.userPages.first(where: { $0.surfaceID == opened.surfaceID })?.title ?? ""
                if current == expected { return current }
                try await Task.sleep(for: .milliseconds(30))
            }
            return current
        }

        #expect(try await waitTitle("Ready") == "Ready")

        let inputSID = client.openInput(.surfaceInput, VPSurfaceInputOpen.with { $0.surfaceID = opened.surfaceID })
        func click(x: Float, y: Float) {
            client.send(input: inputSID, VPSurfaceInputBatch.with {
                $0.events = [
                    .with { $0.pointer = .with { $0.phase = .move; $0.x = x; $0.y = y; $0.clicks = 1 } },
                    .with { $0.pointer = .with { $0.phase = .down; $0.x = x; $0.y = y; $0.button = 0; $0.clicks = 1 } },
                    .with { $0.pointer = .with { $0.phase = .up; $0.x = x; $0.y = y; $0.button = 0; $0.clicks = 1 } },
                ]
            })
        }

        // Click input at (120, 40) in 640x480, confirm focus, insert UTF-8 text, then click Go at (80, 100).
        click(x: 120.0 / 640.0, y: 40.0 / 480.0)
        #expect(try await waitTitle("focused") == "focused")
        client.send(input: inputSID, VPSurfaceInputBatch.with {
            $0.events = [.with { $0.text = .with { $0.text = "你好world" } }]
        })
        #expect(try await waitTitle("typed:你好world") == "typed:你好world")
        click(x: 80.0 / 640.0, y: 100.0 / 480.0)

        let title = try await waitTitle("clicked:你好world", limit: .seconds(10))
        #expect(title == "clicked:你好world", "unexpected title: \(title)")
        client.closeInput(inputSID)
        client.close()
        await host.shutdown()
    }

    @Test func kernelSupportsProprietaryMP4Codecs() async throws {
        guard let app = Self.kernel else { return }
        let html = """
        <!doctype html><html><head><title>pending</title></head><body><script>
        const codec = 'video/mp4; codecs="avc1.42E01E, mp4a.40.2"';
        const video = document.createElement('video');
        const canPlay = video.canPlayType(codec);
        const mse = typeof MediaSource !== 'undefined' && MediaSource.isTypeSupported(codec);
        document.title = `canPlay=${canPlay};mse=${mse}`;
        </script></body></html>
        """
        let site = try LoopbackHTTPServer { request in
            request.path == "/" ? .text(200, html, type: "text/html") : .text(404, "missing")
        }
        defer { site.stop() }
        let env = Fixture()
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "http://127.0.0.1:\(site.port)/"
            $0.width = 640
            $0.height = 480
            $0.scale = 2
        })
        var title = ""
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
            title = list.userPages.first(where: { $0.surfaceID == opened.surfaceID })?.title ?? ""
            if title.hasPrefix("canPlay=") { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(title == "canPlay=probably;mse=true", "unexpected codec support title: \(title)")
        client.close()
        await host.shutdown()
    }

    @Test func threadSubscriptionReceivesLiveBrowserPresentWithoutSurfaceWatch() async throws {
        guard let app = Self.kernel else { return }
        let site = try LoopbackHTTPServer { _ in
            .text(200, "<!doctype html><title>Live Present</title><p>Hello</p>", type: "text/html")
        }
        defer { site.stop() }
        let base = "http://127.0.0.1:\(site.port)/"
        let script = ReplayScript(turns: [[
            .tool(id: "t1", name: "veil_browser_open", arguments: "{\"url\": \"\(base)\"}"),
            .tool(id: "t2", name: "veil_browser_present", arguments: "{\"visible\": false}"),
            .message(id: "m", text: "Done."),
        ]])
        let env = Fixture()
        var configuration = env.configuration(script: script)
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        try await host.probeProviders()
        let client = try await env.client()
        let settings: VPHostSettings = try await client.call(.settingsGet)
        var allowed = settings
        allowed.browserAccess = .allow
        let _: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with { $0.settings = allowed })
        let instances = await host.context.processor.read { Array($0.instances.values) }
        let project = try await addProjectAt(client, path: try await env.repository())
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instances[0].id.rawValue }
        })
        let subscription = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 50
        })

        let observed = OSAllocatedUnfairLock(initialState: (sawShow: false, showSeq: UInt64(0), sawHide: false, model: ThreadModel()))
        let reader = Task {
            for try await item in subscription.items {
                let update = try VPThreadUpdate(serializedBytes: item.payload)
                observed.withLock { state in
                    state.model.apply(update, seq: item.seq)
                    if let space = state.model.browserSpace, space.presentSeq > 0 {
                        if space.presentRequested && !space.pages.isEmpty && space.pages.contains(where: { $0.surfaceID == space.presentSurfaceID }) {
                            state.sawShow = true
                            state.showSeq = max(state.showSeq, space.presentSeq)
                        } else if !space.presentRequested && state.sawShow && space.presentSeq > state.showSeq {
                            state.sawHide = true
                        }
                    }
                }
                if observed.withLock({ $0.sawShow && $0.sawHide }) { break }
            }
        }

        // Wait for initial snapshot before starting the turn so live deltas are exercised end-to-end.
        let snapDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < snapDeadline {
            if observed.withLock({ $0.model.hasSnapshot }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(observed.withLock { $0.model.hasSnapshot })

        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Open and hide" }
        })

        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if observed.withLock({ $0.sawShow && $0.sawHide }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let result = observed.withLock { ($0.sawShow, $0.sawHide) }
        #expect(result.0 == true, "expected live presentRequested=true via thread.subscribe")
        #expect(result.1 == true, "expected live presentRequested=false via thread.subscribe")

        reader.cancel()
        client.cancel(stream: subscription.sid)
        client.close()
        await host.shutdown()
    }

    func addProjectAt(_ client: VPClient, path: String) async throws -> String {
        let response: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        return response.projectID
    }
}
