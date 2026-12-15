import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// What a thread's settings and project allow in the browser (BRW-07, §10.4).
public struct BrowserThreadContext: Sendable {
    public var projectID: ProjectID?
    public var workspacePath: String?
    public var runtimeMode: RuntimeMode
    public var declaredSites: [String]
    /// Permission name → allowed, from the project's `.veil/project.json`.
    public var declaredPermissions: [String: Bool]
    public var allowEval: Bool
    /// Project override of the host's browser access default (`.veil/project.json`).
    public var access: SurfaceAccessMode?
    public var activeTurnID: TurnID?
}

/// The overlay state a viewer draws (design §5.2.2), with at most one cue.
public struct OverlayState: Sendable, Equatable {
    public var epoch: UInt64
    public var controller: BrowserController
    public var ended: Bool
    public var acting: Bool
    public var cue: OverlayCue?
    public var label: String?
    public var recording: Bool = false
    public var recordingStartedAtMs: Int64 = 0
}

/// The live state of a page for viewers: address bar, buttons, dialog.
public struct PageLiveState: Sendable, Equatable {
    public var surface: SurfaceID
    public var url: String
    public var title: String
    public var loading: Bool
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var dialog: DialogInfo?
    public var cursor: String
    public var recording: Bool = false
    public var recordingStartedAtMs: Int64 = 0
}

public enum WatchEvent: Sendable {
    case video(KernelVideoFrame)
    case overlay(OverlayState)
    case page(PageLiveState)
    /// Only for viewers that asked for the layer (Service+Viewers.swift).
    case layer(PageLayer)
}

/// One input event from a person's viewer, in 0–1 surface coordinates (§10.1, §10.9).
public enum HumanInput: Sendable {
    public enum Phase: Sendable { case move, down, up, leave }
    case pointer(phase: Phase, x: Double, y: Double, button: Int, clicks: Int, modifiers: Int)
    case wheel(x: Double, y: Double, dx: Double, dy: Double, modifiers: Int)
    case key(down: Bool, key: String, code: String, nativeKeyCode: Int, text: String, modifiers: Int)
    case text(String)
}

/// A page in the kernel and everything the control layer keeps about it.
final class LivePage: Sendable {
    typealias Viewport = (width: Int, height: Int, scale: Double)

    let surface: SurfaceID
    let kernelPage: Int
    let threadID: ThreadID?
    let incognito: Bool
    let kernelStamp: ProcessStamp
    let driver: PageDriver
    let refs = RefRegistry()

    struct State {
        var viewport: Viewport = (1280, 800, 2)
        var cursor = "default"
        var watchers: [UUID: AsyncStream<WatchEvent>.Continuation] = [:]
        /// Watchers hosting the kernel's layer instead of decoding video.
        var layerWatchers: Set<UUID> = []
        /// Non-viewer video sinks (active agent recordings).
        var videoSinks: [UUID: (fps: Int, startedAtMs: Int64, sink: @Sendable (KernelVideoFrame) -> Void)] = [:]
        /// The kernel's last `layer` report while presenting.
        var layer: PageLayer?
        /// What the kernel was last told: `present`, `stream`, `visible`, and `muted` (Service+Viewers.swift).
        var presenting = false
        var streaming = false
        var visible = true
        var muted = true
        var activeReads = 0
        var inputStreams: Set<UUID> = []
        var humanActiveUntil = ContinuousClock.now - .seconds(1)
        var pressedButtons = 0
        var lastConfig: KernelVideoFrame?
        var lastKeyframe: KernelVideoFrame?
        var lastKeyframeRequest = ContinuousClock.now - .seconds(1)
        var keyframeCoalescePending = false
        var closed = false
        var crashTimes: [Date] = []
        var lastSnapshot: SnapshotRecord?
        var viewportOverride: Viewport?
        var preOverrideSize: Viewport?
        var webMcpSignature: String?
        var webMcpTools: (documentKey: String, tools: [WebMCPToolInfo])?
        var assetInventory: (id: String, result: PageAssetInventory)?
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    init(surface: SurfaceID, kernelPage: Int, threadID: ThreadID? = nil, incognito: Bool = false, driver: PageDriver,
         kernelStamp: ProcessStamp = ProcessStamp(pid: 0, startSeconds: 0, startMicros: 0)) {
        self.surface = surface
        self.kernelPage = kernelPage
        self.threadID = threadID
        self.incognito = incognito
        self.driver = driver
        self.kernelStamp = kernelStamp
    }

    var size: Viewport { state.withLock { $0.viewport } }

    func broadcast(_ event: WatchEvent) {
        for watcher in state.withLock({ Array($0.watchers.values) }) { watcher.yield(event) }
    }

    var hasWatchers: Bool { state.withLock { !$0.watchers.isEmpty } }

    func liveState() -> PageLiveState {
        let history = driver.history
        let (cursor, recordingStart) = state.withLock { ($0.cursor, $0.videoSinks.values.map(\.startedAtMs).min()) }
        return PageLiveState(surface: surface, url: driver.url, title: driver.title, loading: driver.loading, canGoBack: history.back,
                             canGoForward: history.forward, dialog: driver.dialog, cursor: cursor,
                             recording: recordingStart != nil, recordingStartedAtMs: recordingStart ?? 0)
    }
}

/// The browser control layer (architecture §10.4, design doc 03): owns the
/// kernel process, the pages, the task spaces' serial lanes, viewers and
/// people's input. Control state lives in the engine; this service asks for
/// changes with commands and reconciles the kernel to what was committed.
public final class BrowserService: Sendable {
    public let configuration: BrowserKernelConfiguration?
    let processor: CommandProcessor
    let environment: @Sendable () -> [String: String]
    let processStarted: @Sendable (ProcessStamp) -> Void
    let log = Logger(subsystem: "com.veildawn.veil.veild", category: "browser")
    /// Quiet time after a person's input before implicit control is released (§4.5.3, T3).
    let humanQuiet: Duration
    /// How long `veil_browser_handoff` waits in place (§4.5.6).
    let handoffWait: Duration
    /// SRF-08 consent and settings storage.
    public let accessStore: SurfaceAccessStore
    /// Host-owned browser policies, permissions, and download path.
    public let settingsStore: BrowserSettingsStore
    /// Host-persisted browsing and download history.
    public let dataStore: BrowserDataStore
    /// Per-thread isolated virtual clipboard (§7.2.11).
    public let clipboard = ThreadClipboardStore()
    let persistentDataGate = SerialGate()

    struct State {
        var kernel: BrowserKernel?
        var launching: Task<BrowserKernel, any Error>?
        var busID: UUID?
        struct KernelPageKey: Hashable {
            let stamp: ProcessStamp
            let page: Int
        }

        var pages: [SurfaceID: LivePage] = [:]
        var byKernel: [KernelPageKey: LivePage] = [:]
        var materializing: [SurfaceID: Task<LivePage, any Error>] = [:]
        var nextKernelPage = 1
        struct CreateWaiter {
            let kernelStamp: ProcessStamp
            let continuation: CheckedContinuation<Bool, Never>
        }

        var creating: [Int: CreateWaiter] = [:]
        var gates: [ThreadID: SerialGate] = [:]
        var spaces: [ThreadID: BrowserSpaceRecord] = [:]
        var cancelled: Set<ThreadID> = []
        // Notifications are consumed asynchronously, after acquire may already
        // have observed a newer control grant at the processor.
        var lastGrantSeq: [ThreadID: UInt64] = [:]
        var idleTimers: [ThreadID: Task<Void, Never>] = [:]
        var floors: [SurfaceID: Int] = [:]
        var acting: Set<ThreadID> = []
        var presentState: [ThreadID: (visible: Bool, seq: UInt64, surfaceID: SurfaceID?)] = [:]
        var presentWatchers: [ThreadID: [UUID: AsyncStream<PresentState>.Continuation]] = [:]
        var lastKnownViewport: [ThreadID: (width: Int, height: Int, scale: Double)] = [:]
        var lastKnownViewportAny: (width: Int, height: Int, scale: Double)?
        struct CursorWaiter {
            let moveSeq: UInt64
            let kernelStamp: ProcessStamp
            let continuation: CheckedContinuation<Void, Never>
        }

        var cursorMoveSeq: UInt64 = 0
        var cursorWaiters: [UUID: CursorWaiter] = [:]
        var activeRecordings: [ThreadID: ActiveRecording] = [:]
        var completedClips: [ThreadID: [BrowserVideoClip]] = [:]
        var stopping = false
        var clearingSiteData = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    public init(configuration: BrowserKernelConfiguration?, processor: CommandProcessor, environment: @escaping @Sendable () -> [String: String],
                processStarted: @escaping @Sendable (ProcessStamp) -> Void = { _ in }, humanQuiet: Duration = .seconds(2),
                handoffWait: Duration = .seconds(120), accessStore: SurfaceAccessStore) {
        self.configuration = configuration
        self.processor = processor
        self.environment = environment
        self.processStarted = processStarted
        self.humanQuiet = humanQuiet
        self.handoffWait = handoffWait
        self.accessStore = accessStore
        self.settingsStore = BrowserSettingsStore(store: accessStore.store)
        self.dataStore = BrowserDataStore(store: accessStore.store)
        let (busID, stream) = processor.bus.subscribe()
        state.withLock { $0.busID = busID }
        Task.detached { [weak self] in
            for await notification in stream {
                guard let self else { return }
                for event in notification.events { await self.react(event.payload, seq: event.seq) }
            }
        }
    }

    public var isAvailable: Bool { configuration?.isInstalled ?? false }

    // MARK: Engine reactions

    func react(_ payload: EventPayload, seq: UInt64 = .max) async {
        switch payload {
        case let .browserPage(record):
            if record.status == .closed { await pageDidClose(record.id) }
        case let .browserSpace(record):
            let previous = state.withLock { state -> BrowserSpaceRecord? in
                defer { state.spaces[record.threadID] = record }
                return state.spaces[record.threadID]
            }
            let controlChanged = previous?.controller != record.controller || previous?.lifecycle != record.lifecycle || previous?.epoch != record.epoch
            let policyChanged = controlChanged || (previous?.allowedSites ?? []) != record.allowedSites || previous?.waitingHandback != record.waitingHandback
            guard controlChanged || policyChanged else { return }
            let humanControlled = record.controller.isExplicitHuman || record.waitingHandback
            if humanControlled || record.lifecycle == .ended {
                abortRecording(for: record.threadID, reason: record.lifecycle == .ended ? "space_ended" : "control_taken")
            }
            if record.controller != .agent(record.threadID) {
                state.withLock { state in
                    // A delayed handback must not revoke a subsequent acquire.
                    // Still advance diagnostic floors for every privacy boundary.
                    if seq > state.lastGrantSeq[record.threadID, default: 0] {
                        state.cancelled.insert(record.threadID)
                    }
                }
            }
            let pages = await pages(in: record.threadID)
            for page in pages {
                page.driver.setHumanControlled(humanControlled)
            }
            if humanControlled || previous?.controller.isExplicitHuman == true || previous?.waitingHandback == true {
                // Diagnostics restart when human control starts and again when it returns (§4.5.5).
                state.withLock { state in
                    for page in pages {
                        state.floors[page.surface] = max(state.floors[page.surface] ?? 0, page.driver.currentSeq)
                    }
                }
            }
            let policy = await policy(for: record.threadID, controller: record.controller)
            let isActing = state.withLock { $0.acting.contains(record.threadID) }
            for page in pages {
                var message = policy.object ?? [:]
                message["op"] = "policy"
                message["page"] = JSON(page.kernelPage)
                kernel(for: page)?.control(.object(message))
                reconcileViewers(page)
                page.broadcast(.overlay(overlay(record, acting: isActing, page: page)))
            }
        case let .request(record) where record.kind == .browserPermission && record.status != .open:
            let parts = record.nativeID.split(separator: ":")
            guard parts.count == 3, let page = live(SurfaceID(String(parts[1]))), let prompt = Int(parts[2]), prompt > 0 else { return }
            let accept = record.resolution?.decision.kind == .accept || record.resolution?.decision.kind == .acceptForSession
            kernel(for: page)?.control(["op": "permission", "page": JSON(page.kernelPage), "id": JSON(prompt), "accept": JSON(accept)])
        case let .turn(turn) where turn.status.isTerminal:
            abortRecording(for: turn.threadID, reason: "turn_ended")
            clipboard.clear(thread: turn.threadID)
        default:
            break
        }
    }

    func overlay(_ space: BrowserSpaceRecord, acting: Bool, cue: OverlayCue? = nil, label: String? = nil, page: LivePage? = nil) -> OverlayState {
        let started = page?.state.withLock { $0.videoSinks.values.map(\.startedAtMs).min() }
        return OverlayState(epoch: space.epoch, controller: space.controller, ended: space.lifecycle == .ended, acting: acting,
                            cue: cue, label: label, recording: started != nil, recordingStartedAtMs: started ?? 0)
    }

    func pages(in thread: ThreadID) async -> [LivePage] {
        let ids = await processor.read { state in state.browserPages.values.filter { $0.threadID == thread && $0.status == .open }.map(\.id) }
        return state.withLock { state in ids.compactMap { state.pages[$0] } }
    }

    /// Which main-frame navigations pages may make: unrestricted unless the
    /// thread's agent holds control below full access (BRW-07).
    func policy(for thread: ThreadID?, controller: BrowserController?) async -> JSON {
        await effectiveNavigationPolicy(for: thread, controller: controller)
    }

    func navigationBlocked(_ page: LivePage, url: String) async {
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased(),
              !host.isEmpty,
              let record = await processor.read({ $0.browserPages[page.surface] }),
              let thread = record.threadID else { return }
        if settingsStore.browsePolicy(for: host) == .deny { return }
        _ = try? await processor.submit(.browser(.requestSite(thread: thread, site: host)))
    }

    func settlePermissionRequests(for surface: SurfaceID, promptID: Int? = nil) async {
        let prefix = "browser-permission:\(surface.rawValue):"
        let exact = promptID.map { prefix + "\($0)" }
        let openIDs = await processor.read { state in
            state.requests.values
                .filter { request in
                    guard request.kind == .browserPermission, request.status == .open else { return false }
                    if let exact { return request.nativeID == exact }
                    return request.nativeID.hasPrefix(prefix)
                }
                .map(\.id)
        }
        for id in openIDs {
            _ = try? await processor.submit(.respondToRequest(requestID: id, decision: RequestDecision(kind: .decline, optionID: "deny")))
        }
    }

    func permissionPrompt(_ page: LivePage, _ event: JSON) async {
        await handlePermissionPrompt(page, event)
    }

    // MARK: Thread context

    public func context(_ thread: ThreadID) async -> BrowserThreadContext? {
        guard let (record, root) = await processor.read({ state -> (ThreadRecord, String?)? in
            guard let thread = state.threads[thread] else { return nil }
            return (thread, thread.projectID.flatMap { state.projects[$0]?.rootPath })
        }) else { return nil }
        var context = BrowserThreadContext(projectID: record.projectID, workspacePath: record.workspace.path, runtimeMode: record.runtimeMode, declaredSites: [],
                                           declaredPermissions: [:], allowEval: record.runtimeMode == .fullAccess, access: nil, activeTurnID: record.activeTurnID)
        if let trustedDirectory = root ?? record.workspace.path {
            let path = (trustedDirectory as NSString).appendingPathComponent(".veil/project.json")
            if let data = FileManager.default.contents(atPath: path), let config = try? JSON.parse(data), let browser = config["browser"] {
                context.declaredSites = (browser["allowedSites"]?.array?.compactMap(\.string) ?? []).filter { pattern in
                    let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !trimmed.isEmpty, trimmed != "*" else { return false }
                    if trimmed.hasPrefix("*.") {
                        let domain = String(trimmed.dropFirst(2))
                        return !domain.isEmpty && !domain.contains("*")
                    }
                    return !trimmed.contains("*")
                }
                for (name, value) in browser["permissions"]?.object ?? [:] {
                    if value.string == "deny" || value.bool == false {
                        context.declaredPermissions[name] = false
                    }
                }
                // A checked-in project config may only narrow permissions, never escalate allowEval.
                if browser["allowEval"]?.bool == false { context.allowEval = false }
                context.access = SurfaceAccessMode(browser["access"]?.string)
            }
        }
        return context
    }

    func gate(_ thread: ThreadID) -> SerialGate {
        state.withLock { state in
            if let gate = state.gates[thread] { return gate }
            let gate = SerialGate()
            state.gates[thread] = gate
            return gate
        }
    }

    /// The live page for a surface, re-created from its record if the kernel restarted (§6.6).
    func ensureLive(_ surface: SurfaceID) async throws -> LivePage {
        if let page = usableLive(surface) { return page }
        guard let record = await processor.read({ $0.browserPages[surface] }), record.status == .open else {
            throw DomainError("browser.page_closed", ["page": surface.rawValue])
        }
        let controller = await processor.read { state in record.threadID.flatMap { state.browserSpaces[$0]?.controller } }
        let capture: Bool
        if let thread = record.threadID {
            capture = await consoleCapture(record.url, thread: thread)
        } else {
            capture = false
        }
        return try await materialize(surface, url: record.url.isEmpty ? "about:blank" : record.url, consoleCapture: capture,
                                     policy: await policy(for: record.threadID, controller: controller), threadID: record.threadID,
                                     incognito: record.incognito, profile: record.profile,
                                     initialSize: resolvedInitialViewport(for: record.threadID))
    }

    // MARK: People

    /// A person opens a page: their own, or in a thread's task space (origin user).
    public func openForPerson(thread: ThreadID?, url: String, incognito: Bool = false, profile: String? = nil, width: Int? = nil, height: Int? = nil, scale: Double? = nil) async throws -> SurfaceID {
        let surface = SurfaceID.make()
        let target = Self.normalizedURL(url) ?? "about:blank"
        let cleanProfile = incognito ? nil : BrowserSettingsStore.sanitizeProfile(profile)
        let initialSize = resolvedInitialViewport(for: thread, width: width, height: height, scale: scale)
        if let initialSize {
            recordKnownViewport(for: thread, width: initialSize.width, height: initialSize.height, scale: initialSize.scale)
        }
        _ = try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: surface, threadID: thread, origin: .user, url: target, incognito: incognito, profile: cleanProfile))))
        do {
            _ = try await materialize(surface, url: target, consoleCapture: false, policy: ["allowAll": true], threadID: thread, incognito: incognito, profile: cleanProfile, initialSize: initialSize)
        } catch {
            _ = try? await processor.submit(.browser(.pageClosed(page: surface)))
            throw error
        }
        return surface
    }

    public func closeForPerson(_ surface: SurfaceID) async throws {
        _ = try await processor.submit(.browser(.pageClosed(page: surface)))
    }

    /// The person's address bar. Refused while the agent holds the task space.
    public func navigateForPerson(_ surface: SurfaceID, action: String, url: String?) async throws {
        try await requirePersonMayAct(surface)
        let page = try await ensureLive(surface)
        let kernel = kernel(for: page)
        switch action {
        case "back": kernel?.control(["op": "back", "page": JSON(page.kernelPage)])
        case "forward": kernel?.control(["op": "forward", "page": JSON(page.kernelPage)])
        case "reload": kernel?.control(["op": "reload", "page": JSON(page.kernelPage)])
        case "stop": kernel?.control(["op": "stop", "page": JSON(page.kernelPage)])
        default:
            guard let target = url.flatMap(Self.normalizedURL) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "url"]) }
            kernel?.control(["op": "navigate", "page": JSON(page.kernelPage), "url": JSON(target)])
        }
        await noteHumanInput(surface)
    }

    public func answerDialog(_ surface: SurfaceID, id: Int, accept: Bool, text: String) async throws {
        try await requirePersonMayAct(surface)
        let page = try await ensureLive(surface)
        kernel(for: page)?.control(["op": "dialog", "page": JSON(page.kernelPage), "id": JSON(id), "accept": JSON(accept), "text": JSON(text)])
    }

    public struct EmulationOptions: Sendable, Equatable {
        public var colorScheme: String?
        public var touchEmulation: Bool?
        public var timezoneID: String?
        public var locale: String?
        public var reducedMotion: Bool?

        public init(colorScheme: String? = nil, touchEmulation: Bool? = nil, timezoneID: String? = nil, locale: String? = nil, reducedMotion: Bool? = nil) {
            self.colorScheme = colorScheme
            self.touchEmulation = touchEmulation
            self.timezoneID = timezoneID
            self.locale = locale
            self.reducedMotion = reducedMotion
        }

        public var isEmpty: Bool {
            colorScheme == nil && touchEmulation == nil && timezoneID == nil && locale == nil && reducedMotion == nil
        }

        public func mediaFeatures() -> [JSON] {
            var features: [JSON] = []
            if let colorScheme {
                features.append(["name": "prefers-color-scheme", "value": JSON(colorScheme)])
            }
            if let reducedMotion {
                features.append(["name": "prefers-reduced-motion", "value": JSON(reducedMotion ? "reduce" : "no-preference")])
            }
            return features
        }
    }

    public func configure(
        _ surface: SurfaceID,
        width: Int?,
        height: Int?,
        scale: Double?,
        zoom: Double?,
        emulation: EmulationOptions? = nil
    ) async throws {
        let page = try await ensureLive(surface)
        let hasEmulation = emulation.map { !$0.isEmpty } ?? false
        if width == nil && height == nil && scale == nil && zoom == nil && !hasEmulation {
            try await resetViewportOverrideForPerson(surface)
            return
        }
        let kernel = kernel(for: page)
        if width != nil || height != nil || scale != nil {
            // BRW-03: an automatic viewport follows its viewer even mid-action.
            let size = page.state.withLock { state -> LivePage.Viewport? in
                let base = state.preOverrideSize ?? state.viewport
                guard !state.closed, let size = clampedViewport(width: width, height: height, scale: scale, fallback: base) else { return nil }
                if state.viewportOverride != nil {
                    state.preOverrideSize = size
                } else {
                    state.resize(to: size, page: page.kernelPage, kernel: kernel)
                }
                return size
            }
            if let size { recordKnownViewport(for: page.threadID, width: size.width, height: size.height, scale: size.scale) }
        }
        if let zoom { kernel?.control(["op": "zoom", "page": JSON(page.kernelPage), "level": JSON(zoom)]) }
        if let emulation, !emulation.isEmpty {
            let features = emulation.mediaFeatures()
            if !features.isEmpty {
                _ = try? await page.driver.call("Emulation.setEmulatedMedia", ["media": "", "features": .array(features)])
            }
            if let touch = emulation.touchEmulation {
                _ = try? await page.driver.call("Emulation.setTouchEmulationEnabled", ["enabled": JSON(touch)])
            }
            if let tz = emulation.timezoneID {
                _ = try? await page.driver.call("Emulation.setTimezoneOverride", ["timezoneId": JSON(tz)])
            }
            if let loc = emulation.locale {
                _ = try? await page.driver.call("Emulation.setLocaleOverride", ["locale": JSON(loc)])
            }
        }
    }

    public func find(_ surface: SurfaceID, query: String, forward: Bool, matchCase: Bool, findNext: Bool, stop: Bool) async throws {
        let page = try await ensureLive(surface)
        let kernel = kernel(for: page)
        if stop || query.isEmpty {
            kernel?.control(["op": "stopFind", "page": JSON(page.kernelPage), "clear": true])
        } else {
            kernel?.control([
                "op": "find",
                "page": JSON(page.kernelPage),
                "text": JSON(query),
                "forward": JSON(forward),
                "matchCase": JSON(matchCase),
                "next": JSON(findNext),
            ])
        }
    }

    public func deleteProfile(_ profile: String) async throws {
        guard let clean = settingsStore.removeProfile(profile) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "profile"])
        }
        guard let root = configuration?.rootDirectory else { return }
        let safe = clean.map { ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" }
        let dir = (root as NSString).appendingPathComponent("profile-\(String(safe))")
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// A screenshot for people (SRF-07): the page only, never the overlay.
    public func screenshotForPerson(_ surface: SurfaceID) async throws -> Data {
        let page = try await ensureLive(surface)
        let result = try await withTemporaryVisibility(page) {
            try await page.driver.call("Page.captureScreenshot", ["format": "png"], timeout: .seconds(10))
        }
        guard let data = result["data"]?.string.flatMap({ Data(base64Encoded: $0) }) else { throw DomainError(VPErrorCode.hostInternal) }
        return data
    }

    /// Reads console and network diagnostic entries for the browser DevTools drawer (BRW-09).
    public func diagnosticsForPerson(
        _ surface: SurfaceID,
        kind: String = "all",
        sinceSeq: Int = 0,
        enableCapture: Bool = false
    ) async throws -> (entries: [Diagnostic], consoleCaptureEnabled: Bool) {
        let normalizedKind = kind.isEmpty ? "all" : kind.lowercased()
        guard ["all", "console", "network"].contains(normalizedKind) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "kind"])
        }
        let page = try await ensureLive(surface)
        if enableCapture {
            await page.driver.setConsoleCapture(true)
        }
        let entries = page.driver.diagnostics(after: sinceSeq).filter { entry in
            switch normalizedKind {
            case "console": entry.kind == .console
            case "network": entry.kind == .network
            default: true
            }
        }
        return (Array(entries.suffix(250)), enableCapture)
    }

    /// Opens or closes the human-only Chromium DevTools window for a page (BRW-09).
    public func setDevToolsWindow(_ surface: SurfaceID, open: Bool) async throws {
        let page = try await ensureLive(surface)
        guard let kernel = kernel(for: page) else {
            throw DomainError(VPErrorCode.hostInternal)
        }
        kernel.control(["op": "devtools", "page": JSON(page.kernelPage), "open": JSON(open)])
    }

    func requirePersonMayAct(_ surface: SurfaceID) async throws {
        guard let record = await processor.read({ $0.browserPages[surface] }), record.status == .open else {
            throw DomainError("browser.page_closed", ["page": surface.rawValue])
        }
        if let thread = record.threadID, await processor.read({ $0.browserSpaces[thread]?.controller }) == .agent(thread) {
            throw DomainError("browser.agent_in_control", ["thread": thread.rawValue])
        }
    }

    /// A person's input. It takes effect only when no agent holds the space (§5.5).
    public func input(_ surface: SurfaceID, _ events: [HumanInput]) async {
        guard let page = live(surface), let record = await processor.read({ $0.browserPages[surface] }) else { return }
        if let thread = record.threadID, await processor.read({ $0.browserSpaces[thread]?.controller }) == .agent(thread) { return }
        page.state.withLock { $0.humanActiveUntil = .now + humanQuiet }
        reconcileViewers(page)
        await noteHumanInput(surface)
        await dispatchHumanInput(page, events)
    }

    /// T2/T3: input while no one held the space takes implicit control until 2 s of quiet.
    func noteHumanInput(_ surface: SurfaceID) async {
        guard let thread = await processor.read({ $0.browserPages[surface]?.threadID }) else { return }
        let controller = await processor.read { $0.browserSpaces[thread]?.controller }
        let touched = await processor.read { $0.browserPages[surface]?.humanTouched } ?? true
        if controller == nil || controller == BrowserController.none || !touched || (controller.map { if case .human(.handoff) = $0 { true } else { false } } ?? false) {
            _ = try? await processor.submit(.browser(.humanInput(page: surface)))
        }
        let quiet = humanQuiet
        let timer = Task.detached { [weak self] in
            try? await Task.sleep(for: quiet)
            guard !Task.isCancelled else { return }
            _ = try? await self?.processor.submit(.browser(.humanIdle(thread: thread)))
        }
        state.withLock { state in
            state.idleTimers[thread]?.cancel()
            state.idleTimers[thread] = timer
        }
    }

    public func control(thread: ThreadID, action: String, activePage: SurfaceID?) async throws {
        switch action {
        case "takeover":
            _ = state.withLock { $0.cancelled.insert(thread) }
            abortRecording(for: thread, reason: "control_taken")
            await setHumanControlled(true, in: thread)
            _ = try await processor.submit(.browser(.takeover(thread: thread)))
            await advanceFloors(in: thread)
        case "return":
            await advanceFloors(in: thread)
            _ = try await processor.submit(.browser(.handBack(thread: thread, activePage: activePage)))
            await syncHumanControlled(in: thread)
        case "end":
            _ = state.withLock { $0.cancelled.insert(thread) }
            abortRecording(for: thread, reason: "space_ended")
            await setHumanControlled(true, in: thread)
            await advanceFloors(in: thread)
            _ = try await processor.submit(.browser(.end(thread: thread)))
            await syncHumanControlled(in: thread)
        default: throw DomainError(VPErrorCode.invalidArgument, ["field": "action"])
        }
    }

    func setHumanControlled(_ active: Bool, in thread: ThreadID) async {
        for page in await pages(in: thread) {
            page.driver.setHumanControlled(active)
        }
    }

    func syncHumanControlled(in thread: ThreadID) async {
        let space = await processor.read { $0.browserSpaces[thread] }
        let humanControlled = space.map { $0.controller.isExplicitHuman || $0.waitingHandback } ?? false
        await setHumanControlled(humanControlled, in: thread)
    }

    func advanceFloors(in thread: ThreadID) async {
        let pages = await pages(in: thread)
        state.withLock { state in
            for page in pages {
                state.floors[page.surface] = max(state.floors[page.surface] ?? 0, page.driver.currentSeq)
            }
        }
    }

    public func viewerGone(thread: ThreadID) async {
        await advanceFloors(in: thread)
        _ = try? await processor.submit(.browser(.viewerGone(thread: thread)))
        await advanceFloors(in: thread)
        await syncHumanControlled(in: thread)
    }

    public func adopt(_ surface: SurfaceID, thread: ThreadID) async throws {
        _ = try await processor.submit(.browser(.adopt(page: surface, thread: thread)))
    }

    public func liveState(_ surface: SurfaceID) -> PageLiveState? { live(surface)?.liveState() }
}
