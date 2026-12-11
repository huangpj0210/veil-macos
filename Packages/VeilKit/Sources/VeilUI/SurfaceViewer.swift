import os
import CoreImage
import Observation
import SwiftUI
import VeilClientRuntime
import VeilMedia
import VeilProtocol
import VideoToolbox

/// One viewer of a live surface (architecture §10.9): video from `surface.watch`,
/// overlay metadata, page state, and a person's input on `surface.input`.
///
/// On this Mac the page arrives directly as Chromium GPU process's Core Animation
/// context (`RemoteLayer` / `CALayerHost`, architecture §10.4): zero copies, zero
/// encoding/decoding, and a resize is on screen as soon as Chromium commits.
/// Otherwise screencast frames are decoded here. Either way the page is shown
/// 1:1, pinned to the top-left, together with its own size in one transaction.
/// Resizing therefore never stretches, letterboxes or blanks the picture: the
/// last frame stays until the next one, and uncovered space takes the page's
/// edge color.
private final class SessionCleanup: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var flushTask: Task<Void, Never>?
        var inputSID: UInt64?
        var client: VPClient?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func track(task: Task<Void, Never>?, flushTask: Task<Void, Never>?, inputSID: UInt64?, client: VPClient) {
        state.withLock {
            $0.task = task
            $0.flushTask = flushTask
            $0.inputSID = inputSID
            $0.client = client
        }
    }

    func updateFlush(_ flushTask: Task<Void, Never>?) {
        state.withLock { $0.flushTask = flushTask }
    }

    func tearDown() {
        let snapshot = state.withLock { state -> State in
            defer {
                state.task = nil
                state.flushTask = nil
                state.inputSID = nil
                state.client = nil
            }
            return state
        }
        snapshot.task?.cancel()
        snapshot.flushTask?.cancel()
        if let sid = snapshot.inputSID, let client = snapshot.client {
            client.closeInput(sid)
        }
    }

    deinit {
        tearDown()
    }
}

@MainActor @Observable
public final class SurfaceSession {
    public let surfaceID: String
    public private(set) var page = VPBrowserPage()
    public private(set) var space = VPBrowserSpace()
    public private(set) var overlay = VPSurfaceOverlay()
    public private(set) var cursor = "default"
    /// The latest agent cursor target and click pulse (0–1 coordinates), for the overlay.
    public private(set) var agentCursor: VPOverlayPoint?
    public private(set) var caption: VPOverlayLabel?
    public private(set) var pulse: (point: VPOverlayPoint, id: Int)?
    /// Frame size in pixels.
    public private(set) var videoSize = CGSize(width: 1280, height: 800)
    /// Where the picture is, in viewer points.
    public private(set) var displayRect = CGRect.zero
    public private(set) var ended = false
    public private(set) var receivedEventsCount: UInt64 = 0
    /// Debug snapshots cannot see layer contents set from IOSurfaces; in that mode frames also become images.
    public private(set) var mirroredFrame: CGImage?

    @ObservationIgnored public let layer = CALayer()
    @ObservationIgnored public private(set) var edgeColor: CGColor?
    @ObservationIgnored var onEdgeColor: ((CGColor?) -> Void)?
    @ObservationIgnored private let client: VPClient
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var activeRunID: UUID?
    @ObservationIgnored private var inputSID: UInt64?
    @ObservationIgnored private var pending: [VPSurfaceInputEvent] = []
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var pulses = 0
    @ObservationIgnored private let decoder = FrameDecoder()
    @ObservationIgnored private let cleanup = SessionCleanup()
    @ObservationIgnored private var container = CGSize.zero
    @ObservationIgnored private var pixelScale = 2.0
    @ObservationIgnored private var fitted: VPSurfaceConfigureRequest?
    @ObservationIgnored private var wantedFit: VPSurfaceConfigureRequest?
    @ObservationIgnored private var fitTask: Task<Void, Never>?
    @ObservationIgnored private var fitGeneration: UInt64 = 0
    @ObservationIgnored private var fitting = false
    @ObservationIgnored private var immediateFit = false
    @ObservationIgnored private var lastFit = ContinuousClock.now - .seconds(1)
    @ObservationIgnored private var lastMirror = ContinuousClock.now - .seconds(1)
    @ObservationIgnored private var lastMismatchFit = ContinuousClock.now - .seconds(5)
    @ObservationIgnored private var mismatchRetryTask: Task<Void, Never>?
    @ObservationIgnored private var mismatchRetryCount = 0
    /// Chromium's GPU `CAContext` while presenting the page; screencast video is off meanwhile.
    @ObservationIgnored private var hostLayer: CALayer?
    @ObservationIgnored private var layerContext: UInt32 = 0
    @ObservationIgnored private var layerScale = 2.0

    public init(client: VPClient, surfaceID: String) {
        self.client = client
        self.surfaceID = surfaceID
        layer.contentsGravity = .resize
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
    }

    public func start() {
        guard task == nil else { return }
        let runID = UUID()
        activeRunID = runID
        ended = false
        let wantsLayer = RemoteLayer.preferred
        let (watchSID, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = surfaceID
            $0.layer = wantsLayer
        })
        let sid = client.openInput(.surfaceInput, VPSurfaceInputOpen.with { $0.surfaceID = surfaceID })
        inputSID = sid
        if container.width > 0, container.height > 0 {
            fit(to: container, scale: pixelScale)
        }
        decoder.output = { [weak self] buffer in
            MainActor.assumeIsolated { self?.show(buffer) }
        }
        decoder.onDecodeFailure = { [weak client] in
            client?.reportMedia(stream: watchSID, backlog: 1)
        }
        let createdTask = Task { [weak self, decoder] in
            let assembler = H264SampleAssembler()
            do {
                for try await event in events {
                    guard !Task.isCancelled, let self else { return }
                    switch event {
                    case let .frame(frame):
                        self.receivedEventsCount &+= 1
                        guard self.hostLayer == nil else { continue }
                        if frame.flags & 2 != 0 {
                            assembler.configure(frame.payload)
                        } else if let sample = assembler.sample(frame.payload, ptsMicros: frame.ptsUs, isKeyframe: frame.flags & 1 != 0) {
                            decoder.decode(sample)
                        }
                    case let .meta(meta) where meta.kind == "layer":
                        self.receivedEventsCount &+= 1
                        if let layer = try? VPSurfaceLayer(serializedBytes: meta.payload) { self.applyLayer(layer) }
                    case let .meta(meta) where meta.kind == "overlay":
                        self.receivedEventsCount &+= 1
                        if let overlay = try? VPSurfaceOverlay(serializedBytes: meta.payload) { self.apply(overlay) }
                    case let .item(item):
                        self.receivedEventsCount &+= 1
                        if let update = try? VPSurfaceWatchUpdate(serializedBytes: item.payload) {
                            self.page = update.page
                            self.space = update.space
                            self.cursor = update.cursor
                            self.sendFit()
                        }
                    default:
                        break
                    }
                }
            } catch {}
            if !Task.isCancelled, let self, self.activeRunID == runID {
                self.handleStreamEnded()
            }
        }
        task = createdTask
        cleanup.track(task: createdTask, flushTask: flushTask, inputSID: sid, client: client)
    }

    private func handleStreamEnded() {
        task = nil
        activeRunID = nil
        flushTask?.cancel()
        flushTask = nil
        mismatchRetryTask?.cancel()
        mismatchRetryTask = nil
        mismatchRetryCount = 0
        fitGeneration &+= 1
        fitTask?.cancel()
        fitTask = nil
        fitting = false
        immediateFit = false
        pending = []
        wantedFit = nil
        fitted = nil
        removeHostLayer()
        decoder.output = nil
        decoder.onDecodeFailure = nil
        decoder.invalidate()
        if let inputSID { client.closeInput(inputSID) }
        inputSID = nil
        cleanup.tearDown()
        ended = true
    }

    public func stop() {
        activeRunID = nil
        task?.cancel()
        task = nil
        flushTask?.cancel()
        flushTask = nil
        mismatchRetryTask?.cancel()
        mismatchRetryTask = nil
        mismatchRetryCount = 0
        fitGeneration &+= 1
        fitTask?.cancel()
        fitTask = nil
        fitting = false
        immediateFit = false
        pending = []
        // A cached tab must learn the current controller again on reactivation.
        page = VPBrowserPage()
        overlay = VPSurfaceOverlay()
        wantedFit = nil
        fitted = nil
        removeHostLayer()
        decoder.output = nil
        decoder.onDecodeFailure = nil
        decoder.invalidate()
        if let inputSID { client.closeInput(inputSID) }
        inputSID = nil
        cleanup.tearDown()
    }

    /// One decoded frame: contents and size change together, so nothing in between is ever drawn.
    func show(_ buffer: CVPixelBuffer) {
        guard hostLayer == nil else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        let rect = place(size)
        CATransaction.commit()
        if let color = FrameDecoder.edgeColor(buffer), color != edgeColor {
            edgeColor = color
            onEdgeColor?(color)
        }
        if DebugFrameMirror.enabled {
            // Snapshots render layers without their IOSurface contents correctly; show the image instead.
            layer.isHidden = true
            if ContinuousClock.now - lastMirror > .milliseconds(100) {
                lastMirror = .now
                mirroredFrame = DebugFrameMirror.image(buffer)
            }
        }
        followFit(rect)
    }

    /// The kernel forwards Chromium's GPU `CAContext` (or context 0 when unavailable,
    /// falling back to video). Hosted once; afterwards only its page size changes.
    private func applyLayer(_ info: VPSurfaceLayer) {
        guard info.contextID != 0 else {
            removeHostLayer()
            return
        }
        if hostLayer == nil || layerContext != info.contextID {
            guard let created = RemoteLayer.host(info.contextID) else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostLayer?.removeFromSuperlayer()
            layer.contents = nil
            layer.addSublayer(created)
            CATransaction.commit()
            hostLayer = created
            layerContext = info.contextID
        }
        if edgeColor != nil {
            edgeColor = nil
            onEdgeColor?(nil)
        }
        guard info.width > 0, info.height > 0 else { return }
        layerScale = info.scale >= 1 ? info.scale : pixelScale
        let rect = place(CGSize(width: Int(info.width), height: Int(info.height)))
        followFit(rect)
    }

    private func removeHostLayer() {
        guard let hostLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostLayer.removeFromSuperlayer()
        CATransaction.commit()
        self.hostLayer = nil
        layerContext = 0
    }

    /// Puts a picture of `pixels` where `placement` says. The layer is scaled
    /// like the video would be when the page is larger than the viewer.
    @discardableResult
    private func place(_ pixels: CGSize) -> CGRect {
        let scale = hostLayer != nil ? layerScale : nil
        let rect = placement(for: pixels, scale: scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = rect
        if let hostLayer, let scale {
            let points = pixels.width / scale
            let ratio = points > 0 ? rect.width / points : 1
            hostLayer.setAffineTransform(abs(ratio - 1) < 0.0001 ? .identity : CGAffineTransform(scaleX: ratio, y: ratio))
        }
        CATransaction.commit()
        if pixels != videoSize { videoSize = pixels }
        if rect != displayRect { displayRect = rect }
        return rect
    }

    /// The page should end up at the viewer's size (unless overridden); ask again if it did not.
    private func followFit(_ rect: CGRect) {
        if mayFit, container.width > 0, container.height > 0 {
            let targetWidth = min(3840, max(320, container.width.rounded()))
            let targetHeight = min(2400, max(240, container.height.rounded()))
            if abs(rect.width - targetWidth) <= 2, abs(rect.height - targetHeight) <= 2 {
                mismatchRetryTask?.cancel()
                mismatchRetryTask = nil
                mismatchRetryCount = 0
            } else if !fitting {
                if ContinuousClock.now - lastMismatchFit > .milliseconds(500) {
                    lastMismatchFit = .now
                    mismatchRetryTask?.cancel()
                    mismatchRetryTask = nil
                    fitted = nil
                    fit(to: container, scale: pixelScale)
                }
            } else if mismatchRetryTask == nil, mismatchRetryCount < 3 {
                mismatchRetryCount += 1
                mismatchRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard let self, !Task.isCancelled else { return }
                    self.mismatchRetryTask = nil
                    self.resyncIfNeeded()
                }
            }
        }
    }

    /// Ensures the page's rendered frame matches the visible container unless viewport is overridden.
    public func resyncIfNeeded() {
        guard mayFit, container.width > 0, container.height > 0 else { return }
        let targetWidth = min(3840, max(320, container.width.rounded()))
        let targetHeight = min(2400, max(240, container.height.rounded()))
        if displayRect == .zero || abs(displayRect.width - targetWidth) > 2 || abs(displayRect.height - targetHeight) > 2 {
            fitted = nil
            fit(to: container, scale: pixelScale, immediate: true)
        }
    }

    /// 1:1 at the top-left; scaled down only if the page is larger than the viewer (while an agent holds it or viewport is overridden).
    /// `scale` is the page's own device scale when known (the layer reports it).
    private func placement(for pixels: CGSize, scale: Double? = nil) -> CGRect {
        let activeScale = scale ?? (page.viewportOverrideScale > 0 ? page.viewportOverrideScale : pixelScale)
        var size = CGSize(width: pixels.width / activeScale, height: pixels.height / activeScale)
        if container.width > 0, container.height > 0, size.width > container.width + 1 || size.height > container.height + 1,
           (!personMayAct || page.viewportOverrideWidth > 0) {
            let ratio = min(container.width / size.width, container.height / size.height)
            size = CGSize(width: size.width * ratio, height: size.height * ratio)
        }
        return CGRect(origin: .zero, size: size)
    }

    /// The viewer changed size. The page follows at once, latest size wins: at most every 33 ms
    /// for video (each size is a new keyframe), every 8 ms for the layer. Until its next frame
    /// the current one stays where it is.
    func containerChanged(_ size: CGSize, scale: Double) {
        guard size.width > 0, size.height > 0 else { return }
        let previous = container
        let nextScale = max(1, scale)
        let scaleChanged = nextScale != pixelScale
        if size != container || scaleChanged {
            mismatchRetryCount = 0
        }
        container = size
        pixelScale = nextScale
        if (!personMayAct || scaleChanged), videoSize.width > 0, videoSize.height > 0 {
            place(videoSize)
        }
        let isLargeJump = previous.width > 0 && previous.height > 0
            && (abs(size.width - previous.width) >= 120 || abs(size.height - previous.height) >= 120)
        fit(to: size, scale: pixelScale, immediate: hostLayer != nil && personMayAct && isLargeJump)
    }

    /// The page takes the viewer's size, like a browser window; throttled to 200 ms while an agent holds it
    /// (the host defers mid-batch resizes until the active action batch finishes).
    public func fit(to size: CGSize, scale: Double, immediate: Bool = false) {
        guard size.width > 0, size.height > 0 else { return }
        wantedFit = .with {
            $0.surfaceID = surfaceID
            $0.width = UInt32(min(3840, max(320, size.width.rounded())))
            $0.height = UInt32(min(2400, max(240, size.height.rounded())))
            $0.scale = min(max(scale, 1), 3)
        }
        if immediate {
            immediateFit = true
        }
        sendFit()
    }

    private func sendFit() {
        // Layout can precede the first watch update. Wait for the first watch update
        // before sending configures, and preserve explicit viewport overrides.
        guard !fitting, wantedFit != nil, mayFit else { return }
        guard wantedFit != fitted else {
            wantedFit = nil
            immediateFit = false
            return
        }
        let bypassThrottle = immediateFit
        immediateFit = false
        let interval: Duration = personMayAct ? (hostLayer != nil ? .milliseconds(8) : .milliseconds(33)) : .milliseconds(200)
        let wait: Duration = bypassThrottle ? .zero : (lastFit + interval - ContinuousClock.now)
        let generation = fitGeneration
        fitting = true
        fitTask = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard let self, !Task.isCancelled, self.fitGeneration == generation else { return }
            defer {
                if self.fitGeneration == generation {
                    self.fitTask = nil
                    self.fitting = false
                    self.sendFit()
                }
            }
            // Both the viewport and override state can change during the wait.
            guard self.mayFit, let request = self.wantedFit else { return }
            self.wantedFit = nil
            guard request != self.fitted else { return }
            self.lastFit = .now
            let succeeded = (try? await self.client.call(.surfaceConfigure, request, as: VPEmpty.self)) != nil
            guard !Task.isCancelled, self.fitGeneration == generation else { return }
            if succeeded {
                self.fitted = request
            }
        }
    }

    private func apply(_ update: VPSurfaceOverlay) {
        guard update.epoch >= overlay.epoch else { return }
        let couldActBefore = personMayAct
        overlay = update
        // Control changes arrive even when a static page has no new frames.
        if !couldActBefore, personMayAct, container.width > 0, container.height > 0 {
            fit(to: container, scale: pixelScale)
        } else {
            sendFit()
        }
        switch update.update {
        case let .cursor(point)?:
            agentCursor = point
            caption = update.hasCaption ? update.caption : nil
            if point.moveSeq > 0 {
                let seq = point.moveSeq
                let delayMs = min(150, Int((SurfaceOverlayView.travel(point, container) * 600).rounded()))
                let sid = surfaceID
                let client = client
                Task.detached {
                    if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
                    _ = try? await client.call(.surfaceCursorAck, VPSurfaceCursorAckRequest.with {
                        $0.surfaceID = sid
                        $0.moveSeq = seq
                    }, as: VPEmpty.self)
                }
            }
        case let .pulse(point)?:
            pulses += 1
            pulse = (point, pulses)
        default:
            if update.controller != .agent { agentCursor = nil; caption = nil }
        }
    }

    private var mayFit: Bool { page.viewportOverrideWidth == 0 && !page.surfaceID.isEmpty }

    /// Whether a person's input takes effect now (§5.5): not while an agent holds the space.
    public var personMayAct: Bool {
        if overlay.controller != .unspecified, overlay.epoch >= space.epoch { return overlay.controller != .agent }
        return space.controller != .agent
    }

    /// Whether this surface is currently recording video.
    public var isRecording: Bool {
        page.recording || overlay.recording
    }

    /// Wall-clock start timestamp (ms since 1970) of the active recording, if any.
    public var recordingStartedAtMs: Int64 {
        if page.recording, page.recordingStartedAtMs > 0 { return page.recordingStartedAtMs }
        if overlay.recording, overlay.recordingStartedAtMs > 0 { return overlay.recordingStartedAtMs }
        return 0
    }

    /// A viewer point as 0–1 page coordinates; nil outside the picture.
    public func normalized(_ point: CGPoint) -> CGPoint? {
        let rect = displayRect
        guard rect.width > 0, rect.height > 0, rect.insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        return clampedNormalized(point)
    }

    public func clampedNormalized(_ point: CGPoint) -> CGPoint? {
        let rect = displayRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        return CGPoint(x: min(max((point.x - rect.minX) / rect.width, 0), 1), y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    public func send(_ event: VPSurfaceInputEvent) {
        guard personMayAct, inputSID != nil else { return }
        // Consecutive pointer moves collapse into one per frame (§10.9).
        if case .pointer(let pointer)? = event.kind, pointer.phase == .move {
            if case .pointer(let last)? = pending.last?.kind, last.phase == .move {
                pending[pending.count - 1] = event
            } else {
                pending.append(event)
            }
            if flushTask == nil {
                flushTask = Task { @MainActor [weak self] in
                    await Task.yield()
                    self?.flushPendingInput()
                }
            }
            return
        }
        flushTask?.cancel()
        flushTask = nil
        pending.append(event)
        flushPendingInput()
    }

    private func flushPendingInput() {
        flushTask = nil
        guard !pending.isEmpty, personMayAct, let inputSID else {
            pending = []
            return
        }
        let batch = VPSurfaceInputBatch.with { $0.events = pending }
        pending = []
        client.send(input: inputSID, batch)
    }
}

/// The video with the overlay on top. The overlay never enters the video or the page (BRW-11, BRW-18).
public struct SurfaceViewer: View {
    let session: SurfaceSession
    let agentName: String
    public let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var reconnectAttempts = 0

    public init(session: SurfaceSession, agentName: String, active: Bool = true) {
        self.session = session
        self.agentName = agentName
        self.active = active
    }

    public var body: some View {
        // BRW-03: only the panel sizes the viewport. GeometryReader prevents the
        // overlay's sized frame from setting a minimum layout size on the host view.
        SurfaceVideo(session: session, active: active)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                if active, size.width > 0, size.height > 0 {
                    session.containerChanged(size, scale: displayScale)
                }
            }
            .overlay(alignment: .topLeading) {
                if active {
                    GeometryReader { _ in
                        ZStack(alignment: .topLeading) {
                            if let mirrored = session.mirroredFrame {
                                Image(decorative: mirrored, scale: 1).resizable()
                                    .frame(width: session.displayRect.width, height: session.displayRect.height)
                            }
                            SurfaceOverlayView(session: session, agentName: agentName, reduceMotion: reduceMotion)
                                .frame(width: session.displayRect.width, height: session.displayRect.height)
                                .offset(x: session.displayRect.minX, y: session.displayRect.minY)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .clipped()
            .onAppear {
                if active { session.start() }
            }
            .onChange(of: session.receivedEventsCount) { _, _ in
                if reconnectAttempts != 0 { reconnectAttempts = 0 }
            }
            .onChange(of: active) { _, nowActive in
                reconnectAttempts = 0
                if nowActive {
                    session.start()
                } else {
                    session.stop()
                }
            }
            .task(id: "\(active)-\(session.ended)-\(reconnectAttempts)") {
                guard active, session.ended, reconnectAttempts < 3 else { return }
                let delaysMs = [250, 1000, 2500]
                let delay = delaysMs[min(reconnectAttempts, delaysMs.count - 1)]
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, active, session.ended else { return }
                reconnectAttempts += 1
                session.start()
            }
            .onDisappear { session.stop() }
    }

    static func fit(_ size: CGSize, in container: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, container.width > 0, container.height > 0 else { return CGRect(origin: .zero, size: container) }
        let scale = min(container.width / size.width, container.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (container.width - fitted.width) / 2, y: (container.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
    }
}

/// Edge glow, agent cursor with its caption, click pulse, and recording HUD (design §5.2.3, §5.2.4).
struct SurfaceOverlayView: View {
    let session: SurfaceSession
    let agentName: String
    let reduceMotion: Bool

    var agentControls: Bool { session.overlay.controller == .agent }
    var isActing: Bool { session.overlay.phase == .acting }
    var humanControls: Bool { session.overlay.controller == .human && session.overlay.hold != .implicit }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .strokeBorder(VeilTheme.secondaryText.opacity(humanControls ? 0.6 : 0), lineWidth: 1.5)
                    .animation(.easeInOut(duration: 0.4), value: session.overlay.controller)
                if session.isRecording && !agentControls {
                    Rectangle()
                        .strokeBorder(VeilTheme.danger.opacity(0.5), lineWidth: 1.5)
                        .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                }
                // The flowing aura is a Core Animation layer (LayerAnimations.swift), present while the agent holds the page.
                if agentControls {
                    AgentEdgeGlow(animated: !reduceMotion, acting: isActing)
                        .transition(.opacity.animation(.easeInOut(duration: 0.35)))
                }
                if let pulse = session.pulse, agentControls {
                    AgentActionPulse(triggerID: pulse.id, reduceMotion: reduceMotion)
                        .frame(width: 76, height: 76)
                        .position(x: CGFloat(pulse.point.x) * proxy.size.width, y: CGFloat(pulse.point.y) * proxy.size.height)
                }
                if agentControls, let cursor = session.agentCursor {
                    let point = CGPoint(x: CGFloat(cursor.x) * proxy.size.width, y: CGFloat(cursor.y) * proxy.size.height)
                    let flipCaption = proxy.size.width > 220 && point.x > proxy.size.width - 155
                    AgentCursor(
                        caption: captionText(cursor),
                        agentName: agentName,
                        acting: isActing,
                        captionOnLeading: flipCaption,
                        reduceMotion: reduceMotion
                    )
                    .offset(x: flipCaption ? max(6, point.x - 140) : max(2, point.x - 3), y: max(2, point.y - 2))
                    .animation(reduceMotion ? nil : .easeOut(duration: Self.travel(cursor, proxy.size)), value: point)
                }
                if session.isRecording {
                    BrowserRecordingBadge(startedAtMs: session.recordingStartedAtMs)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(10)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing))
                        )
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: session.isRecording)
        }
    }

    /// clamp(120 + 0.4 × distance, 120, 480) ms (§5.2.4).
    static func travel(_ cursor: VPOverlayPoint, _ size: CGSize) -> Double {
        let distance = Double(hypot(CGFloat(cursor.x) * size.width, CGFloat(cursor.y) * size.height)) * 0.25
        return min(max(120 + 0.4 * distance, 120), 480) / 1000
    }

    /// Agent-authored captions are untrusted: one plain line, at most 40 characters (§5.2.2).
    func captionText(_ cursor: VPOverlayPoint) -> String {
        if let caption = session.caption?.text, !caption.isEmpty {
            let line = caption.replacingOccurrences(of: "\n", with: " ")
            return line.count > 40 ? String(line.prefix(39)) + "…" : line
        }
        return VeilLabels.overlayAction(cursor.kind)
    }
}

struct AgentCursor: View {
    let caption: String
    let agentName: String
    var acting: Bool = false
    var captionOnLeading: Bool = false
    var reduceMotion: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            if captionOnLeading {
                captionPill
                    .offset(y: 8)
                pointerGlyph
            } else {
                pointerGlyph
                captionPill
                    .offset(y: 10)
            }
        }
        .fixedSize()
        .help(Text(verbatim: agentName))
    }

    private var pointerGlyph: some View {
        ZStack {
            Image(systemName: "cursorarrow")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(.white.opacity(0.92))
            Image(systemName: "cursorarrow")
                .font(.system(size: 17.5, weight: .semibold))
                .foregroundStyle(VeilTheme.accent)
        }
        .shadow(color: VeilTheme.badge.opacity(0.45), radius: 4, y: 1)
        .shadow(color: .black.opacity(0.28), radius: 1.5, y: 1)
    }

    private var captionPill: some View {
        HStack(spacing: 5) {
            AgentActivityPulseDot(size: 8, animated: !reduceMotion)
            Text(verbatim: caption)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .modifier(LiveShimmer(active: acting && !reduceMotion, tint: Color.white.opacity(0.5)))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(
            LinearGradient(
                colors: [VeilTheme.accent, VeilTheme.badge],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
    }
}

/// Floating recording indicator pill showing a pulsing red dot, localized status,
/// and live `MM:SS` duration timer.
public struct BrowserRecordingBadge: View {
    public let startedAtMs: Int64
    public var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(startedAtMs: Int64, compact: Bool = false) {
        self.startedAtMs = startedAtMs
        self.compact = compact
    }

    public var body: some View {
        let anchor = startedAtMs > 0 ? Date(timeIntervalSince1970: Double(startedAtMs) / 1000) : .now
        HStack(spacing: compact ? 5 : 6) {
            RecordingPulseDot(size: compact ? 9 : 11, animated: !reduceMotion)
            if !compact {
                Text("overlay.recording", bundle: .module)
                    .font(.system(size: 11, weight: .semibold))
            }
            TimelineView(.periodic(from: anchor, by: 1)) { context in
                let clock = VeilLabels.recordingClock(startedAtMs: startedAtMs, now: context.date)
                Text(verbatim: clock)
                    .font(.system(size: compact ? 11 : 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, compact ? 7 : 9)
        .padding(.vertical, compact ? 3 : 4.5)
        .background(Color.black.opacity(0.76), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(VeilTheme.danger.opacity(0.6), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
        .accessibilityElement(children: .combine)
    }
}

/// Images of decoded frames for Debug snapshots (`-VeilSnapshot`).
enum DebugFrameMirror {
    static var enabled: Bool {
        #if DEBUG
        UserDefaults.standard.string(forKey: "VeilSnapshot") != nil
        #else
        false
        #endif
    }

    static func image(_ buffer: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvImageBuffer: buffer)
        return CIContext().createCGImage(image, from: image.extent)
    }
}
