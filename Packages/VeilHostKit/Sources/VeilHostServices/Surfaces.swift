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
}

/// The VP calls of one feature, with exactly the host services they use.
struct SurfaceRoutes {
    let browser: BrowserService?
    let processor: CommandProcessor

    init(_ host: HostContext) {
        browser = host.browser
        processor = host.processor
    }

    func browserService() throws -> BrowserService {
        guard let browser, browser.isAvailable else { throw DomainError("browser.not_installed") }
        return browser
    }

    /// Routes for surfaceAdopt, surfaceClose, surfaceConfigure, surfaceControl, surfaceCursorAck, surfaceDevToolsWindow, surfaceDiagnostics, surfaceDialog, surfaceFind, surfaceInspectPoint, surfaceList, surfaceNavigate, surfaceOpen, surfacePrewarm, surfaceProfileDelete, surfaceSnapshot.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.surfaceList) { host, request, call in try await Self(host).handleSurfaceList(request, call) }
        routes.on(.surfacePrewarm) { host, request, call in try await Self(host).handleSurfacePrewarm(request, call) }
        routes.on(.surfaceOpen) { host, request, call in try await Self(host).handleSurfaceOpen(request, call) }
        routes.on(.surfaceClose) { host, request, call in try await Self(host).handleSurfaceClose(request, call) }
        routes.on(.surfaceNavigate) { host, request, call in try await Self(host).handleSurfaceNavigate(request, call) }
        routes.on(.surfaceControl) { host, request, call in try await Self(host).handleSurfaceControl(request, call) }
        routes.on(.surfaceAdopt) { host, request, call in try await Self(host).handleSurfaceAdopt(request, call) }
        routes.on(.surfaceDialog) { host, request, call in try await Self(host).handleSurfaceDialog(request, call) }
        routes.on(.surfaceConfigure) { host, request, call in try await Self(host).handleSurfaceConfigure(request, call) }
        routes.on(.surfaceFind) { host, request, call in try await Self(host).handleSurfaceFind(request, call) }
        routes.on(.surfaceProfileDelete) { host, request, call in try await Self(host).handleSurfaceProfileDelete(request, call) }
        routes.on(.surfaceSnapshot) { host, request, call in try await Self(host).handleSurfaceSnapshot(request, call) }
        routes.on(.surfaceCursorAck) { host, request, call in try await Self(host).handleSurfaceCursorAck(request, call) }
        routes.on(.surfaceInspectPoint) { host, request, call in try await Self(host).handleSurfaceInspectPoint(request, call) }
        routes.on(.surfaceDiagnostics) { host, request, call in try await Self(host).handleSurfaceDiagnostics(request, call) }
        routes.on(.surfaceDevToolsWindow) { host, request, call in try await Self(host).handleSurfaceDevToolsWindow(request, call) }
    }

    func handleSurfaceList(_ request: VPSurfaceListRequest, _ call: CallContext) async throws -> VPSurfaceListResponse {
        let filter: ThreadID? = request.threadID.isEmpty ? nil : try HostContext.threadID(request.threadID)
        let (spaces, pages) = await processor.read { state in (Array(state.browserSpaces.values), Array(state.browserPages.values.filter { $0.status == .open })) }
        let available = browser?.isAvailable ?? false
        return VPSurfaceListResponse.with {
            $0.kernelAvailable = available
            if !available { $0.kernelError = VPVeilError(code: "browser.not_installed") }
            $0.spaces = spaces.filter { filter == nil || $0.threadID == filter }.sorted { $0.threadID < $1.threadID }.map { space in
                BrowserMap.space(space, pages: pages.filter { $0.threadID == space.threadID }, live: browser)
            }
            if filter == nil { $0.userPages = pages.filter { $0.threadID == nil }.map { BrowserMap.page($0, live: browser?.liveState($0.id)) } }
            $0.profiles = browser?.settingsStore.listProfiles() ?? ["default"]
        }
    }

    func handleSurfacePrewarm(_ _: VPEmpty, _ call: CallContext) async throws -> VPEmpty {
        try browserService().prewarm()
        return VPEmpty()
    }

    func handleSurfaceOpen(_ request: VPSurfaceOpenRequest, _ call: CallContext) async throws -> VPSurfaceOpenResponse {
        let thread: ThreadID? = request.threadID.isEmpty ? nil : try HostContext.threadID(request.threadID)
        if !request.profile.isEmpty, request.profile != "default",
           BrowserSettingsStore.sanitizeProfile(request.profile) == nil {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "profile"])
        }
        let surface = try await browserService().openForPerson(
            thread: thread,
            url: request.url,
            incognito: request.incognito,
            profile: request.profile.isEmpty ? nil : request.profile,
            width: request.width == 0 ? nil : Int(request.width),
            height: request.height == 0 ? nil : Int(request.height),
            scale: request.scale == 0 ? nil : request.scale
        )
        return VPSurfaceOpenResponse.with { $0.surfaceID = surface.rawValue }
    }

    func handleSurfaceClose(_ request: VPSurfaceCloseRequest, _ call: CallContext) async throws -> VPEmpty {
        try await browserService().closeForPerson(try HostContext.surfaceID(request.surfaceID))
        return VPEmpty()
    }

    func handleSurfaceNavigate(_ request: VPSurfaceNavigateRequest, _ call: CallContext) async throws -> VPEmpty {
        let action = switch request.action {
        case .back: "back"
        case .forward: "forward"
        case .reload: "reload"
        case .stop: "stop"
        default: "url"
        }
        try await browserService().navigateForPerson(try HostContext.surfaceID(request.surfaceID), action: action, url: request.url)
        return VPEmpty()
    }

    func handleSurfaceControl(_ request: VPSurfaceControlRequest, _ call: CallContext) async throws -> VPEmpty {
        let action = switch request.action {
        case .takeover: "takeover"
        case .return: "return"
        case .end: "end"
        default: throw DomainError(VPErrorCode.invalidArgument, ["field": "action"])
        }
        try await browserService().control(thread: try HostContext.threadID(request.threadID), action: action,
                                           activePage: request.surfaceID.isEmpty ? nil : try HostContext.surfaceID(request.surfaceID))
        return VPEmpty()
    }

    func handleSurfaceAdopt(_ request: VPSurfaceAdoptRequest, _ call: CallContext) async throws -> VPEmpty {
        try await browserService().adopt(try HostContext.surfaceID(request.surfaceID), thread: try HostContext.threadID(request.threadID))
        return VPEmpty()
    }

    func handleSurfaceDialog(_ request: VPSurfaceDialogRequest, _ call: CallContext) async throws -> VPEmpty {
        try await browserService().answerDialog(try HostContext.surfaceID(request.surfaceID), id: Int(request.dialogID), accept: request.accept, text: request.text)
        return VPEmpty()
    }

    func handleSurfaceConfigure(_ request: VPSurfaceConfigureRequest, _ call: CallContext) async throws -> VPEmpty {
        let zoom: Double? = (request.hasZoom_p || request.zoom != 0) ? request.zoom : nil
        let scheme: String? = switch request.colorScheme {
        case "light", "dark": request.colorScheme
        case "auto", "system": ""
        default: nil
        }
        let emulation = BrowserService.EmulationOptions(
            colorScheme: scheme,
            touchEmulation: request.hasTouchEmulation_p ? request.touchEmulation : nil,
            timezoneID: request.timezoneID.isEmpty ? nil : request.timezoneID,
            locale: request.locale.isEmpty ? nil : request.locale,
            reducedMotion: request.hasReducedMotion_p ? request.reducedMotion : nil
        )
        try await browserService().configure(
            try HostContext.surfaceID(request.surfaceID),
            width: request.width == 0 ? nil : Int(request.width),
            height: request.height == 0 ? nil : Int(request.height),
            scale: request.scale == 0 ? nil : request.scale,
            zoom: zoom,
            emulation: emulation.isEmpty ? nil : emulation
        )
        return VPEmpty()
    }

    func handleSurfaceFind(_ request: VPSurfaceFindRequest, _ call: CallContext) async throws -> VPEmpty {
        try await browserService().find(
            try HostContext.surfaceID(request.surfaceID),
            query: request.query,
            forward: request.forward,
            matchCase: request.matchCase,
            findNext: request.findNext,
            stop: request.stop
        )
        return VPEmpty()
    }

    func handleSurfaceProfileDelete(_ request: VPSurfaceProfileDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        try await browserService().deleteProfile(request.profile)
        return VPEmpty()
    }

    func handleSurfaceSnapshot(_ request: VPSurfaceSnapshotRequest, _ call: CallContext) async throws -> VPSurfaceSnapshotResponse {
        let png = try await browserService().screenshotForPerson(try HostContext.surfaceID(request.surfaceID))
        return VPSurfaceSnapshotResponse.with { $0.png = png }
    }

    func handleSurfaceCursorAck(_ request: VPSurfaceCursorAckRequest, _ call: CallContext) async throws -> VPEmpty {
        try browserService().ackCursorArrival(try HostContext.surfaceID(request.surfaceID), moveSeq: request.moveSeq)
        return VPEmpty()
    }

    func handleSurfaceInspectPoint(_ request: VPSurfaceInspectPointRequest, _ call: CallContext) async throws -> VPSurfaceInspectPointResponse {
        let inspected = try await browserService().inspectPointForPerson(
            try HostContext.surfaceID(request.surfaceID),
            normalizedX: Double(request.x),
            normalizedY: Double(request.y),
            includeCrop: request.includeCrop
        )
        return VPSurfaceInspectPointResponse.with {
            $0.role = inspected.role
            $0.name = inspected.name
            $0.tagName = inspected.tagName
            $0.selector = inspected.selector
            $0.sourceLocation = inspected.sourceLocation ?? ""
            $0.candidates = inspected.candidates
            $0.visibleText = inspected.visibleText
            $0.imageURL = inspected.imageURL
            if let crop = inspected.cropPNG { $0.cropPng = crop }
            $0.boxX = Float(inspected.boxX)
            $0.boxY = Float(inspected.boxY)
            $0.boxWidth = Float(inspected.boxWidth)
            $0.boxHeight = Float(inspected.boxHeight)
        }
    }

    func handleSurfaceDiagnostics(_ request: VPSurfaceDiagnosticsRequest, _ call: CallContext) async throws -> VPSurfaceDiagnosticsResponse {
        let result = try await browserService().diagnosticsForPerson(
            try HostContext.surfaceID(request.surfaceID),
            kind: request.kind,
            sinceSeq: Int(request.sinceSeq),
            enableCapture: request.enableCapture
        )
        return VPSurfaceDiagnosticsResponse.with {
            $0.consoleCaptureEnabled = result.consoleCaptureEnabled
            $0.entries = result.entries.map { entry in
                .with {
                    $0.seq = UInt32(max(0, entry.seq))
                    $0.kind = entry.kind.rawValue
                    $0.level = entry.level
                    $0.text = entry.text
                    $0.method = entry.method ?? ""
                    $0.url = entry.url ?? ""
                    $0.status = Int32(entry.status ?? 0)
                    $0.timestampMs = entry.timestampMs
                }
            }
        }
    }

    func handleSurfaceDevToolsWindow(_ request: VPSurfaceDevToolsWindowRequest, _ call: CallContext) async throws -> VPEmpty {
        try await browserService().setDevToolsWindow(try HostContext.surfaceID(request.surfaceID), open: request.open)
        return VPEmpty()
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
            $0.incognito = record.incognito
            $0.profile = record.incognito ? "" : (record.profile ?? "default")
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
            case let .human(hold):
                $0.controller = .human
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
            case let .human(hold):
                $0.controller = .human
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

    init(host: HostContext) {
        self.host = host
        let (stream, continuation) = AsyncStream<(SurfaceID, Data)>.makeStream()
        queue = continuation
        // One consumer keeps a person's input in order (§10.9).
        Task.detached { [weak host] in
            for await (surface, payload) in stream {
                guard let host, let batch = try? VPSurfaceInputBatch(serializedBytes: payload) else { continue }
                await host.browser?.input(surface, batch.events.compactMap(BrowserMap.input))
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
    func watch(transport: any FrameTransport, sid: UInt64, payload: Data, send: @escaping StreamSender) async throws {
        let host = self.host
        let request = try VPSurfaceWatchRequest(serializedBytes: payload)
        let surface = try HostContext.surfaceID(request.surfaceID)
        let browser = try host.browserService()
        let events = try await browser.watch(surface, layer: request.layer)
        let watchID = host.openWatch(surface: surface)
        watches.withLock { $0[sid] = surface }
        var seq: UInt64 = 0
        defer {
            _ = watches.withLock { $0.removeValue(forKey: sid) }
            let remaining = host.remainingWatches(closing: watchID)
            Task.detached {
                let (thread, others) = await host.processor.read { state -> (ThreadID?, Bool) in
                    let thread = state.browserPages[surface]?.threadID
                    let others = remaining.contains { watched in
                        watched == surface || (thread != nil && state.browserPages[watched]?.threadID == thread)
                    }
                    return (thread, others)
                }
                if let thread, !others { await browser.viewerGone(thread: thread) }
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
