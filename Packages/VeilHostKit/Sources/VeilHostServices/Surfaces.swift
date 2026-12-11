import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilSurfaces
import VeilTransport

/// VP for live surfaces (§11.3; browser design §7.2.13): calls, the watch
/// media stream and the ordered input stream. Only codes and page- or
/// agent-authored text cross the wire.
extension HostContext {
    func browserService() throws -> BrowserService {
        guard let browser, browser.isAvailable else { throw DomainError("browser.not_installed") }
        return browser
    }

    static func surfaceID(_ raw: String) throws -> SurfaceID {
        guard let id = SurfaceID(validating: raw) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "surface_id"]) }
        return id
    }

    static func threadID(_ raw: String) throws -> ThreadID {
        guard let id = ThreadID(validating: raw) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"]) }
        return id
    }

    func surfaceCall(_ op: VPOperation, payload: Data, origin: Origin) async throws -> [UInt8] {
        let device = origin.device
        switch op {
        case .surfaceList:
            let request = try VPSurfaceListRequest(serializedBytes: payload)
            let filter: ThreadID? = request.threadID.isEmpty ? nil : try Self.threadID(request.threadID)
            let (spaces, pages) = await processor.read { state in (Array(state.browserSpaces.values), Array(state.browserPages.values.filter { $0.status == .open })) }
            let available = browser?.isAvailable ?? false
            return try VPSurfaceListResponse.with {
                $0.kernelAvailable = available
                if !available { $0.kernelError = VPVeilError(code: "browser.not_installed") }
                $0.spaces = spaces.filter { filter == nil || $0.threadID == filter }.sorted { $0.threadID < $1.threadID }.map { space in
                    BrowserMap.space(space, pages: pages.filter { $0.threadID == space.threadID }, live: browser)
                }
                if filter == nil { $0.userPages = pages.filter { $0.threadID == nil }.map { BrowserMap.page($0, live: browser?.liveState($0.id)) } }
            }.serializedBytes()
        case .surfacePrewarm:
            try browserService().prewarm()
        case .surfaceOpen:
            let request = try VPSurfaceOpenRequest(serializedBytes: payload)
            let thread: ThreadID? = request.threadID.isEmpty ? nil : try Self.threadID(request.threadID)
            let surface = try await browserService().openForPerson(
                thread: thread,
                url: request.url,
                width: request.width == 0 ? nil : Int(request.width),
                height: request.height == 0 ? nil : Int(request.height),
                scale: request.scale == 0 ? nil : request.scale
            )
            return try VPSurfaceOpenResponse.with { $0.surfaceID = surface.rawValue }.serializedBytes()
        case .surfaceClose:
            try await browserService().closeForPerson(try Self.surfaceID(VPSurfaceCloseRequest(serializedBytes: payload).surfaceID))
        case .surfaceNavigate:
            let request = try VPSurfaceNavigateRequest(serializedBytes: payload)
            let action = switch request.action {
            case .back: "back"
            case .forward: "forward"
            case .reload: "reload"
            case .stop: "stop"
            default: "url"
            }
            try await browserService().navigateForPerson(try Self.surfaceID(request.surfaceID), action: action, url: request.url, device: device)
        case .surfaceControl:
            let request = try VPSurfaceControlRequest(serializedBytes: payload)
            let action = switch request.action {
            case .takeover: "takeover"
            case .return: "return"
            case .end: "end"
            default: throw DomainError(VPErrorCode.invalidArgument, ["field": "action"])
            }
            try await browserService().control(thread: try Self.threadID(request.threadID), action: action,
                                               activePage: request.surfaceID.isEmpty ? nil : try Self.surfaceID(request.surfaceID), device: device)
        case .surfaceAdopt:
            let request = try VPSurfaceAdoptRequest(serializedBytes: payload)
            try await browserService().adopt(try Self.surfaceID(request.surfaceID), thread: try Self.threadID(request.threadID))
        case .surfaceDialog:
            let request = try VPSurfaceDialogRequest(serializedBytes: payload)
            try await browserService().answerDialog(try Self.surfaceID(request.surfaceID), id: Int(request.dialogID), accept: request.accept, text: request.text)
        case .surfaceConfigure:
            let request = try VPSurfaceConfigureRequest(serializedBytes: payload)
            try await browserService().configure(try Self.surfaceID(request.surfaceID), width: request.width == 0 ? nil : Int(request.width),
                                                 height: request.height == 0 ? nil : Int(request.height), scale: request.scale == 0 ? nil : request.scale,
                                                 zoom: request.zoom == 0 ? nil : request.zoom)
        case .surfaceSnapshot:
            let png = try await browserService().screenshotForPerson(try Self.surfaceID(VPSurfaceSnapshotRequest(serializedBytes: payload).surfaceID))
            return try VPSurfaceSnapshotResponse.with { $0.png = png }.serializedBytes()
        case .surfaceCursorAck:
            let request = try VPSurfaceCursorAckRequest(serializedBytes: payload)
            try browserService().ackCursorArrival(try Self.surfaceID(request.surfaceID), moveSeq: request.moveSeq)
        case .surfaceInspectPoint:
            let request = try VPSurfaceInspectPointRequest(serializedBytes: payload)
            let inspected = try await browserService().inspectPointForPerson(
                try Self.surfaceID(request.surfaceID),
                normalizedX: Double(request.x),
                normalizedY: Double(request.y),
                includeCrop: request.includeCrop
            )
            return try VPSurfaceInspectPointResponse.with {
                $0.role = inspected.role
                $0.name = inspected.name
                $0.tagName = inspected.tagName
                $0.selector = inspected.selector
                $0.candidates = inspected.candidates
                $0.visibleText = inspected.visibleText
                $0.imageURL = inspected.imageURL
                if let crop = inspected.cropPNG { $0.cropPng = crop }
                $0.boxX = Float(inspected.boxX)
                $0.boxY = Float(inspected.boxY)
                $0.boxWidth = Float(inspected.boxWidth)
                $0.boxHeight = Float(inspected.boxHeight)
            }.serializedBytes()
        default:
            throw DomainError(VPErrorCode.protocolWrongShape, ["op": op.rawValue])
        }
        return try VPEmpty().serializedBytes()
    }
}

enum BrowserMap {
    static func page(_ record: BrowserPageRecord, live: PageLiveState?, override: (width: Int, height: Int, scale: Double)? = nil) -> VPBrowserPage {
        .with {
            $0.surfaceID = record.id.rawValue
            $0.threadID = record.threadID?.rawValue ?? ""
            $0.label = record.label ?? ""
            $0.origin = record.origin == .agent ? .agent : .user
            $0.url = live?.url.isEmpty == false ? live!.url : record.url
            $0.title = live?.title.isEmpty == false ? live!.title : record.title
            $0.loading = live?.loading ?? false
            $0.canGoBack = live?.canGoBack ?? false
            $0.canGoForward = live?.canGoForward ?? false
            $0.recording = live?.recording ?? false
            $0.recordingStartedAtMs = live?.recordingStartedAtMs ?? 0
            $0.lifecycleMark = record.lifecycleMark?.rawValue ?? ""
            if let override {
                $0.viewportOverrideWidth = UInt32(override.width)
                $0.viewportOverrideHeight = UInt32(override.height)
                $0.viewportOverrideScale = override.scale
            }
            if let dialog = live?.dialog {
                $0.dialog = .with {
                    $0.id = Int32(dialog.id)
                    $0.type = dialog.type
                    $0.message = dialog.message
                    $0.defaultPrompt = dialog.defaultPrompt
                }
            }
        }
    }

    static func space(_ space: BrowserSpaceRecord, pages: [BrowserPageRecord], live: BrowserService?) -> VPBrowserSpace {
        let present = live?.presentState(for: space.threadID)
        return .with {
            $0.threadID = space.threadID.rawValue
            switch space.controller {
            case .none: $0.controller = .none
            case .agent: $0.controller = .agent
            case let .human(device, hold):
                $0.controller = .human
                $0.deviceID = device?.rawValue ?? ""
                $0.hold = Self.hold(hold)
            }
            $0.epoch = space.epoch
            $0.sinceMs = Int64(space.since.timeIntervalSince1970 * 1000)
            $0.ended = space.lifecycle == .ended
            $0.endedBy = space.endedBy ?? ""
            $0.waitingHandback = space.waitingHandback
            $0.handoffRequestID = space.handoffRequestID?.rawValue ?? ""
            $0.pages = pages.sorted { ($0.label?.count ?? 0, $0.label ?? "") < ($1.label?.count ?? 0, $1.label ?? "") }
                .map { page($0, live: live?.liveState($0.id), override: live?.viewportOverride(for: $0.id)) }
            if let present {
                $0.presentRequested = present.visible
                $0.presentSeq = present.seq
                $0.presentSurfaceID = present.surfaceID?.rawValue ?? ""
            }
        }
    }

    static func hold(_ hold: BrowserHold) -> VPBrowserHold {
        switch hold {
        case .implicit: .implicit
        case .takeover: .takeover
        case .handoff: .handoff
        }
    }

    static func overlay(_ state: OverlayState) -> VPSurfaceOverlay {
        .with {
            $0.epoch = state.epoch
            switch state.controller {
            case .none: $0.controller = .none
            case let .agent(thread):
                $0.controller = .agent
                $0.agentRef = thread.rawValue
            case let .human(device, hold):
                $0.controller = .human
                $0.deviceRef = device?.rawValue ?? ""
                $0.hold = Self.hold(hold)
            }
            $0.phase = state.ended ? .ended : (state.controller.isExplicitHuman ? .waitingHuman : (state.acting ? .acting : .idle))
            $0.recording = state.recording
            $0.recordingStartedAtMs = state.recordingStartedAtMs
            switch state.cue {
            case let .cursor(x, y, kind, label, moveSeq)?:
                $0.cursor = .with {
                    $0.x = Float(x)
                    $0.y = Float(y)
                    $0.kind = kind
                    $0.moveSeq = moveSeq
                }
                $0.moveSeq = moveSeq
                if let label { $0.caption = .with { $0.kind = kind; $0.text = String(label.prefix(60)) } }
            case let .pulse(x, y, kind)?:
                $0.pulse = .with {
                    $0.x = Float(x)
                    $0.y = Float(y)
                    $0.kind = kind
                }
            case nil:
                break
            }
        }
    }

    static func input(_ event: VPSurfaceInputEvent) -> HumanInput? {
        switch event.kind {
        case let .pointer(pointer)?:
            let phase: HumanInput.Phase = switch pointer.phase {
            case .down: .down
            case .up: .up
            case .leave: .leave
            default: .move
            }
            return .pointer(phase: phase, x: Double(pointer.x), y: Double(pointer.y), button: Int(pointer.button), clicks: Int(pointer.clicks), modifiers: Int(pointer.modifiers))
        case let .wheel(wheel)?:
            return .wheel(x: Double(wheel.x), y: Double(wheel.y), dx: Double(wheel.dx), dy: Double(wheel.dy), modifiers: Int(wheel.modifiers))
        case let .key(key)?:
            return .key(down: key.phase != .up, key: key.key, code: key.code, nativeKeyCode: Int(key.nativeKeyCode), text: key.text, modifiers: Int(key.modifiers))
        case let .text(text)?:
            return .text(text.text)
        case nil:
            return nil
        }
    }
}

/// Watch streams and input streams of one connection.
final class SurfaceStreams: Sendable {
    private let inputs = OSAllocatedUnfairLock(initialState: [UInt64: (surface: SurfaceID, token: UUID)]())
    private let watches = OSAllocatedUnfairLock(initialState: [UInt64: SurfaceID]())
    private let host: HostContext
    private let queue: AsyncStream<(SurfaceID, Data)>.Continuation

    init(host: HostContext, origin: Origin) {
        self.host = host
        let (stream, continuation) = AsyncStream<(SurfaceID, Data)>.makeStream()
        queue = continuation
        // One consumer keeps a person's input in order (§10.9).
        Task.detached { [weak host] in
            for await (surface, payload) in stream {
                guard let host, let batch = try? VPSurfaceInputBatch(serializedBytes: payload) else { continue }
                await host.browser?.input(surface, batch.events.compactMap(BrowserMap.input), device: origin.device)
            }
        }
    }

    deinit { queue.finish() }

    func received(_ item: VPStreamItem) -> Bool {
        guard let entry = inputs.withLock({ $0[item.sid] }) else { return false }
        queue.yield((entry.surface, item.payload))
        return true
    }

    func reported(_ report: VPMediaReport) {
        guard report.backlog > 0, let surface = watches.withLock({ $0[report.sid] }) else { return }
        host.browser?.requestKeyframe(surface)
    }

    func closeStream(_ sid: UInt64) {
        if let removed = inputs.withLock({ $0.removeValue(forKey: sid) }) {
            host.browser?.setInputStream(removed.surface, token: removed.token, open: false)
        }
        _ = watches.withLock { $0.removeValue(forKey: sid) }
    }

    func closeAll() {
        let removed = inputs.withLock { state -> [(surface: SurfaceID, token: UUID)] in
            defer { state.removeAll() }
            return Array(state.values)
        }
        for entry in removed {
            host.browser?.setInputStream(entry.surface, token: entry.token, open: false)
        }
        watches.withLock { $0.removeAll() }
    }

    /// Registers `surface.input` synchronously when `streamOpen` arrives so
    /// immediately following `streamItem` frames are never dropped before the
    /// detached stream task starts.
    func prepareInput(sid: UInt64, payload: Data) {
        guard let request = try? VPSurfaceInputOpen(serializedBytes: payload),
              let surface = try? HostContext.surfaceID(request.surfaceID) else { return }
        let token = inputs.withLock { state -> UUID in
            if let existing = state[sid], existing.surface == surface { return existing.token }
            let created = UUID()
            state[sid] = (surface, created)
            return created
        }
        host.browser?.setInputStream(surface, token: token, open: true)
    }

    /// `surface.input`: registers the stream and holds it open until the client closes it.
    func input(sid: UInt64, payload: Data) async throws {
        let surface = try HostContext.surfaceID(VPSurfaceInputOpen(serializedBytes: payload).surfaceID)
        let token = inputs.withLock { state -> UUID in
            if let existing = state[sid], existing.surface == surface { return existing.token }
            let created = UUID()
            state[sid] = (surface, created)
            return created
        }
        host.browser?.setInputStream(surface, token: token, open: true)
        defer {
            if let removed = inputs.withLock({ $0.removeValue(forKey: sid) }) {
                host.browser?.setInputStream(removed.surface, token: removed.token, open: false)
            }
        }
        while !Task.isCancelled { try await Task.sleep(for: .seconds(3600)) }
    }

    /// `surface.watch`: video or the layer, overlay metadata and page state until the client stops.
    func watch(transport: any FrameTransport, sid: UInt64, payload: Data, origin: Origin, send: @escaping StreamSender) async throws {
        let host = self.host
        let request = try VPSurfaceWatchRequest(serializedBytes: payload)
        let surface = try HostContext.surfaceID(request.surfaceID)
        let browser = try host.browserService()
        // A layer is only meaningful to a viewer on this Mac.
        let layer = request.layer && origin == .local
        let events = try await browser.watch(surface, layer: layer)
        let watchID = host.openWatch(surface: surface, device: origin.device)
        watches.withLock { $0[sid] = surface }
        var seq: UInt64 = 0
        defer {
            _ = watches.withLock { $0.removeValue(forKey: sid) }
            let remaining = host.remainingWatches(closing: watchID, device: origin.device)
            Task.detached {
                let (thread, others) = await host.processor.read { state -> (ThreadID?, Bool) in
                    let thread = state.browserPages[surface]?.threadID
                    let others = remaining.contains { entry in
                        entry.surface == surface || (thread != nil && state.browserPages[entry.surface]?.threadID == thread)
                    }
                    return (thread, others)
                }
                if let thread, !others { await browser.viewerGone(thread: thread, device: origin.device) }
            }
        }
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case let .video(frame):
                transport.send(.with {
                    $0.mediaFrame = .with {
                        $0.sid = sid
                        $0.ptsUs = frame.ptsMicros
                        $0.flags = UInt32(frame.flags)
                        $0.codec = .h264
                        $0.payload = frame.payload
                    }
                })
            case let .layer(layer):
                let meta = VPSurfaceLayer.with {
                    $0.contextID = layer.context
                    $0.width = UInt32(clamping: layer.width)
                    $0.height = UInt32(clamping: layer.height)
                    $0.scale = layer.scale
                }
                guard let bytes = try? meta.serializedData() else { continue }
                transport.send(.with {
                    $0.mediaMeta = .with {
                        $0.sid = sid
                        $0.ptsUs = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
                        $0.kind = "layer"
                        $0.payload = bytes
                    }
                })
            case let .overlay(state):
                guard let bytes = try? BrowserMap.overlay(state).serializedData() else { continue }
                transport.send(.with {
                    $0.mediaMeta = .with {
                        $0.sid = sid
                        $0.ptsUs = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
                        $0.kind = "overlay"
                        $0.payload = bytes
                    }
                })
            case let .page(live):
                let (record, space, pages) = await host.processor.read { state -> (BrowserPageRecord?, BrowserSpaceRecord?, [BrowserPageRecord]) in
                    let record = state.browserPages[surface]
                    let space = record?.threadID.flatMap { state.browserSpaces[$0] }
                    let pages = state.browserPages.values.filter { $0.threadID != nil && $0.threadID == record?.threadID && $0.status == .open }
                    return (record, space, Array(pages))
                }
                guard let record else { continue }
                seq += 1
                try send(seq, VPSurfaceWatchUpdate.with {
                    $0.page = BrowserMap.page(record, live: live, override: browser.viewportOverride(for: surface))
                    if let space { $0.space = BrowserMap.space(space, pages: pages, live: browser) }
                    $0.cursor = live.cursor
                })
            }
        }
    }
}

extension Origin {
    /// The paired device behind a command, if any.
    var device: DeviceID? { if case let .device(id) = self { id } else { nil } }
}
