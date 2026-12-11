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
    let surface: SurfaceID
    let kernelPage: Int
    let threadID: ThreadID?
    let driver: PageDriver
    let refs = RefRegistry()

    struct State {
        var width = 1280
        var height = 800
        var scale = 2.0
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
        var viewportOverride: (width: Int, height: Int, scale: Double)?
        var preOverrideSize: (width: Int, height: Int, scale: Double)?
        var webMcpSignature: String?
        var webMcpTools: (documentKey: String, tools: [WebMCPToolInfo])?
        var assetInventory: (id: String, result: PageAssetInventory)?
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    init(surface: SurfaceID, kernelPage: Int, threadID: ThreadID? = nil, driver: PageDriver) {
        self.surface = surface
        self.kernelPage = kernelPage
        self.threadID = threadID
        self.driver = driver
    }

    var size: (width: Int, height: Int, scale: Double) { state.withLock { ($0.width, $0.height, $0.scale) } }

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

    struct State {
        var kernel: BrowserKernel?
        var launching: Task<BrowserKernel, any Error>?
        var busID: UUID?
        var pages: [SurfaceID: LivePage] = [:]
        var byKernel: [Int: LivePage] = [:]
        var materializing: [SurfaceID: Task<LivePage, any Error>] = [:]
        var nextKernelPage = 1
        var creating: [Int: CheckedContinuation<Bool, Never>] = [:]
        var gates: [ThreadID: SerialGate] = [:]
        var spaces: [ThreadID: BrowserSpaceRecord] = [:]
        var cancelled: Set<ThreadID> = []
        var idleTimers: [ThreadID: Task<Void, Never>] = [:]
        var floors: [SurfaceID: Int] = [:]
        var acting: Set<ThreadID> = []
        var presentState: [ThreadID: (visible: Bool, seq: UInt64, surfaceID: SurfaceID?)] = [:]
        var lastKnownViewport: [ThreadID: (width: Int, height: Int, scale: Double)] = [:]
        var lastKnownViewportAny: (width: Int, height: Int, scale: Double)?
        var deferredResizes: [SurfaceID: (width: Int?, height: Int?, scale: Double?)] = [:]
        struct CursorWaiter {
            let moveSeq: UInt64
            let continuation: CheckedContinuation<Void, Never>
        }

        var cursorMoveSeq: UInt64 = 0
        var cursorWaiters: [UUID: CursorWaiter] = [:]
        var activeRecordings: [ThreadID: ActiveRecording] = [:]
        var completedClips: [ThreadID: [BrowserVideoClip]] = [:]
        var stopping = false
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
                for event in notification.events { await self.react(event.payload) }
            }
        }
    }

    public var isAvailable: Bool { configuration?.isInstalled ?? false }

    // MARK: Kernel

    func kernel() async throws -> BrowserKernel {
        if let kernel = state.withLock({ $0.stopping ? nil : $0.kernel }), kernel.process.exitStatus == nil { return kernel }
        guard let configuration, configuration.isInstalled else { throw KernelError.notInstalled }
        let task: Task<BrowserKernel, any Error> = try state.withLock { state in
            guard !state.stopping else { throw KernelError.launchFailed }
            if let launching = state.launching { return launching }
            let launching = Task<BrowserKernel, any Error> { [weak self] in
                guard let self else { throw KernelError.launchFailed }
                return try await BrowserKernel.launch(configuration, handlers: KernelHandlers(
                    event: { [weak self] event in self?.kernelEvent(event) },
                    devtools: { [weak self] page, data in self?.state.withLock { $0.byKernel[page] }?.driver.channel.receive(data) },
                    video: { [weak self] frame in self?.video(frame) },
                    exited: { [weak self] status in self?.kernelExited(status) }),
                    environment: environment(), started: processStarted)
            }
            state.launching = launching
            return launching
        }
        do {
            let kernel = try await task.value
            let accepted = state.withLock { state -> Bool in
                state.launching = nil
                guard !state.stopping, kernel.process.exitStatus == nil else { return false }
                state.kernel = kernel
                return true
            }
            if !accepted {
                await kernel.shutdown()
                throw KernelError.launchFailed
            }
            return kernel
        } catch {
            state.withLock { $0.launching = nil }
            throw error
        }
    }

    private func kernelExited(_ status: Int32) {
        abortAllRecordings(reason: "engine_restarted")
        let (pages, waiters, cursorWaiters, stopping) = state.withLock { state -> ([LivePage], [CheckedContinuation<Bool, Never>], [State.CursorWaiter], Bool) in
            state.kernel = nil
            let pages = Array(state.pages.values)
            let waiters = Array(state.creating.values)
            let cursorWaiters = Array(state.cursorWaiters.values)
            state.pages = [:]
            state.byKernel = [:]
            state.creating = [:]
            state.cursorWaiters = [:]
            return (pages, waiters, cursorWaiters, state.stopping)
        }
        for waiter in waiters { waiter.resume(returning: false) }
        for waiter in cursorWaiters { waiter.continuation.resume() }
        for page in pages {
            page.driver.channel.close()
            let watchers = page.state.withLock { state -> [AsyncStream<WatchEvent>.Continuation] in
                state.closed = true
                state.videoSinks = [:]
                defer { state.watchers = [:] }
                return Array(state.watchers.values)
            }
            watchers.forEach { $0.finish() }
        }
        guard !stopping, !pages.isEmpty else { return }
        log.error("browser kernel exited with \(status, privacy: .public); \(pages.count, privacy: .public) pages restore on next use")
    }

    public func shutdown() async {
        abortAllRecordings(reason: "engine_restarted")
        let (kernel, launching, busID, timers, waiters, cursorWaiters, pages) = state.withLock {
            state -> (BrowserKernel?, Task<BrowserKernel, any Error>?, UUID?, [Task<Void, Never>], [CheckedContinuation<Bool, Never>], [State.CursorWaiter], [LivePage]) in
            state.stopping = true
            let timers = Array(state.idleTimers.values)
            let waiters = Array(state.creating.values)
            let cursorWaiters = Array(state.cursorWaiters.values)
            let pages = Array(state.pages.values)
            let launching = state.launching
            let busID = state.busID
            state.idleTimers = [:]
            state.creating = [:]
            state.cursorWaiters = [:]
            state.pages = [:]
            state.byKernel = [:]
            state.materializing = [:]
            state.launching = nil
            state.busID = nil
            return (state.kernel, launching, busID, timers, waiters, cursorWaiters, pages)
        }
        if let busID { processor.bus.unsubscribe(busID) }
        launching?.cancel()
        for timer in timers { timer.cancel() }
        for waiter in waiters { waiter.resume(returning: false) }
        for waiter in cursorWaiters { waiter.continuation.resume() }
        for page in pages {
            page.driver.channel.close()
            let watchers = page.state.withLock { state -> [AsyncStream<WatchEvent>.Continuation] in
                state.closed = true
                state.videoSinks = [:]
                defer { state.watchers = [:] }
                return Array(state.watchers.values)
            }
            watchers.forEach { $0.finish() }
        }
        await kernel?.shutdown()
    }

    // MARK: Pages

    func live(_ surface: SurfaceID) -> LivePage? { state.withLock { $0.pages[surface] } }

    /// Creates the page in the kernel and prepares its DevTools session.
    @discardableResult
    func materialize(_ surface: SurfaceID, url: String, consoleCapture: Bool, policy: JSON, threadID: ThreadID? = nil,
                     initialSize: (width: Int, height: Int, scale: Double)? = nil) async throws -> LivePage {
        if let existing = live(surface) { return existing }
        let task: Task<LivePage, any Error> = state.withLock { state in
            if let inFlight = state.materializing[surface] { return inFlight }
            let launching = Task<LivePage, any Error> {
                try await performMaterialize(surface, url: url, consoleCapture: consoleCapture, policy: policy, threadID: threadID, initialSize: initialSize)
            }
            state.materializing[surface] = launching
            return launching
        }
        defer { state.withLock { _ = $0.materializing.removeValue(forKey: surface) } }
        return try await task.value
    }

    private func performMaterialize(_ surface: SurfaceID, url: String, consoleCapture: Bool, policy: JSON, threadID: ThreadID?,
                                    initialSize: (width: Int, height: Int, scale: Double)?) async throws -> LivePage {
        if let existing = live(surface) { return existing }
        let kernel = try await kernel()
        let id = state.withLock { state -> Int in
            defer { state.nextKernelPage += 1 }
            return state.nextKernelPage
        }
        let channel = DevToolsChannel(page: id) { [weak kernel] data in kernel?.devtools(page: id, data) }
        let page = LivePage(surface: surface, kernelPage: id, threadID: threadID, driver: PageDriver(page: id, channel: channel))
        if let initialSize {
            page.state.withLock {
                if (200...3840).contains(initialSize.width) { $0.width = initialSize.width }
                if (200...2400).contains(initialSize.height) { $0.height = initialSize.height }
                if initialSize.scale.isFinite, (1.0...3.0).contains(initialSize.scale) { $0.scale = initialSize.scale }
            }
        }
        state.withLock { state in
            state.pages[surface] = page
            state.byKernel[id] = page
            if let threadID, let space = state.spaces[threadID] {
                page.driver.setHumanControlled(space.controller.isExplicitHuman || space.waitingHandback)
            }
            state.floors[surface] = state.floors[surface] ?? page.driver.currentSeq
        }
        let size = page.size
        let profile = threadID.map { "ephemeral-\($0.rawValue)" } ?? "default"
        let downloads = resolvedDownloadsDirectory(forSurface: surface)
        let created = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            state.withLock { $0.creating[id] = continuation }
            kernel.control(["op": "create", "page": JSON(id), "url": JSON(url), "width": JSON(size.width), "height": JSON(size.height),
                            "scale": JSON(size.scale), "profile": JSON(profile), "downloads": JSON(downloads), "policy": policy])
            Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.state.withLock { $0.creating.removeValue(forKey: id) }?.resume(returning: false)
            }
        }
        guard created else {
            state.withLock { state in
                if state.pages[surface] === page { state.pages[surface] = nil }
                if state.byKernel[id] === page { state.byKernel[id] = nil }
            }
            channel.close()
            throw KernelError.launchFailed
        }
        await page.driver.start(consoleCapture: consoleCapture)
        Task.detached { [weak self, weak page] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, let page else { return }
            self.reconcileViewers(page)
        }
        return page
    }

    func closeInKernel(_ page: LivePage) {
        state.withLock { state in
            if state.pages[page.surface] === page { state.pages[page.surface] = nil }
            if state.byKernel[page.kernelPage] === page { state.byKernel[page.kernelPage] = nil }
        }
        state.withLock { $0.kernel }?.control(["op": "close", "page": JSON(page.kernelPage)])
        page.driver.channel.close()
        let watchers = page.state.withLock { state -> [AsyncStream<WatchEvent>.Continuation] in
            state.closed = true
            defer { state.watchers = [:] }
            return Array(state.watchers.values)
        }
        watchers.forEach { $0.finish() }
    }

    private func kernelEvent(_ event: JSON) {
        guard let name = event["ev"]?.string, let id = event["page"]?.int else { return }
        if name == "created" || name == "createFailed" {
            if let waiter = state.withLock({ $0.creating.removeValue(forKey: id) }) {
                waiter.resume(returning: name == "created")
                return
            }
            if name == "created", let opener = event["opener"]?.int {
                // Register synchronously so the opener's receipt can name the page (§7.1.4).
                enum PopupGate { case reject, accept(LivePage, LivePage) }
                let gate: PopupGate = state.withLock { state in
                    guard let parent = state.byKernel[opener] else { return .reject }
                    if let thread = parent.threadID {
                        let liveCount = state.pages.values.filter { $0.threadID == thread }.count
                        guard liveCount < Self.pageBudget else { return .reject }
                    }
                    let kernel = state.kernel
                    let channel = DevToolsChannel(page: id) { [weak kernel] data in kernel?.devtools(page: id, data) }
                    let page = LivePage(surface: SurfaceID.make(), kernelPage: id, threadID: parent.threadID, driver: PageDriver(page: id, channel: channel))
                    let size = parent.size
                    page.state.withLock {
                        $0.width = size.width
                        $0.height = size.height
                        $0.scale = size.scale
                    }
                    state.pages[page.surface] = page
                    state.byKernel[id] = page
                    return .accept(parent, page)
                }
                switch gate {
                case .reject:
                    state.withLock { $0.kernel }?.control(["op": "close", "page": JSON(id)])
                case let .accept(parent, page):
                    parent.driver.openedPage(id, url: event["url"]?.string ?? "")
                    Task.detached { [weak self] in await self?.adoptPopup(page, parent: parent, url: event["url"]?.string ?? "") }
                }
            }
            return
        }
        guard let page = state.withLock({ $0.byKernel[id] }) else { return }
        page.driver.handleKernel(event)
        switch name {
        case "address", "title":
            let surface = page.surface
            let url = name == "address" ? event["url"]?.string : nil
            let title = name == "title" ? event["title"]?.string : nil
            if let url, !url.isEmpty { dataStore.recordVisit(url: url, title: page.driver.title) }
            if let title, !title.isEmpty { dataStore.updateTitle(url: page.driver.url, title: title) }
            Task.detached { [weak self] in _ = try? await self?.processor.submit(.browser(.pageUpdated(page: surface, url: url, title: title))) }
            page.broadcast(.page(page.liveState()))
        case "download":
            recordKernelDownload(page: page, event: event)
        case "loading", "dialogOpened", "dialogClosed":
            page.broadcast(.page(page.liveState()))
        case "cursor":
            page.state.withLock { $0.cursor = event["type"]?.string ?? "default" }
            page.broadcast(.page(page.liveState()))
        case "layer":
            layerReported(page, event)
        case "permissionPrompt":
            Task.detached { [weak self] in await self?.permissionPrompt(page, event) }
        case "permissionDismissed":
            let promptID = event["id"]?.int
            let surface = page.surface
            Task.detached { [weak self] in await self?.settlePermissionRequests(for: surface, promptID: promptID) }
        case "navigationBlocked":
            Task.detached { [weak self] in await self?.navigationBlocked(page, url: event["url"]?.string ?? "") }
        case "crashed":
            // The renderer is gone: fail pending calls, reset state, and cap auto-reloads (§4.5.11).
            log.error("renderer of page \(page.kernelPage, privacy: .public) ended: \(event["status"]?.string ?? event.text, privacy: .public)")
            page.driver.reset()
            page.refs.invalidateAll()
            let now = Date()
            let shouldReload = page.state.withLock { state -> Bool in
                state.crashTimes.removeAll { now.timeIntervalSince($0) > 30 }
                state.crashTimes.append(now)
                return state.crashTimes.count <= 3
            }
            if shouldReload {
                state.withLock { $0.kernel }?.control(["op": "reload", "page": JSON(page.kernelPage)])
            }
        case "closed":
            let stopping = state.withLock { state -> Bool in
                if state.pages[page.surface] === page { state.pages[page.surface] = nil }
                if state.byKernel[page.kernelPage] === page { state.byKernel[page.kernelPage] = nil }
                return state.stopping
            }
            page.driver.channel.close()
            let watchers = page.state.withLock { state -> [AsyncStream<WatchEvent>.Continuation] in
                state.closed = true
                state.videoSinks = [:]
                defer { state.watchers = [:] }
                return Array(state.watchers.values)
            }
            watchers.forEach { $0.finish() }
            guard !stopping, event["reason"]?.string != "shutdown" else { break }
            let surface = page.surface
            Task.detached { [weak self] in
                await self?.settlePermissionRequests(for: surface)
                _ = try? await self?.processor.submit(.browser(.pageClosed(page: surface)))
            }
        default:
            break
        }
    }

    func registerPopup(_ id: Int, parent: LivePage) -> LivePage {
        let kernel = state.withLock { $0.kernel }
        let channel = DevToolsChannel(page: id) { [weak kernel] data in kernel?.devtools(page: id, data) }
        let page = LivePage(surface: SurfaceID.make(), kernelPage: id, threadID: parent.threadID, driver: PageDriver(page: id, channel: channel))
        let size = parent.size
        page.state.withLock {
            $0.width = size.width
            $0.height = size.height
            $0.scale = size.scale
        }
        state.withLock {
            $0.pages[page.surface] = page
            $0.byKernel[id] = page
            if let threadID = parent.threadID, let space = $0.spaces[threadID] {
                page.driver.setHumanControlled(space.controller.isExplicitHuman || space.waitingHandback)
            }
            $0.floors[page.surface] = $0.floors[page.surface] ?? page.driver.currentSeq
        }
        return page
    }

    /// A page the kernel opened for another page (popup, new-tab link) joins the opener's task space.
    private func adoptPopup(_ page: LivePage, parent: LivePage, url: String) async {
        let record = await processor.read { $0.browserPages[parent.surface] }
        let thread = record?.threadID
        if let thread, await spacePages(thread).count >= Self.pageBudget {
            closeInKernel(page)
            return
        }
        let space = await processor.read { state in thread.flatMap { state.browserSpaces[$0] } }
        let controller = space?.controller
        let origin: PageOrigin = thread != nil && controller == .agent(thread!) ? .agent : .user
        _ = try? await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: page.surface, threadID: thread, origin: origin, openedBy: parent.surface, url: url))))
        let humanControlled = space.map { $0.controller.isExplicitHuman || $0.waitingHandback } ?? false
        page.driver.setHumanControlled(humanControlled)
        if humanControlled {
            state.withLock { $0.floors[page.surface] = page.driver.currentSeq }
        }
        await page.driver.start(consoleCapture: false)
        reconcileViewers(page)
    }

    private func video(_ frame: KernelVideoFrame) {
        guard let page = state.withLock({ $0.byKernel[frame.page] }) else { return }
        page.state.withLock { state in
            if frame.isConfig { state.lastConfig = frame } else if frame.isKeyframe { state.lastKeyframe = frame }
        }
        page.broadcastVideo(frame)
    }

    // MARK: Engine reactions

    func react(_ payload: EventPayload) async {
        switch payload {
        case let .browserPage(record):
            if record.status == .closed {
                abortRecording(forSurface: record.id, reason: "page_closed")
                if let page = live(record.id) { closeInKernel(page) }
            }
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
            if record.controller != .agent(record.threadID) { _ = state.withLock { $0.cancelled.insert(record.threadID) } }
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
            let kernel = state.withLock { $0.kernel }
            let isActing = state.withLock { $0.acting.contains(record.threadID) }
            for page in pages {
                var message = policy.object ?? [:]
                message["op"] = "policy"
                message["page"] = JSON(page.kernelPage)
                kernel?.control(.object(message))
                reconcileViewers(page)
                page.broadcast(.overlay(overlay(record, acting: isActing, page: page)))
            }
        case let .request(record) where record.kind == .browserPermission && record.status != .open:
            let parts = record.nativeID.split(separator: ":")
            guard parts.count == 3, let page = live(SurfaceID(String(parts[1]))), let prompt = Int(parts[2]), prompt > 0 else { return }
            let accept = record.resolution?.decision.kind == .accept || record.resolution?.decision.kind == .acceptForSession
            state.withLock { $0.kernel }?.control(["op": "permission", "page": JSON(page.kernelPage), "id": JSON(prompt), "accept": JSON(accept)])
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

    private func navigationBlocked(_ page: LivePage, url: String) async {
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

    private func settlePermissionRequests(for surface: SurfaceID, promptID: Int? = nil) async {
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
            _ = try? await processor.submit(.respondToRequest(requestID: id, decision: RequestDecision(kind: .decline, optionID: "deny"), signatureVerified: false))
        }
    }

    private func permissionPrompt(_ page: LivePage, _ event: JSON) async {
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
        if let page = live(surface) { return page }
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
                                     initialSize: resolvedInitialViewport(for: record.threadID))
    }

    // MARK: People

    /// A person opens a page: their own, or in a thread's task space (origin user).
    public func openForPerson(thread: ThreadID?, url: String, width: Int? = nil, height: Int? = nil, scale: Double? = nil) async throws -> SurfaceID {
        let surface = SurfaceID.make()
        let target = Self.normalizedURL(url) ?? "about:blank"
        let initialSize = resolvedInitialViewport(for: thread, width: width, height: height, scale: scale)
        if let initialSize {
            recordKnownViewport(for: thread, width: initialSize.width, height: initialSize.height, scale: initialSize.scale)
        }
        _ = try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: surface, threadID: thread, origin: .user, url: target))))
        _ = try await materialize(surface, url: target, consoleCapture: false, policy: ["allowAll": true], threadID: thread, initialSize: initialSize)
        return surface
    }

    public func closeForPerson(_ surface: SurfaceID) async throws {
        _ = try await processor.submit(.browser(.pageClosed(page: surface)))
    }

    /// The person's address bar. Refused while the agent holds the task space.
    public func navigateForPerson(_ surface: SurfaceID, action: String, url: String?, device: DeviceID?) async throws {
        try await requirePersonMayAct(surface)
        let page = try await ensureLive(surface)
        let kernel = state.withLock { $0.kernel }
        switch action {
        case "back": kernel?.control(["op": "back", "page": JSON(page.kernelPage)])
        case "forward": kernel?.control(["op": "forward", "page": JSON(page.kernelPage)])
        case "reload": kernel?.control(["op": "reload", "page": JSON(page.kernelPage)])
        case "stop": kernel?.control(["op": "stop", "page": JSON(page.kernelPage)])
        default:
            guard let target = url.flatMap(Self.normalizedURL) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "url"]) }
            kernel?.control(["op": "navigate", "page": JSON(page.kernelPage), "url": JSON(target)])
        }
        await noteHumanInput(surface, device: device)
    }

    public func answerDialog(_ surface: SurfaceID, id: Int, accept: Bool, text: String) async throws {
        try await requirePersonMayAct(surface)
        let page = try await ensureLive(surface)
        state.withLock { $0.kernel }?.control(["op": "dialog", "page": JSON(page.kernelPage), "id": JSON(id), "accept": JSON(accept), "text": JSON(text)])
    }

    public func configure(_ surface: SurfaceID, width: Int?, height: Int?, scale: Double?, zoom: Double?) async throws {
        let page = try await ensureLive(surface)
        if width == nil && height == nil && scale == nil && zoom == nil {
            try await resetViewportOverrideForPerson(surface)
            return
        }
        let hasOverride = page.state.withLock { $0.viewportOverride != nil }
        if hasOverride && (width != nil || height != nil) {
            let updatedBase = page.state.withLock { state -> (width: Int, height: Int, scale: Double) in
                var base = state.preOverrideSize ?? (state.width, state.height, state.scale)
                if let width, width >= 200, width <= 3840 { base.width = width }
                if let height, height >= 200, height <= 2400 { base.height = height }
                if let scale, scale >= 1, scale <= 3 { base.scale = scale }
                state.preOverrideSize = base
                return base
            }
            recordKnownViewport(for: page.threadID, width: updatedBase.width, height: updatedBase.height, scale: updatedBase.scale)
            return
        }
        if zoom == nil, let thread = page.threadID, state.withLock({ $0.acting.contains(thread) }) {
            state.withLock { $0.deferredResizes[surface] = (width, height, scale) }
            return
        }
        let size = page.state.withLock { state -> (Int, Int, Double) in
            if let width, width >= 200, width <= 3840 { state.width = width }
            if let height, height >= 200, height <= 2400 { state.height = height }
            if let scale, scale >= 1, scale <= 3 { state.scale = scale }
            return (state.width, state.height, state.scale)
        }
        if !hasOverride {
            recordKnownViewport(for: page.threadID, width: size.0, height: size.1, scale: size.2)
        }
        let kernel = state.withLock { $0.kernel }
        kernel?.control(["op": "resize", "page": JSON(page.kernelPage), "width": JSON(size.0), "height": JSON(size.1), "scale": JSON(size.2)])
        if let zoom { kernel?.control(["op": "zoom", "page": JSON(page.kernelPage), "level": JSON(zoom)]) }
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

    func requirePersonMayAct(_ surface: SurfaceID) async throws {
        guard let record = await processor.read({ $0.browserPages[surface] }), record.status == .open else {
            throw DomainError("browser.page_closed", ["page": surface.rawValue])
        }
        if let thread = record.threadID, await processor.read({ $0.browserSpaces[thread]?.controller }) == .agent(thread) {
            throw DomainError("browser.agent_in_control", ["thread": thread.rawValue])
        }
    }

    /// A person's input. It takes effect only when no agent holds the space (§5.5).
    public func input(_ surface: SurfaceID, _ events: [HumanInput], device: DeviceID?) async {
        guard let page = live(surface), let record = await processor.read({ $0.browserPages[surface] }) else { return }
        if let thread = record.threadID, await processor.read({ $0.browserSpaces[thread]?.controller }) == .agent(thread) { return }
        page.state.withLock { $0.humanActiveUntil = .now + humanQuiet }
        reconcileViewers(page)
        await noteHumanInput(surface, device: device)
        await dispatchHumanInput(page, events)
    }

    /// T2/T3: input while no one held the space takes implicit control until 2 s of quiet.
    func noteHumanInput(_ surface: SurfaceID, device: DeviceID?) async {
        guard let thread = await processor.read({ $0.browserPages[surface]?.threadID }) else { return }
        let controller = await processor.read { $0.browserSpaces[thread]?.controller }
        let touched = await processor.read { $0.browserPages[surface]?.humanTouched } ?? true
        if controller == nil || controller == BrowserController.none || !touched || (controller.map { if case .human(nil, .handoff) = $0 { true } else { false } } ?? false) {
            _ = try? await processor.submit(.browser(.humanInput(page: surface, device: device)))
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

    public func control(thread: ThreadID, action: String, activePage: SurfaceID?, device: DeviceID?) async throws {
        switch action {
        case "takeover":
            _ = state.withLock { $0.cancelled.insert(thread) }
            abortRecording(for: thread, reason: "control_taken")
            await setHumanControlled(true, in: thread)
            _ = try await processor.submit(.browser(.takeover(thread: thread, device: device)))
            await advanceFloors(in: thread)
        case "return":
            await advanceFloors(in: thread)
            _ = try await processor.submit(.browser(.handBack(thread: thread, device: device, activePage: activePage)))
            await syncHumanControlled(in: thread)
        case "end":
            _ = state.withLock { $0.cancelled.insert(thread) }
            abortRecording(for: thread, reason: "space_ended")
            await setHumanControlled(true, in: thread)
            await advanceFloors(in: thread)
            _ = try await processor.submit(.browser(.end(thread: thread, device: device)))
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

    public func viewerGone(thread: ThreadID, device: DeviceID?) async {
        await advanceFloors(in: thread)
        _ = try? await processor.submit(.browser(.viewerGone(thread: thread, device: device)))
        await advanceFloors(in: thread)
        await syncHumanControlled(in: thread)
    }

    public func adopt(_ surface: SurfaceID, thread: ThreadID) async throws {
        _ = try await processor.submit(.browser(.adopt(page: surface, thread: thread)))
    }

    public func liveState(_ surface: SurfaceID) -> PageLiveState? { live(surface)?.liveState() }
}
