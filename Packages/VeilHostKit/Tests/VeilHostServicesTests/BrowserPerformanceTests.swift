import CoreMedia
import Darwin
import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilMedia
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
import VideoToolbox
@testable import VeilHostServices

/// Opt-in performance baseline suite (`VEIL_BROWSER_PERF=1`).
/// Measures cold start, warm open, page switching, input latency, and resource usage.
@Suite(.serialized) struct BrowserPerformanceTests {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VEIL_BROWSER_PERF"] == "1"
    }

    // MARK: - 1. Cold Start

    @Test func coldStart() async throws {
        guard Self.enabled, let app = BrowserEndToEndTests.kernel else { return }

        var hostStartMs: [Double] = []
        var firstOpenMs: [Double] = []
        var firstLayerMs: [Double] = []

        for run in 0..<3 {
            let env = Fixture()
            defer { PerfKit.cleanup(env) }
            var configuration = env.configuration()
            configuration.browserApp = app

            let t0 = ContinuousClock.now
            let host = try await VeilHost.start(configuration)
            hostStartMs.append(PerfKit.ms(since: t0))

            let client = try await env.client()
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = PerfKit.dataURL("<!doctype html><title>Cold \(run)</title><body style='margin:0;background:#123456'></body>")
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            firstOpenMs.append(PerfKit.ms(since: t0))

            let (sid, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
                $0.surfaceID = opened.surfaceID
                $0.layer = true
            })
            let layer = try await PerfKit.waitFirstLayer(events, timeout: .seconds(20))
            #expect(layer.contextID != 0, "cold start run \(run) failed to get layer context")
            firstLayerMs.append(PerfKit.ms(since: t0))

            client.cancel(stream: sid)
            client.close()
            await host.shutdown()
        }

        PerfKit.recordLatency(name: "cold_host_start", samples: hostStartMs)
        PerfKit.recordLatency(name: "cold_first_open", samples: firstOpenMs)
        PerfKit.recordLatency(name: "cold_first_layer", samples: firstLayerMs)

        // Single cold-start run with video watch (first keyframe).
        var videoColdMs: [Double] = []
        do {
            let env = Fixture()
            defer { PerfKit.cleanup(env) }
            var configuration = env.configuration()
            configuration.browserApp = app

            let t0 = ContinuousClock.now
            let host = try await VeilHost.start(configuration)
            let client = try await env.client()
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = PerfKit.dataURL("<!doctype html><title>Cold Video</title><body style='margin:0;background:#224466'></body>")
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            let (sid, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
                $0.surfaceID = opened.surfaceID
                $0.layer = false
            })
            let gotKeyframe = try await PerfKit.waitFirstKeyframe(events, timeout: .seconds(20))
            #expect(gotKeyframe, "cold start video failed to get keyframe")
            videoColdMs.append(PerfKit.ms(since: t0))

            client.cancel(stream: sid)
            client.close()
            await host.shutdown()
        }
        PerfKit.recordLatency(name: "cold_first_video_keyframe", samples: videoColdMs)
    }

    // MARK: - 1b. Prewarmed First Open

    @Test func prewarmedFirstOpen() async throws {
        guard Self.enabled, let app = BrowserEndToEndTests.kernel else { return }

        var prewarmFirstOpenMs: [Double] = []
        var prewarmFirstLayerMs: [Double] = []
        let myPid = ProcessInfo.processInfo.processIdentifier

        for run in 0..<3 {
            let env = Fixture()
            defer { PerfKit.cleanup(env) }
            var configuration = env.configuration()
            configuration.browserApp = app

            let host = try await VeilHost.start(configuration)
            let client = try await env.client()

            // A regular surface.list is read-only and must NOT launch the browser kernel.
            let _: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
            try await Task.sleep(for: .seconds(1))
            let beforeTree = PerfKit.captureDescendantTree(rootPid: myPid)
            #expect(!beforeTree.values.contains { $0.name.contains("veil-browser") },
                    "regular surface.list unexpectedly spawned browser kernel")

            // surface.prewarm launches the kernel asynchronously without blocking the call.
            let _: VPEmpty = try await client.call(.surfacePrewarm, VPEmpty())
            let spawnDeadline = ContinuousClock.now + .seconds(5)
            var spawned = false
            while ContinuousClock.now < spawnDeadline {
                let tree = PerfKit.captureDescendantTree(rootPid: myPid)
                if tree.values.contains(where: { $0.name.contains("veil-browser") }) {
                    spawned = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(spawned, "surface.prewarm run \(run) did not spawn veil-browser within 5s")
            try await Task.sleep(for: .milliseconds(1500))

            let t0 = ContinuousClock.now
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = PerfKit.dataURL("<!doctype html><title>Prewarm \(run)</title><body style='margin:0;background:#123456'></body>")
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            prewarmFirstOpenMs.append(PerfKit.ms(since: t0))

            let (sid, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
                $0.surfaceID = opened.surfaceID
                $0.layer = true
            })
            let layer = try await PerfKit.waitFirstLayer(events, timeout: .seconds(15))
            #expect(layer.contextID != 0, "prewarm run \(run) failed to get layer context")
            prewarmFirstLayerMs.append(PerfKit.ms(since: t0))

            client.cancel(stream: sid)
            client.close()
            await host.shutdown()
        }

        PerfKit.recordLatency(name: "prewarm_first_open", samples: prewarmFirstOpenMs)
        let layerStats = PerfKit.recordLatency(name: "prewarm_first_layer", samples: prewarmFirstLayerMs)
        #expect(layerStats.median < 300.0, "prewarm_first_layer median \(layerStats.median)ms >= 300ms")
    }

    // MARK: - 2. Warm Open

    @Test func warmOpen() async throws {
        guard Self.enabled, let app = BrowserEndToEndTests.kernel else { return }

        let payload200KB = """
        <!doctype html><html><head><title>loading</title></head><body>
        \(String(repeating: "<p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor.</p>\n", count: 2400))
        <script>document.title = 'loaded-' + Math.round(performance.now());</script>
        </body></html>
        """
        let site = try LoopbackHTTPServer { request in
            if request.path.hasPrefix("/heavy") {
                return .text(200, payload200KB, type: "text/html")
            }
            return .text(404, "missing")
        }
        defer { site.stop() }

        let env = Fixture()
        defer { PerfKit.cleanup(env) }
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()

        // Warm up the browser kernel with an anchor page so the kernel stays alive across closes.
        let anchor: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = PerfKit.dataURL("<!doctype html><title>Anchor</title><body>anchor</body>")
            $0.width = 800
            $0.height = 600
            $0.scale = 2
        })
        let (anchorSID, anchorEvents) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = anchor.surfaceID
            $0.layer = true
        })
        let anchorLayer = try await PerfKit.waitFirstLayer(anchorEvents, timeout: .seconds(15))
        #expect(anchorLayer.contextID != 0)
        client.cancel(stream: anchorSID)

        var openToLayerMs: [Double] = []
        for i in 0..<5 {
            let t0 = ContinuousClock.now
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = PerfKit.dataURL("<!doctype html><title>Warm \(i)</title><body style='margin:0;background:#335577'><h1>Warm \(i)</h1></body>")
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            let (sid, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
                $0.surfaceID = opened.surfaceID
                $0.layer = true
            })
            let layer = try await PerfKit.waitFirstLayer(events, timeout: .seconds(15))
            #expect(layer.contextID != 0)
            openToLayerMs.append(PerfKit.ms(since: t0))
            client.cancel(stream: sid)
            let _: VPEmpty = try await client.call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = opened.surfaceID })
        }
        PerfKit.recordLatency(name: "warm_open_to_layer", samples: openToLayerMs)

        var load200KBMs: [Double] = []
        for i in 0..<5 {
            let t0 = ContinuousClock.now
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = "http://127.0.0.1:\(site.port)/heavy?n=\(i)"
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            let title = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(15)) {
                $0.hasPrefix("loaded-")
            }
            #expect(title.hasPrefix("loaded-"), "200KB page did not reach loaded title: \(title)")
            load200KBMs.append(PerfKit.ms(since: t0))
            let _: VPEmpty = try await client.call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = opened.surfaceID })
        }
        PerfKit.recordLatency(name: "warm_load_200kb_title", samples: load200KBMs)

        client.close()
        await host.shutdown()
    }

    // MARK: - 3. Switch Pages

    @Test func switchPages() async throws {
        guard Self.enabled, let app = BrowserEndToEndTests.kernel else { return }
        let env = Fixture()
        defer { PerfKit.cleanup(env) }
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()

        var pages: [String] = []
        let colors = ["#aa2222", "#22aa22", "#2222aa"]
        for (idx, color) in colors.enumerated() {
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = PerfKit.dataURL("<!doctype html><title>Page \(idx)</title><body style='margin:0;background:\(color)'><h1>P\(idx)</h1></body>")
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            let (sid, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
                $0.surfaceID = opened.surfaceID
                $0.layer = true
            })
            let layer = try await PerfKit.waitFirstLayer(events, timeout: .seconds(15))
            #expect(layer.contextID != 0)
            client.cancel(stream: sid)
            pages.append(opened.surfaceID)
        }

        // Start watching A, then cycle B -> C -> A ... for 10 switches.
        var activeSID: UInt64 = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = pages[0]
            $0.layer = true
        }).sid
        var switchMs: [Double] = []
        for step in 1...10 {
            let target = pages[step % 3]
            client.cancel(stream: activeSID)
            let t0 = ContinuousClock.now
            let (sid, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
                $0.surfaceID = target
                $0.layer = true
            })
            let layer = try await PerfKit.waitFirstLayer(events, timeout: .seconds(10))
            #expect(layer.contextID != 0)
            switchMs.append(PerfKit.ms(since: t0))
            activeSID = sid
        }
        client.cancel(stream: activeSID)
        PerfKit.recordLatency(name: "switch_page_to_layer", samples: switchMs)

        client.close()
        await host.shutdown()
    }

    // MARK: - 4. Input Latency

    @Test func inputLatency() async throws {
        guard Self.enabled, let app = BrowserEndToEndTests.kernel else { return }
        let env = Fixture()
        defer { PerfKit.cleanup(env) }
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()

        let html = """
        <!doctype html><html><head><title>ready</title></head>
        <body style="margin:0;height:20000px">
          <input id="inp" style="position:fixed;left:20px;top:20px;width:240px;height:40px">
          <div id="pad" style="position:fixed;left:20px;top:80px;width:240px;height:80px;background:#ccc"></div>
          <script>
            let pc = 0, kc = 0, tc = 0, sc = 0;
            const inp = document.getElementById('inp');
            const pad = document.getElementById('pad');
            inp.onfocus = () => { document.title = 'focused'; };
            pad.onpointerdown = () => { pc++; document.title = 'p:' + pc; };
            inp.onkeydown = (e) => { kc++; document.title = 'k:' + kc + ':' + e.key; };
            inp.oninput = (e) => { if (e.data === 'x') { tc++; document.title = 't:' + tc; } };
            window.addEventListener('scroll', () => { sc++; document.title = 's:' + sc; });
          </script>
        </body></html>
        """
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = PerfKit.dataURL(html)
            $0.width = 800
            $0.height = 600
            $0.scale = 2
        })
        let (watchSID, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = opened.surfaceID
            $0.layer = true
        })
        let layer = try await PerfKit.waitFirstLayer(events, timeout: .seconds(15))
        #expect(layer.contextID != 0)
        var activeWatchSID: UInt64? = watchSID
        let drainTask = Task {
            for try await _ in events {}
        }
        defer {
            drainTask.cancel()
            if let activeWatchSID { client.cancel(stream: activeWatchSID) }
        }

        let initialTitle = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(5)) {
            $0 == "ready"
        }
        #expect(initialTitle == "ready")

        // Baseline: 20x surfaceList round-trip.
        var listRttMs: [Double] = []
        for _ in 0..<20 {
            let t0 = ContinuousClock.now
            let _: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
            listRttMs.append(PerfKit.ms(since: t0))
        }
        let baselineStats = PerfKit.recordLatency(name: "surface_list_rtt", samples: listRttMs)

        let inputSID = client.openInput(.surfaceInput, VPSurfaceInputOpen.with { $0.surfaceID = opened.surfaceID })
        defer { client.closeInput(inputSID) }

        // 4a. Pointer down/up
        var pointerMs: [Double] = []
        for i in 1...20 {
            let t0 = ContinuousClock.now
            client.send(input: inputSID, VPSurfaceInputBatch.with {
                $0.events = [
                    .with { $0.pointer = .with { $0.phase = .down; $0.x = 140.0 / 800.0; $0.y = 120.0 / 600.0; $0.button = 0; $0.clicks = 1 } },
                    .with { $0.pointer = .with { $0.phase = .up; $0.x = 140.0 / 800.0; $0.y = 120.0 / 600.0; $0.button = 0; $0.clicks = 1 } },
                ]
            })
            let title = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(5)) {
                $0 == "p:\(i)"
            }
            #expect(title == "p:\(i)", "pointer \(i) title=\(title)")
            pointerMs.append(PerfKit.ms(since: t0))
        }
        PerfKit.recordLatency(name: "input_pointer_raw", samples: pointerMs, baselineMedianMs: baselineStats.median)

        // Focus input before key & text tests.
        client.send(input: inputSID, VPSurfaceInputBatch.with {
            $0.events = [
                .with { $0.pointer = .with { $0.phase = .down; $0.x = 140.0 / 800.0; $0.y = 40.0 / 600.0; $0.button = 0; $0.clicks = 1 } },
                .with { $0.pointer = .with { $0.phase = .up; $0.x = 140.0 / 800.0; $0.y = 40.0 / 600.0; $0.button = 0; $0.clicks = 1 } },
            ]
        })
        let focused = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(5)) {
            $0 == "focused"
        }
        #expect(focused == "focused")

        // 4b. KeyInput diagnostic across variants (10x each, 1s timeout; failures recorded as delivery stats)
        struct KeyVariant {
            let label: String
            let key: String
            let code: String
            let nativeKeyCode: UInt32
            let downText: String
        }
        let keyVariants: [KeyVariant] = [
            .init(label: "a", key: "a", code: "KeyA", nativeKeyCode: 0, downText: ""),
            .init(label: "a_text", key: "a", code: "KeyA", nativeKeyCode: 0, downText: "a"),
            .init(label: "Backspace", key: "Backspace", code: "Backspace", nativeKeyCode: 51, downText: ""),
            .init(label: "Enter", key: "Enter", code: "Enter", nativeKeyCode: 36, downText: "\r"),
            .init(label: "ArrowLeft", key: "ArrowLeft", code: "ArrowLeft", nativeKeyCode: 123, downText: ""),
        ]
        var expectedKeyCount = 0
        for variant in keyVariants {
            var deliveredMs: [Double] = []
            for _ in 0..<10 {
                let targetCount = expectedKeyCount + 1
                let t0 = ContinuousClock.now
                client.send(input: inputSID, VPSurfaceInputBatch.with {
                    $0.events = [
                        .with { $0.key = .with { $0.phase = .down; $0.key = variant.key; $0.code = variant.code; $0.nativeKeyCode = variant.nativeKeyCode; $0.text = variant.downText } },
                        .with { $0.key = .with { $0.phase = .up; $0.key = variant.key; $0.code = variant.code; $0.nativeKeyCode = variant.nativeKeyCode; $0.text = "" } },
                    ]
                })
                let title = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(1)) {
                    $0.hasPrefix("k:\(targetCount):")
                }
                if title.hasPrefix("k:\(targetCount):") {
                    deliveredMs.append(PerfKit.ms(since: t0))
                    expectedKeyCount = targetCount
                }
            }
            PerfKit.recordDelivery(name: "input_key_\(variant.label)", attempts: 10, samples: deliveredMs, baselineMedianMs: baselineStats.median)
            #expect(deliveredMs.count == 10, "key variant \(variant.label) delivered \(deliveredMs.count)/10")
        }

        // 4c. TextInput "x"
        var textMs: [Double] = []
        for i in 1...20 {
            let t0 = ContinuousClock.now
            client.send(input: inputSID, VPSurfaceInputBatch.with {
                $0.events = [.with { $0.text = .with { $0.text = "x" } }]
            })
            let title = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(5)) {
                $0 == "t:\(i)"
            }
            #expect(title == "t:\(i)", "text \(i) title=\(title)")
            textMs.append(PerfKit.ms(since: t0))
        }
        PerfKit.recordLatency(name: "input_text_raw", samples: textMs, baselineMedianMs: baselineStats.median)

        // 4d. Wheel dy=120
        var wheelMs: [Double] = []
        for i in 1...20 {
            let t0 = ContinuousClock.now
            client.send(input: inputSID, VPSurfaceInputBatch.with {
                $0.events = [.with { $0.wheel = .with { $0.x = 0.5; $0.y = 0.5; $0.dx = 0; $0.dy = 120 } }]
            })
            let title = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(5)) {
                $0 == "s:\(i)"
            }
            #expect(title == "s:\(i)", "wheel \(i) title=\(title)")
            wheelMs.append(PerfKit.ms(since: t0))
        }
        PerfKit.recordLatency(name: "input_wheel_raw", samples: wheelMs, baselineMedianMs: baselineStats.median)

        // 4b-video. Control check under video watch (layer=false) for variants `a` and `Backspace` (5x each).
        drainTask.cancel()
        if let sid = activeWatchSID {
            client.cancel(stream: sid)
            activeWatchSID = nil
        }
        let (keyVideoSID, keyVideoEvents) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = opened.surfaceID
            $0.layer = false
        })
        let keyVideoDrain = Task { for try await _ in keyVideoEvents {} }
        // Re-focus input and ensure stream is active before testing keys under video watch.
        try await Task.sleep(for: .milliseconds(250))
        for variant in [keyVariants[0], keyVariants[2]] {
            var deliveredMs: [Double] = []
            for _ in 0..<5 {
                let targetCount = expectedKeyCount + 1
                let t0 = ContinuousClock.now
                client.send(input: inputSID, VPSurfaceInputBatch.with {
                    $0.events = [
                        .with { $0.key = .with { $0.phase = .down; $0.key = variant.key; $0.code = variant.code; $0.nativeKeyCode = variant.nativeKeyCode; $0.text = variant.downText } },
                        .with { $0.key = .with { $0.phase = .up; $0.key = variant.key; $0.code = variant.code; $0.nativeKeyCode = variant.nativeKeyCode; $0.text = "" } },
                    ]
                })
                let title = try await PerfKit.waitTitle(client: client, surfaceID: opened.surfaceID, pollInterval: .milliseconds(5), timeout: .seconds(1)) {
                    $0.hasPrefix("k:\(targetCount):")
                }
                if title.hasPrefix("k:\(targetCount):") {
                    deliveredMs.append(PerfKit.ms(since: t0))
                    expectedKeyCount = targetCount
                }
            }
            PerfKit.recordDelivery(name: "input_key_video_\(variant.label)", attempts: 5, samples: deliveredMs, baselineMedianMs: baselineStats.median)
            #expect(deliveredMs.count == 5, "video key variant \(variant.label) delivered \(deliveredMs.count)/5")
        }
        keyVideoDrain.cancel()
        client.cancel(stream: keyVideoSID)

        // 4e. Optional: Input-to-pixel under video watch (red -> blue flip on click)
        let pixelHtml = """
        <!doctype html><html><head><title>pixel-ready</title></head>
        <body style="margin:0;width:100vw;height:100vh;background:rgb(255,0,0)"
              onpointerdown="this.dataset.blue = (this.dataset.blue === '1' ? '0' : '1'); this.style.background = this.dataset.blue === '1' ? 'rgb(0,0,255)' : 'rgb(255,0,0)';">
        </body></html>
        """
        let pxOpened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = PerfKit.dataURL(pixelHtml)
            $0.width = 640
            $0.height = 480
            $0.scale = 2
        })
        let (pxWatchSID, pxEvents) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = pxOpened.surfaceID
            $0.layer = false
        })
        let pxInputSID = client.openInput(.surfaceInput, VPSurfaceInputOpen.with { $0.surfaceID = pxOpened.surfaceID })
        defer {
            client.closeInput(pxInputSID)
            client.cancel(stream: pxWatchSID)
        }

        let decoder = PerfKit.CenterPixelDecoder()
        var iterator = pxEvents.makeAsyncIterator()
        // Wait for first red frame so video stream is hot.
        let warmDeadline = ContinuousClock.now + .seconds(10)
        var gotInitialRed = false
        while ContinuousClock.now < warmDeadline, let event = try await iterator.next() {
            if case let .frame(frame) = event, let rgb = decoder.decodeCenter(frame), rgb.r > 180, rgb.b < 60 {
                gotInitialRed = true
                break
            }
        }
        #expect(gotInitialRed, "video pixel warmup did not reach red frame")

        var inputToPixelMs: [Double] = []
        for i in 0..<10 {
            let expectBlue = (i % 2 == 0)
            let t0 = ContinuousClock.now
            client.send(input: pxInputSID, VPSurfaceInputBatch.with {
                $0.events = [
                    .with { $0.pointer = .with { $0.phase = .down; $0.x = 0.5; $0.y = 0.5; $0.button = 0; $0.clicks = 1 } },
                    .with { $0.pointer = .with { $0.phase = .up; $0.x = 0.5; $0.y = 0.5; $0.button = 0; $0.clicks = 1 } },
                ]
            })
            let deadline = ContinuousClock.now + .seconds(5)
            var matched = false
            while ContinuousClock.now < deadline, let event = try await iterator.next() {
                guard case let .frame(frame) = event, let rgb = decoder.decodeCenter(frame) else { continue }
                if expectBlue ? (rgb.b > 180 && rgb.r < 60) : (rgb.r > 180 && rgb.b < 60) {
                    matched = true
                    break
                }
            }
            #expect(matched, "input_to_pixel step \(i) timed out waiting for \(expectBlue ? "blue" : "red")")
            inputToPixelMs.append(PerfKit.ms(since: t0))
        }
        PerfKit.recordLatency(name: "input_to_pixel_video", samples: inputToPixelMs)

        client.close()
        await host.shutdown()
    }

    // MARK: - 5. Resource Usage

    @Test func resourceUsage() async throws {
        guard Self.enabled, let app = BrowserEndToEndTests.kernel else { return }
        let env = Fixture()
        defer { PerfKit.cleanup(env) }
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()

        let staticHTML = "<!doctype html><title>Static</title><body style='margin:0;background:#1e1e1e;color:#eee'><h1>Static Page</h1></body>"
        let animHTML = """
        <!doctype html><html><head><title>raf:0#0</title>
        <style>
          @keyframes spin { from { transform: rotate(0deg); } to { transform: rotate(360deg); } }
          #box { width: 180px; height: 180px; margin: 60px auto; background: linear-gradient(45deg, #f36, #36f); animation: spin 1s linear infinite; }
        </style></head>
        <body><div id="box"></div>
        <script>
          let frames = 0, seq = 0;
          function tick() { frames++; requestAnimationFrame(tick); }
          requestAnimationFrame(tick);
          setInterval(() => { seq++; document.title = 'raf:' + frames + '#' + seq; frames = 0; }, 1000);
        </script></body></html>
        """

        // 5a. Static page, no watcher
        let staticPage: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = PerfKit.dataURL(staticHTML)
            $0.width = 800
            $0.height = 600
            $0.scale = 2
        })
        try await Task.sleep(for: .seconds(1))
        let resStaticNoWatch = try await PerfKit.sampleResources(label: "res_static_nowatch", duration: .seconds(10))

        // 5b. Static page, layer watch
        let (staticWatchSID, staticEvents) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = staticPage.surfaceID
            $0.layer = true
        })
        _ = try await PerfKit.waitFirstLayer(staticEvents, timeout: .seconds(10))
        let drainStatic = Task { for try await _ in staticEvents {} }
        try await Task.sleep(for: .seconds(1))
        _ = try await PerfKit.sampleResources(label: "res_static_layer", duration: .seconds(10))
        drainStatic.cancel()
        client.cancel(stream: staticWatchSID)

        // Close static page before animation tests so only 1 animated page is active.
        let _: VPEmpty = try await client.call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = staticPage.surfaceID })

        // 5c. Animated page, layer watch
        let animPage: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = PerfKit.dataURL(animHTML)
            $0.width = 800
            $0.height = 600
            $0.scale = 2
        })
        let (animLayerSID, animLayerEvents) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = animPage.surfaceID
            $0.layer = true
        })
        _ = try await PerfKit.waitFirstLayer(animLayerEvents, timeout: .seconds(10))
        let drainAnimLayer = Task { for try await _ in animLayerEvents {} }
        try await Task.sleep(for: .seconds(1))
        _ = try await PerfKit.sampleResources(label: "res_anim_layer", duration: .seconds(10), client: client, rafSurfaceID: animPage.surfaceID)

        // 5d. Same animated page after closing watch (visibility throttling check)
        drainAnimLayer.cancel()
        client.cancel(stream: animLayerSID)
        try await Task.sleep(for: .seconds(1))
        _ = try await PerfKit.sampleResources(label: "res_anim_nowatch", duration: .seconds(10), client: client, rafSurfaceID: animPage.surfaceID)

        // 5e. Animated page, video watch (layer = false)
        let (animVideoSID, animVideoEvents) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = animPage.surfaceID
            $0.layer = false
        })
        let videoFrameCount = OSAllocatedUnfairLock(initialState: 0)
        let drainAnimVideo = Task {
            for try await event in animVideoEvents {
                if case let .frame(frame) = event, (frame.flags & 2) == 0 {
                    videoFrameCount.withLock { $0 += 1 }
                }
            }
        }
        try await Task.sleep(for: .seconds(1))
        videoFrameCount.withLock { $0 = 0 }
        _ = try await PerfKit.sampleResources(
            label: "res_anim_video",
            duration: .seconds(10),
            client: client,
            rafSurfaceID: animPage.surfaceID,
            extraNoteProvider: {
                let count = videoFrameCount.withLock { $0 }
                return String(format: "video_fps=%.1f", Double(count) / 10.0)
            }
        )
        drainAnimVideo.cancel()
        client.cancel(stream: animVideoSID)
        let _: VPEmpty = try await client.call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = animPage.surfaceID })

        // 5f. 5 static pages open simultaneously, no watchers
        var multiPages: [String] = []
        for i in 0..<5 {
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = PerfKit.dataURL("<!doctype html><title>Multi \(i)</title><body><h1>Page \(i)</h1><p>\(String(repeating: "text ", count: 200))</p></body>")
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            multiPages.append(opened.surfaceID)
        }
        try await Task.sleep(for: .seconds(1))
        let res5 = try await PerfKit.sampleResources(label: "res_5static_nowatch", duration: .seconds(10))
        let perPageIncrementalMB = (res5.rssMB - resStaticNoWatch.rssMB) / 4.0
        let perPageAvgMB = res5.rssMB / 5.0
        let perPageFootprintIncMB = (res5.footprintMB - resStaticNoWatch.footprintMB) / 4.0
        let perPageFootprintAvgMB = res5.footprintMB / 5.0
        print(String(format: "PERF res_5static_per_page total_rss=%.2fMB total_footprint=%.2fMB renderers=%d avg_rss=%.2fMB inc_rss=%.2fMB avg_footprint=%.2fMB inc_footprint=%.2fMB",
                     res5.rssMB, res5.footprintMB, res5.rendererCount, perPageAvgMB, perPageIncrementalMB, perPageFootprintAvgMB, perPageFootprintIncMB))
        PerfKit.appendJSON([
            "name": "res_5static_per_page",
            "kind": "summary",
            "totalRssMB": PerfKit.round2(res5.rssMB),
            "totalFootprintMB": PerfKit.round2(res5.footprintMB),
            "rendererCount": res5.rendererCount,
            "avgOf5MB": PerfKit.round2(perPageAvgMB),
            "incrementalPerExtraMB": PerfKit.round2(perPageIncrementalMB),
            "avgFootprintOf5MB": PerfKit.round2(perPageFootprintAvgMB),
            "incrementalFootprintPerExtraMB": PerfKit.round2(perPageFootprintIncMB),
        ])

        for id in multiPages {
            let _: VPEmpty = try await client.call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = id })
        }

        // 5g. 5 same-origin pages open simultaneously, no watchers (process-per-site validation)
        let sameOriginSite = try LoopbackHTTPServer { request in
            let pageNum = request.path.dropFirst(2)
            return .text(200, "<!doctype html><title>Site \(pageNum)</title><body><h1>Route \(request.path)</h1><p>\(String(repeating: "text ", count: 200))</p></body>", type: "text/html")
        }
        defer { sameOriginSite.stop() }
        var sameOriginPages: [String] = []
        for i in 0..<5 {
            let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
                $0.url = "http://127.0.0.1:\(sameOriginSite.port)/p\(i)"
                $0.width = 800
                $0.height = 600
                $0.scale = 2
            })
            sameOriginPages.append(opened.surfaceID)
        }
        try await Task.sleep(for: .seconds(1))
        let resSameOrigin = try await PerfKit.sampleResources(label: "res_5sameorigin_nowatch", duration: .seconds(10))
        let sameIncRssMB = (resSameOrigin.rssMB - resStaticNoWatch.rssMB) / 4.0
        let sameIncFootprintMB = (resSameOrigin.footprintMB - resStaticNoWatch.footprintMB) / 4.0
        print(String(format: "PERF res_5sameorigin_per_page total_rss=%.2fMB total_footprint=%.2fMB renderers=%d inc_rss=%.2fMB inc_footprint=%.2fMB",
                     resSameOrigin.rssMB, resSameOrigin.footprintMB, resSameOrigin.rendererCount, sameIncRssMB, sameIncFootprintMB))
        PerfKit.appendJSON([
            "name": "res_5sameorigin_per_page",
            "kind": "summary",
            "totalRssMB": PerfKit.round2(resSameOrigin.rssMB),
            "totalFootprintMB": PerfKit.round2(resSameOrigin.footprintMB),
            "rendererCount": resSameOrigin.rendererCount,
            "incrementalRssPerExtraMB": PerfKit.round2(sameIncRssMB),
            "incrementalFootprintPerExtraMB": PerfKit.round2(sameIncFootprintMB),
        ])
        #expect(resSameOrigin.rendererCount <= 2, "expected <= 2 renderers for 5 same-origin pages, got \(resSameOrigin.rendererCount)")
        #expect(sameIncFootprintMB < 30.0, "expected < 30MB incremental footprint per extra same-origin page, got \(sameIncFootprintMB)MB")

        for id in sameOriginPages {
            let _: VPEmpty = try await client.call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = id })
        }
        client.close()
        await host.shutdown()
    }
}

// MARK: - PerfKit Helpers

enum PerfKit {
    struct LatencyStats {
        let n: Int
        let median: Double
        let p95: Double
        let max: Double
    }

    struct ResourceSample {
        let cpuPercent: Double
        let rssMB: Double
        let footprintMB: Double
        let rendererCount: Int
        let hostCpuPercent: Double
    }

    struct ProcessInfoRow {
        let pid: Int32
        let ppid: Int32
        let rssKB: Int64
        let cpuSeconds: Double
        let name: String
    }

    static func dataURL(_ html: String) -> String {
        "data:text/html;base64," + Data(html.utf8).base64EncodedString()
    }

    static func ms(since start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }

    static func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    @discardableResult
    static func recordLatency(name: String, samples: [Double], baselineMedianMs: Double? = nil) -> LatencyStats {
        let sorted = samples.sorted()
        let n = sorted.count
        let median: Double = if n == 0 {
            0
        } else if n % 2 == 1 {
            sorted[n / 2]
        } else {
            (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0
        }
        let p95Index = n == 0 ? 0 : min(n - 1, max(0, Int(ceil(0.95 * Double(n))) - 1))
        let p95 = n == 0 ? 0 : sorted[p95Index]
        let maxVal = sorted.last ?? 0

        print(String(format: "PERF %@ n=%d median=%.2f p95=%.2f max=%.2f", name, n, median, p95, maxVal))
        var record: [String: Any] = [
            "name": name,
            "kind": "latency",
            "n": n,
            "medianMs": round2(median),
            "p95Ms": round2(p95),
            "maxMs": round2(maxVal),
            "samplesMs": samples.map(round2),
        ]
        if let baselineMedianMs {
            let netMedian = max(0, median - baselineMedianMs)
            let netP95 = max(0, p95 - baselineMedianMs)
            let netMax = max(0, maxVal - baselineMedianMs)
            let netName = name.replacingOccurrences(of: "_raw", with: "_net")
            print(String(format: "PERF %@ n=%d median=%.2f p95=%.2f max=%.2f (baseline=%.2f)",
                         netName, n, netMedian, netP95, netMax, baselineMedianMs))
            record["baselineMedianMs"] = round2(baselineMedianMs)
            record["netMedianMs"] = round2(netMedian)
            record["netP95Ms"] = round2(netP95)
            record["netMaxMs"] = round2(netMax)
        }
        appendJSON(record)
        return LatencyStats(n: n, median: median, p95: p95, max: maxVal)
    }

    static func recordDelivery(name: String, attempts: Int, samples: [Double], baselineMedianMs: Double) {
        let delivered = samples.count
        var record: [String: Any] = [
            "name": name,
            "kind": "delivery",
            "attempts": attempts,
            "delivered": delivered,
            "baselineMedianMs": round2(baselineMedianMs),
        ]
        if delivered == 0 {
            print("PERF \(name) delivered=0/\(attempts)")
        } else {
            let sorted = samples.sorted()
            let median = delivered % 2 == 1 ? sorted[delivered / 2] : (sorted[delivered / 2 - 1] + sorted[delivered / 2]) / 2.0
            let p95Index = min(delivered - 1, max(0, Int(ceil(0.95 * Double(delivered))) - 1))
            let p95 = sorted[p95Index]
            let maxVal = sorted.last ?? 0
            print(String(format: "PERF %@ delivered=%d/%d median=%.2f p95=%.2f max=%.2f (net_median=%.2f)",
                         name, delivered, attempts, median, p95, maxVal, max(0, median - baselineMedianMs)))
            record["medianMs"] = round2(median)
            record["p95Ms"] = round2(p95)
            record["maxMs"] = round2(maxVal)
            record["netMedianMs"] = round2(max(0, median - baselineMedianMs))
            record["samplesMs"] = samples.map(round2)
        }
        appendJSON(record)
    }

    static func waitFirstLayer(_ events: AsyncThrowingStream<VPClient.MediaEvent, any Error>, timeout: Duration) async throws -> VPSurfaceLayer {
        try await withThrowingTaskGroup(of: VPSurfaceLayer?.self) { group in
            group.addTask {
                for try await event in events {
                    if case let .meta(meta) = event, meta.kind == "layer",
                       let layer = try? VPSurfaceLayer(serializedBytes: meta.payload), layer.contextID != 0 {
                        return layer
                    }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            guard let first else { throw CancellationError() }
            return first
        }
    }

    static func waitFirstKeyframe(_ events: AsyncThrowingStream<VPClient.MediaEvent, any Error>, timeout: Duration) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                var configured = false
                for try await event in events {
                    if case let .frame(frame) = event {
                        if (frame.flags & 2) != 0 { configured = true }
                        if (frame.flags & 1) != 0, configured || frame.flags & 2 == 0 { return true }
                    }
                }
                return false
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return false
            }
            let first = try await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    static func waitTitle(
        client: VPClient,
        surfaceID: String,
        pollInterval: Duration,
        timeout: Duration,
        matching: (String) -> Bool
    ) async throws -> String {
        let deadline = ContinuousClock.now + timeout
        var last = ""
        while ContinuousClock.now < deadline {
            let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
            last = list.userPages.first(where: { $0.surfaceID == surfaceID })?.title ?? ""
            if matching(last) { return last }
            try await Task.sleep(for: pollInterval)
        }
        return last
    }

    static func sampleResources(
        label: String,
        duration: Duration,
        client: VPClient? = nil,
        rafSurfaceID: String? = nil,
        extraNoteProvider: (@Sendable () -> String)? = nil
    ) async throws -> ResourceSample {
        let rootPid = ProcessInfo.processInfo.processIdentifier
        let snap0 = captureDescendantTree(rootPid: rootPid)
        let selfCpu0 = selfCpuSeconds()
        let t0 = ContinuousClock.now

        var rafCounts: [Int] = []
        var rafSeqs: [Int] = []
        if let client, let rafSurfaceID {
            for _ in 0..<10 {
                try await Task.sleep(for: .seconds(1))
                let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
                let title = list.userPages.first(where: { $0.surfaceID == rafSurfaceID })?.title ?? ""
                if title.hasPrefix("raf:") {
                    let body = title.dropFirst(4)
                    let parts = body.split(separator: "#")
                    if let c = parts.first.flatMap({ Int($0) }) { rafCounts.append(c) }
                    if parts.count > 1, let s = Int(parts[1]) { rafSeqs.append(s) }
                }
            }
        } else {
            try await Task.sleep(for: duration)
        }

        let wallSeconds = ms(since: t0) / 1000.0
        let snap1 = captureDescendantTree(rootPid: rootPid)
        let selfCpu1 = selfCpuSeconds()

        var kernelCpuDelta = 0.0
        for (pid, row1) in snap1 {
            if let row0 = snap0[pid] {
                kernelCpuDelta += max(0, row1.cpuSeconds - row0.cpuSeconds)
            } else {
                kernelCpuDelta += row1.cpuSeconds
            }
        }
        let kernelCpuPct = wallSeconds > 0 ? (kernelCpuDelta / wallSeconds) * 100.0 : 0
        let hostCpuPct = wallSeconds > 0 ? (max(0, selfCpu1 - selfCpu0) / wallSeconds) * 100.0 : 0
        let totalRssMB = Double(snap1.values.reduce(0) { $0 + $1.rssKB }) / 1024.0
        var footprintByPid: [Int32: (bytes: UInt64, ok: Bool)] = [:]
        var totalFootprintBytes: UInt64 = 0
        var footprintUnavailable: [Int32] = []
        for pid in snap1.keys {
            let fp = physicalFootprintBytes(pid: pid)
            footprintByPid[pid] = fp
            if fp.ok {
                totalFootprintBytes += fp.bytes
            } else {
                footprintUnavailable.append(pid)
            }
        }
        let totalFootprintMB = Double(totalFootprintBytes) / (1024.0 * 1024.0)
        let rendererCount = snap1.values.filter { $0.name.contains("Renderer") }.count

        let helpers = snap1.values
            .sorted { $0.rssKB > $1.rssKB }
            .map { row -> [String: Any] in
                let fp = footprintByPid[row.pid] ?? (0, false)
                return [
                    "pid": row.pid,
                    "name": row.name,
                    "rssMB": round2(Double(row.rssKB) / 1024.0),
                    "footprintMB": round2(Double(fp.bytes) / (1024.0 * 1024.0)),
                    "footprintAvailable": fp.ok,
                ]
            }
        let helperSummary = snap1.values
            .sorted { $0.rssKB > $1.rssKB }
            .map { row in
                let fp = footprintByPid[row.pid] ?? (0, false)
                let fpNote = fp.ok ? String(format: "%.1fMB", Double(fp.bytes) / (1024.0 * 1024.0)) : "0.0MB(unavail)"
                return String(format: "%@(%d)=rss:%.1fMB/fp:%@", row.name, row.pid, Double(row.rssKB) / 1024.0, fpNote)
            }
            .joined(separator: ", ")

        var extraParts: [String] = [String(format: "host_self_cpu=%.2f%%", hostCpuPct)]
        if !footprintUnavailable.isEmpty {
            extraParts.append("fp_unavail=\(footprintUnavailable.sorted().map(String.init).joined(separator: ","))")
        }
        var rafAvg: Double?
        if !rafCounts.isEmpty {
            let avg = Double(rafCounts.reduce(0, +)) / Double(rafCounts.count)
            rafAvg = avg
            let uniqueSeqs = Set(rafSeqs).count
            extraParts.append(String(format: "raf_avg=%.1f/s(ticks=%d,samples=%@)", avg, uniqueSeqs, rafCounts.map(String.init).joined(separator: ",")))
        } else if rafSurfaceID != nil {
            extraParts.append("raf_avg=none")
        }
        if let note = extraNoteProvider?() { extraParts.append(note) }

        print(String(format: "PERF %@ cpu=%.2f%% rss=%.2fMB footprint=%.2fMB procs=%d renderers=%d %@ | helpers=[%@]",
                     label, kernelCpuPct, totalRssMB, totalFootprintMB, snap1.count, rendererCount, extraParts.joined(separator: " "), helperSummary))

        var record: [String: Any] = [
            "name": label,
            "kind": "resource",
            "cpuPercent": round2(kernelCpuPct),
            "rssMB": round2(totalRssMB),
            "footprintMB": round2(totalFootprintMB),
            "hostSelfCpuPercent": round2(hostCpuPct),
            "processCount": snap1.count,
            "rendererCount": rendererCount,
            "wallSeconds": round2(wallSeconds),
            "helpers": helpers,
        ]
        if !footprintUnavailable.isEmpty {
            record["footprintUnavailablePids"] = footprintUnavailable.sorted()
        }
        if let rafAvg {
            record["rafAvgPerSec"] = round2(rafAvg)
            record["rafSamples"] = rafCounts
            record["rafSeqs"] = rafSeqs
        }
        appendJSON(record)
        return ResourceSample(cpuPercent: kernelCpuPct, rssMB: totalRssMB, footprintMB: totalFootprintMB, rendererCount: rendererCount, hostCpuPercent: hostCpuPct)
    }

    static func physicalFootprintBytes(pid: Int32) -> (bytes: UInt64, ok: Bool) {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return rc == 0 ? (info.ri_phys_footprint, true) : (0, false)
    }

    static func selfCpuSeconds() -> Double {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let user = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0
        return user + sys
    }

    static func captureDescendantTree(rootPid: Int32) -> [Int32: ProcessInfoRow] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-A", "-o", "pid=,ppid=,rss=,time=,comm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return [:]
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return [:] }

        var rowsByPid: [Int32: ProcessInfoRow] = [:]
        var childrenByParent: [Int32: [Int32]] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let row = parsePsLine(String(line)) else { continue }
            rowsByPid[row.pid] = row
            childrenByParent[row.ppid, default: []].append(row.pid)
        }

        var descendants: [Int32: ProcessInfoRow] = [:]
        var queue = childrenByParent[rootPid] ?? []
        var idx = 0
        while idx < queue.count {
            let pid = queue[idx]
            idx += 1
            if let row = rowsByPid[pid], descendants[pid] == nil {
                descendants[pid] = row
                if let kids = childrenByParent[pid] {
                    queue.append(contentsOf: kids)
                }
            }
        }
        return descendants
    }

    static func parsePsLine(_ line: String) -> ProcessInfoRow? {
        var rest = line.drop(while: \.isWhitespace)
        func takeToken() -> Substring? {
            rest = rest.drop(while: \.isWhitespace)
            guard !rest.isEmpty else { return nil }
            let token = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(token.count)
            return token
        }
        guard let pidTok = takeToken(), let pid = Int32(pidTok),
              let ppidTok = takeToken(), let ppid = Int32(ppidTok),
              let rssTok = takeToken(), let rssKB = Int64(rssTok),
              let timeTok = takeToken(), let cpuSeconds = parsePsTime(String(timeTok)) else {
            return nil
        }
        let comm = String(rest.drop(while: \.isWhitespace))
        let shortName = URL(fileURLWithPath: comm).lastPathComponent
        return ProcessInfoRow(pid: pid, ppid: ppid, rssKB: rssKB, cpuSeconds: cpuSeconds, name: shortName.isEmpty ? comm : shortName)
    }

    /// Parses `ps` `time=` field: `[[dd-]hh:]mm:ss.ss` (or `mm:ss`).
    static func parsePsTime(_ raw: String) -> Double? {
        var days = 0.0
        var timePart = raw
        if let dash = raw.firstIndex(of: "-") {
            guard let d = Double(raw[..<dash]) else { return nil }
            days = d
            timePart = String(raw[raw.index(after: dash)...])
        }
        let parts = timePart.split(separator: ":").compactMap { Double($0) }
        switch parts.count {
        case 2:
            return days * 86400.0 + parts[0] * 60.0 + parts[1]
        case 3:
            return days * 86400.0 + parts[0] * 3600.0 + parts[1] * 60.0 + parts[2]
        default:
            return nil
        }
    }

    static func appendJSON(_ object: [String: Any]) {
        guard let outPath = ProcessInfo.processInfo.environment["VEIL_PERF_OUT"], !outPath.isEmpty else { return }
        var enriched = object
        enriched["timestamp"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: enriched, options: [.sortedKeys]) else { return }
        var line = data
        line.append(0x0A)
        let url = URL(fileURLWithPath: outPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outPath), let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }

    static func cleanup(_ env: Fixture) {
        try? FileManager.default.removeItem(atPath: env.directory)
        try? FileManager.default.removeItem(atPath: env.socket)
    }

    final class CenterPixelDecoder {
        private let assembler = H264SampleAssembler()
        private var session: VTDecompressionSession?
        private var format: CMFormatDescription?

        func decodeCenter(_ frame: VPMediaFrame) -> (r: UInt8, g: UInt8, b: UInt8)? {
            if (frame.flags & 2) != 0 {
                assembler.configure(frame.payload)
                return nil
            }
            guard let sample = assembler.sample(frame.payload, ptsMicros: frame.ptsUs, isKeyframe: (frame.flags & 1) != 0),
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
            nonisolated(unsafe) var rgb: (UInt8, UInt8, UInt8)?
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                guard status == noErr, let image else { return }
                CVPixelBufferLockBaseAddress(image, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                let width = CVPixelBufferGetWidth(image)
                let height = CVPixelBufferGetHeight(image)
                let row = CVPixelBufferGetBytesPerRow(image)
                if let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self), width > 2, height > 2 {
                    let px = base + (height / 2) * row + (width / 2) * 4
                    rgb = (px[2], px[1], px[0])
                }
            }
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            return rgb
        }

        deinit {
            if let session { VTDecompressionSessionInvalidate(session) }
        }
    }
}
