import AppKit
import CoreVideo
import SwiftUI
import Testing
import VeilTestSupport
import VeilClientRuntime
import VeilMedia
import VeilProtocol
import VeilTransport
@testable import VeilUI

@MainActor
@Suite struct SurfaceViewerTests {
    /// BRW-03: the last decoded frame can be larger than the next window.
    @Test func oldFrameDoesNotSetTheMinimumViewport() throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        defer { peer.close() }
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 1800, 1400, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        session.show(try #require(buffer))
        let viewer = NSHostingController(rootView: SurfaceViewer(session: session, agentName: "Test"))
        for size in [CGSize(width: 500, height: 400), CGSize(width: 990, height: 540), CGSize(width: 450, height: 740)] {
            #expect(viewer.sizeThatFits(in: size) == size)
        }
    }

    @Test func handbackAppliesLatestSizeAndDisplayChangesUpdateScale() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .agent
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        session.containerChanged(CGSize(width: 810, height: 620), scale: 2)
        try await waitUntil { session.space.controller == .agent }
        let size = CGSize(width: 501, height: 413)
        session.containerChanged(size, scale: 2)
        try await waitUntil { requests.contains { $0.width == 501 && $0.height == 413 } }

        // Handing back control keeps the fitted size without sending an unexpected resize.
        let countBeforeRelease = requests.count
        let release = try VPSurfaceOverlay.with { $0.controller = .none; $0.epoch = 1 }.serializedData()
        peer.send(.with { $0.mediaMeta = .with { $0.sid = watchID; $0.kind = "overlay"; $0.payload = release } })
        try await waitUntil { session.personMayAct }
        try await Task.sleep(for: .milliseconds(50))
        #expect(requests.count == countBeforeRelease)
        #expect(requests.last?.width == 501)
        #expect(requests.last?.height == 413)
        session.containerChanged(size, scale: 1)
        try await waitUntil { requests.last?.scale == 1 }
        #expect(requests.last?.width == 501)
        #expect(requests.last?.height == 413)
        #expect(requests.last?.scale == 1)
    }

    @Test func agentControlStillFitsContainer() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .agent
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        try await waitUntil { !session.personMayAct && !session.page.surfaceID.isEmpty }
        session.containerChanged(CGSize(width: 640, height: 480), scale: 2)
        try await waitUntil { requests.contains { $0.width == 640 && $0.height == 480 } }
    }

    @Test func viewportOverrideBlocksFit() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.page.viewportOverrideWidth = 1024
                        $0.page.viewportOverrideHeight = 768
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        try await waitUntil { session.page.viewportOverrideWidth == 1024 }
        session.containerChanged(CGSize(width: 640, height: 480), scale: 2)
        try await Task.sleep(for: .milliseconds(300))
        #expect(requests.isEmpty)
    }

    @Test func zeroLengthH264ParameterSetsAreRejectedWithoutCrashing() {
        let assembler = H264SampleAssembler()
        #expect(!assembler.configure(Data([4, 0, 0, 0, 0])))
        #expect(!assembler.configure(Data([4, 0, 0, 0, 1, 0x68])))
        #expect(!assembler.configure(Data([4, 0, 1, 0x67, 0, 0])))
    }

    @Test func initialMountConfiguresViewportToFillContainer() async throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        let hosting = NSHostingView(rootView: SurfaceViewer(session: session, agentName: "Test"))
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        defer { session.stop(); peer.close(); host.cancel() }
        try await waitUntil { !requests.isEmpty }
        #expect(requests.last?.width == 640)
        #expect(requests.last?.height == 480)
    }

    @Test func restartingSessionRefitsKnownContainer() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    let watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.containerChanged(CGSize(width: 520, height: 680), scale: 2)
        session.start()
        try await waitUntil { !requests.isEmpty }
        #expect(requests.last?.width == 520)
        #expect(requests.last?.height == 680)

        requests.removeAll()
        session.stop()
        session.start()
        try await waitUntil { !requests.isEmpty }
        #expect(requests.last?.width == 520)
        #expect(requests.last?.height == 680)
    }

    @Test func mismatchedFrameWhileFittingSchedulesRefitRetry() async throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        var firstConfigureReceived = false
        var releaseFirstConfigure: CheckedContinuation<Void, Never>?
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    if !firstConfigureReceived {
                        firstConfigureReceived = true
                        await withCheckedContinuation { continuation in
                            releaseFirstConfigure = continuation
                        }
                    }
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { releaseFirstConfigure?.resume(); session.stop(); peer.close(); host.cancel() }
        session.start()
        session.containerChanged(CGSize(width: 640, height: 480), scale: 2)
        try await waitUntil { requests.count == 1 }

        // While the first configure is still in flight, a smaller stale frame arrives.
        var staleBuffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 400, 300, kCVPixelFormatType_32BGRA, nil, &staleBuffer) == kCVReturnSuccess)
        session.show(try #require(staleBuffer))

        // Finish the first configure; the scheduled mismatch retry must send a follow-up configure.
        releaseFirstConfigure?.resume()
        releaseFirstConfigure = nil
        try await waitUntil { requests.count >= 2 }
        #expect(requests.last?.width == 640)
        #expect(requests.last?.height == 480)
    }

    @Test func overlayReleaseFromAgentRefitsKnownContainerWhenWantedFitIsNil() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        session.containerChanged(CGSize(width: 540, height: 700), scale: 2)
        try await waitUntil { requests.count == 1 }

        // Agent takes control at epoch 2 with no further container resize (wantedFit is nil).
        let take = try VPSurfaceOverlay.with { $0.controller = .agent; $0.epoch = 2 }.serializedData()
        peer.send(.with { $0.mediaMeta = .with { $0.sid = watchID; $0.kind = "overlay"; $0.payload = take } })
        try await waitUntil { !session.personMayAct }

        // Container resized while agent held it: viewer fits to 600×720 during agent control (throttled),
        // and releasing control keeps that fitted size.
        requests.removeAll()
        session.containerChanged(CGSize(width: 600, height: 720), scale: 2)
        try await waitUntil { requests.contains { $0.width == 600 && $0.height == 720 } }

        let release = try VPSurfaceOverlay.with { $0.controller = .none; $0.epoch = 2 }.serializedData()
        peer.send(.with { $0.mediaMeta = .with { $0.sid = watchID; $0.kind = "overlay"; $0.payload = release } })
        try await waitUntil { session.personMayAct }
        #expect(requests.last?.width == 600)
        #expect(requests.last?.height == 720)
    }

    @Test func surfaceInputViewUsesAdaptiveThemeBackdropWhenLayerModeActive() throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        defer { peer.close() }
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        #expect(session.edgeColor == nil)

        let view = SurfaceInputView(session: session)
        view.appearance = NSAppearance(named: .darkAqua)
        view.viewDidChangeEffectiveAppearance()
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let darkColor = try #require(view.layer?.backgroundColor?.converted(to: srgb, intent: .defaultIntent, options: nil))
        let darkRGB = try #require(darkColor.components)
        #expect(abs(darkRGB[0] - 0x18 / 255.0) < 0.02)
        #expect(abs(darkRGB[1] - 0x18 / 255.0) < 0.02)
        #expect(abs(darkRGB[2] - 0x18 / 255.0) < 0.02)

        view.appearance = NSAppearance(named: .aqua)
        view.viewDidChangeEffectiveAppearance()
        let lightColor = try #require(view.layer?.backgroundColor?.converted(to: srgb, intent: .defaultIntent, options: nil))
        let lightRGB = try #require(lightColor.components)
        #expect(abs(lightRGB[0] - 1.0) < 0.02)
        #expect(abs(lightRGB[1] - 1.0) < 0.02)
        #expect(abs(lightRGB[2] - 1.0) < 0.02)

        view.appearance = NSAppearance(named: .darkAqua)
        view.viewDidChangeEffectiveAppearance()

        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        let pixelBuffer = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let row = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let p = base.advanced(by: 4 * row + 7 * 4).assumingMemoryBound(to: UInt8.self)
            p[0] = 0x10; p[1] = 0x20; p[2] = 0x30; p[3] = 0xFF
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        session.show(pixelBuffer)
        let sampled = try #require(session.edgeColor?.components)
        #expect(abs(sampled[0] - 0x30 / 255.0) < 0.01)
        #expect(abs(sampled[1] - 0x20 / 255.0) < 0.01)
        #expect(abs(sampled[2] - 0x10 / 255.0) < 0.01)
    }

    @Test func surfaceInputViewDisablesImplicitLayerActions() throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        defer { peer.close() }
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        let view = SurfaceInputView(session: session)
        let layer = try #require(view.layer)
        let actions = try #require(layer.actions)
        for key in ["bounds", "position", "frame", "backgroundColor"] {
            #expect(actions[key] is NSNull, "expected NSNull action for \(key)")
        }
    }

    @Test func maximizeJumpAndResyncBypassThrottleDelay() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        try await waitUntil { !session.page.surfaceID.isEmpty }

        if RemoteLayer.isAvailable {
            let layerData = try VPSurfaceLayer.with {
                $0.contextID = 1
                $0.width = 1000
                $0.height = 1200
                $0.scale = 2
            }.serializedData()
            peer.send(.with { $0.mediaMeta = .with { $0.sid = watchID; $0.kind = "layer"; $0.payload = layerData } })
            try await waitUntil { session.displayRect.width == 500 && session.displayRect.height == 600 }
        }

        session.containerChanged(CGSize(width: 500, height: 600), scale: 2)
        try await waitUntil { requests.last?.width == 500 && requests.last?.height == 600 }

        // Sudden large maximize jump must bypass throttle and dispatch immediately.
        requests.removeAll()
        session.containerChanged(CGSize(width: 1200, height: 900), scale: 2)
        try await waitUntil { requests.last?.width == 1200 && requests.last?.height == 900 }

        // Resync after display mismatch also bypasses throttle immediately.
        requests.removeAll()
        session.resyncIfNeeded()
        try await waitUntil { requests.last?.width == 1200 && requests.last?.height == 900 }
    }

    @Test func physicalKeyDownAndUpReachTheInputStream() async throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var inputSID: UInt64 = 0
        var batches: [VPSurfaceInputBatch] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.streamOpen.op == VPOperation.surfaceInput.rawValue {
                    inputSID = frame.streamOpen.sid
                } else if inputSID != 0, frame.streamItem.sid == inputSID,
                          let batch = try? VPSurfaceInputBatch(serializedBytes: frame.streamItem.payload) {
                    batches.append(batch)
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        try await waitUntil { session.personMayAct && inputSID != 0 }

        let view = SurfaceInputView(session: session)
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))
        view.keyDown(with: event)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .down && $0.key.nativeKeyCode == 0 && $0.key.key == "a"
            }
        }
        let sentEvents = batches.flatMap(\.events)
        let downs = sentEvents.filter { $0.key.phase == .down && $0.key.nativeKeyCode == 0 }
        #expect(downs.count == 1)

        view.keyUp(with: event)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .up && $0.key.nativeKeyCode == 0 && $0.key.key == "a"
            }
        }

        let shiftA = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "A",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))
        view.keyDown(with: shiftA)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .down && $0.key.key == "A" && $0.key.code == "KeyA" && ($0.key.modifiers & 1) != 0
            }
        }

        let shiftOne = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "!",
            charactersIgnoringModifiers: "1",
            isARepeat: false,
            keyCode: 18
        ))
        view.keyDown(with: shiftOne)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .down && $0.key.key == "!" && $0.key.code == "Digit1"
            }
        }

        let shiftDown = try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        ))
        view.flagsChanged(with: shiftDown)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .down && $0.key.key == "Shift" && $0.key.code == "ShiftLeft"
            }
        }
        let shiftUp = try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        ))
        view.flagsChanged(with: shiftUp)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .up && $0.key.key == "Shift" && $0.key.code == "ShiftLeft"
            }
        }

        let commandDown = try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 55
        ))
        view.flagsChanged(with: commandDown)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .down && $0.key.key == "Meta" && $0.key.code == "MetaLeft"
            }
        }
        view.setActive(false)
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.key.phase == .up && $0.key.key == "Meta" && $0.key.code == "MetaLeft"
            }
        }

        view.setMarkedText("你", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let enter = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        view.keyDown(with: enter)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!batches.flatMap(\.events).contains { $0.key.nativeKeyCode == 36 })
        view.unmarkText()
        view.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitUntil {
            batches.flatMap(\.events).contains { $0.text.text == "你" }
        }
    }

    @Test func dragAndReleaseOutsideClampToTheNearestEdge() async throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        var inputSID: UInt64 = 0
        var batches: [VPSurfaceInputBatch] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.streamOpen.op == VPOperation.surfaceInput.rawValue {
                    inputSID = frame.streamOpen.sid
                } else if inputSID != 0, frame.streamItem.sid == inputSID,
                          let batch = try? VPSurfaceInputBatch(serializedBytes: frame.streamItem.payload) {
                    batches.append(batch)
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        try await waitUntil { session.personMayAct && inputSID != 0 }

        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 100, 100, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        session.show(try #require(buffer))
        #expect(session.displayRect == CGRect(x: 0, y: 0, width: 50, height: 50))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 50, height: 50), styleMask: [.borderless], backing: .buffered, defer: false)
        let view = SurfaceInputView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 50, height: 50)
        window.contentView?.addSubview(view)

        func mouseEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: -10, y: 25),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
        }

        view.mouseDragged(with: try mouseEvent(.leftMouseDragged))
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.pointer.phase == .move && abs(CGFloat($0.pointer.x) - 0) < 0.001 && abs(CGFloat($0.pointer.y) - 0.5) < 0.001
            }
        }
        view.mouseUp(with: try mouseEvent(.leftMouseUp))
        try await waitUntil {
            batches.flatMap(\.events).contains {
                $0.pointer.phase == .up && abs(CGFloat($0.pointer.x) - 0) < 0.001 && abs(CGFloat($0.pointer.y) - 0.5) < 0.001
            }
        }

        view.rightMouseDragged(with: try mouseEvent(.rightMouseDragged))
        try await waitUntil {
            batches.flatMap(\.events).contains { $0.pointer.phase == .move && $0.pointer.button == 2 }
        }
        view.otherMouseDragged(with: try mouseEvent(.otherMouseDragged))
        try await waitUntil {
            batches.flatMap(\.events).contains { $0.pointer.phase == .move && $0.pointer.button == 1 }
        }
    }

    @Test func applicationShortcutsStayWithTheApp() throws {
        func event(_ character: String, _ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: character,
                charactersIgnoringModifiers: character,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        #expect(SurfaceInputView.applicationShortcut(try event("n", [.command])))
        #expect(SurfaceInputView.applicationShortcut(try event("n", [.shift, .command])))
        #expect(SurfaceInputView.applicationShortcut(try event("f", [.command])))
        #expect(SurfaceInputView.applicationShortcut(try event("s", [.control, .command])))
        #expect(SurfaceInputView.applicationShortcut(try event("i", [.option, .command])))
        #expect(SurfaceInputView.applicationShortcut(try event("b", [.shift, .command])))
        #expect(SurfaceInputView.applicationShortcut(try event("t", [.shift, .command])))
        #expect(SurfaceInputView.applicationShortcut(try event("\\", [.command])))
        #expect(!SurfaceInputView.applicationShortcut(try event("a", [.command])))
        #expect(!SurfaceInputView.applicationShortcut(try event("b", [.command])))
        #expect(!SurfaceInputView.applicationShortcut(try event("f", [.shift, .command])))
    }

    @Test func recordingClockFormatsMinutesSecondsAndHours() {
        let baseMs: Int64 = 1_765_000_000_000
        #expect(VeilLabels.recordingClock(startedAtMs: 0, now: Date(timeIntervalSince1970: 1_765_000_010)) == "00:00")
        #expect(VeilLabels.recordingClock(startedAtMs: baseMs, now: Date(timeIntervalSince1970: Double(baseMs - 500) / 1000)) == "00:00")
        #expect(VeilLabels.recordingClock(startedAtMs: baseMs, now: Date(timeIntervalSince1970: Double(baseMs + 4_200) / 1000)) == "00:04")
        #expect(VeilLabels.recordingClock(startedAtMs: baseMs, now: Date(timeIntervalSince1970: Double(baseMs + 75_900) / 1000)) == "01:15")
        #expect(VeilLabels.recordingClock(startedAtMs: baseMs, now: Date(timeIntervalSince1970: Double(baseMs + 3_661_000) / 1000)) == "1:01:01")
    }

    @Test func sessionTracksLiveRecordingStateAndDurationTimestamp() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let session = SurfaceSession(client: VPClient(transport: endpoint), surfaceID: "page")
        var watchID: UInt64 = 0
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watchID = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .agent
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = data } })
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); peer.close(); host.cancel() }
        session.start()
        try await waitUntil { !session.page.surfaceID.isEmpty }
        #expect(!session.isRecording)
        #expect(session.recordingStartedAtMs == 0)

        let startedMs: Int64 = 1_765_400_123_456
        let overlayStart = try VPSurfaceOverlay.with {
            $0.epoch = 1
            $0.controller = .agent
            $0.phase = .acting
            $0.recording = true
            $0.recordingStartedAtMs = startedMs
        }.serializedData()
        peer.send(.with { $0.mediaMeta = .with { $0.sid = watchID; $0.kind = "overlay"; $0.payload = overlayStart } })
        try await waitUntil { session.isRecording }
        #expect(session.recordingStartedAtMs == startedMs)

        let pageRecording = try VPSurfaceWatchUpdate.with {
            $0.page.surfaceID = "page"
            $0.page.recording = true
            $0.page.recordingStartedAtMs = startedMs
            $0.space.threadID = "thread"
            $0.space.controller = .agent
            $0.space.epoch = 1
        }.serializedData()
        peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = pageRecording } })
        try await waitUntil { session.page.recording }

        let overlayStop = try VPSurfaceOverlay.with {
            $0.epoch = 1
            $0.controller = .agent
            $0.phase = .idle
            $0.recording = false
            $0.recordingStartedAtMs = 0
        }.serializedData()
        let pageStop = try VPSurfaceWatchUpdate.with {
            $0.page.surfaceID = "page"
            $0.page.recording = false
            $0.page.recordingStartedAtMs = 0
            $0.space.threadID = "thread"
            $0.space.controller = .agent
            $0.space.epoch = 1
        }.serializedData()
        peer.send(.with { $0.mediaMeta = .with { $0.sid = watchID; $0.kind = "overlay"; $0.payload = overlayStop } })
        peer.send(.with { $0.streamItem = .with { $0.sid = watchID; $0.payload = pageStop } })
        try await waitUntil { !session.isRecording }
        #expect(session.recordingStartedAtMs == 0)
    }

    @Test func dynamicOverlayLayersAnimateAt30FpsAndRespectReduceMotion() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        window.contentView = container

        let edge = EdgeGlowLayerView()
        edge.frame = container.bounds
        container.addSubview(edge)
        edge.layoutSubtreeIfNeeded()

        let sublayers = try #require(edge.hostLayer.sublayers)
        #expect(sublayers.count == 2)
        let rimGradient = try #require(sublayers[1].sublayers?.first)
        let idleTurn = try #require(rimGradient.animation(forKey: "turn") as? CABasicAnimation)
        #expect(idleTurn.duration == EdgeGlowLayerView.idlePeriod)
        #expect(idleTurn.preferredFrameRateRange == DecorationFrameRate.range)

        edge.acting = true
        let actingTurn = try #require(rimGradient.animation(forKey: "turn") as? CABasicAnimation)
        #expect(actingTurn.duration == EdgeGlowLayerView.actingPeriod)

        edge.animated = false
        #expect(rimGradient.animation(forKey: "turn") == nil)

        let pulse = ActionPulseLayerView()
        pulse.frame = NSRect(x: 0, y: 0, width: 76, height: 76)
        container.addSubview(pulse)
        pulse.trigger(id: 1)
        let pulseLayers = try #require(pulse.hostLayer.sublayers)
        #expect(pulseLayers[1].animation(forKey: "burst") != nil)
        pulse.reduceMotion = true
        pulse.trigger(id: 2)
        #expect(pulseLayers[1].animation(forKey: "burst") == nil)
        #expect(pulseLayers[2].animation(forKey: "flash") != nil)

        let dot = PulseDotLayerView()
        dot.frame = NSRect(x: 0, y: 0, width: 12, height: 12)
        container.addSubview(dot)
        dot.layoutSubtreeIfNeeded()
        let dotLayers = try #require(dot.hostLayer.sublayers)
        #expect(dotLayers[0].animation(forKey: "ripple") != nil)
        #expect(dotLayers[1].animation(forKey: "breathe") != nil)
        dot.animated = false
        #expect(dotLayers[0].animation(forKey: "ripple") == nil)
        #expect(dotLayers[1].animation(forKey: "breathe") == nil)
    }

    @Test func watchStreamTerminationAllowsImmediateRestartAndAutoRecoversActiveViewer() async throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let session = SurfaceSession(client: client, surfaceID: "page")
        var watches = 0
        var requests: [VPSurfaceConfigureRequest] = []
        let host = Task {
            for try await frame in peer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    watches += 1
                    let sid = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = sid; $0.payload = data } })
                    if watches == 1 {
                        peer.send(.with { $0.streamEnd = .with { $0.sid = sid } })
                    }
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    requests.append(try VPSurfaceConfigureRequest(serializedBytes: frame.request.payload))
                    peer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        defer { session.stop(); client.close(); peer.close(); host.cancel() }

        // 1. Direct restart on SurfaceSession after stream termination without stop().
        session.containerChanged(CGSize(width: 520, height: 680), scale: 2)
        session.start()
        try await waitUntil { session.ended && watches == 1 }
        requests.removeAll()
        session.start()
        try await waitUntil { watches == 2 && !session.ended && requests.last?.width == 520 && requests.last?.height == 680 }

        // 2. Active SurfaceViewer automatically restarts after unexpected stream termination.
        let (vEndpoint, vPeer) = InMemoryTransport.pair()
        let vClient = VPClient(transport: vEndpoint)
        let viewerSession = SurfaceSession(client: vClient, surfaceID: "page")
        var viewerWatches = 0
        let viewerHost = Task {
            for try await frame in vPeer.inbound {
                if frame.streamOpen.op == VPOperation.surfaceWatch.rawValue {
                    viewerWatches += 1
                    let sid = frame.streamOpen.sid
                    let initial = VPSurfaceWatchUpdate.with {
                        $0.page.surfaceID = "page"
                        $0.space.threadID = "thread"
                        $0.space.controller = .none
                        $0.space.epoch = 1
                    }
                    let data = try initial.serializedData()
                    vPeer.send(.with { $0.streamItem = .with { $0.sid = sid; $0.payload = data } })
                    if viewerWatches == 1 {
                        vPeer.send(.with { $0.streamEnd = .with { $0.sid = sid } })
                    }
                } else if frame.request.op == VPOperation.surfaceConfigure.rawValue {
                    vPeer.send(.with { $0.response = .with { $0.id = frame.request.id; $0.ok = Data() } })
                }
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 480), styleMask: [.borderless], backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: SurfaceViewer(session: viewerSession, agentName: "Test", active: true))
        hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 480)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        defer { viewerSession.stop(); vClient.close(); vPeer.close(); viewerHost.cancel() }
        try await waitUntil { viewerWatches >= 2 && !viewerSession.ended }
    }
}
