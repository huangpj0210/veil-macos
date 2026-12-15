import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

extension BrowserService {
    // MARK: Kernel

    func kernel() async throws -> BrowserKernel {
        while state.withLock({ $0.clearingSiteData > 0 && !$0.stopping }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        if let kernel = state.withLock({ $0.stopping ? nil : $0.kernel }), kernel.process.exitStatus == nil { return kernel }
        if let dead = state.withLock({ $0.stopping ? nil : $0.kernel }), let status = dead.process.exitStatus {
            kernelExited(status, kernelStamp: dead.process.stamp)
        }
        guard let configuration, configuration.isInstalled else { throw KernelError.notInstalled }
        let task: Task<BrowserKernel, any Error> = try state.withLock { state in
            guard !state.stopping else { throw KernelError.launchFailed }
            guard state.clearingSiteData == 0 else { throw KernelError.launchFailed }
            if let launching = state.launching { return launching }
            let launching = Task<BrowserKernel, any Error> { [weak self] in
                guard let self else { throw KernelError.launchFailed }
                return try await BrowserKernel.launch(configuration, handlers: KernelHandlers(
                    event: { [weak self] event, stamp in self?.kernelEvent(event, kernelStamp: stamp) },
                    devtools: { [weak self] page, data, stamp in
                        guard let live = self?.state.withLock({ $0.byKernel[State.KernelPageKey(stamp: stamp, page: page)] }) else { return }
                        live.driver.channel.receive(data)
                    },
                    video: { [weak self] frame, stamp in self?.video(frame, kernelStamp: stamp) },
                    exited: { [weak self] status, stamp in self?.kernelExited(status, kernelStamp: stamp) }),
                    environment: environment(), started: processStarted)
            }
            state.launching = launching
            return launching
        }
        do {
            let kernel = try await task.value
            let accepted = state.withLock { state -> Bool in
                state.launching = nil
                guard !state.stopping, state.clearingSiteData == 0, kernel.process.exitStatus == nil else { return false }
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

    func kernelExited(_ status: Int32, kernelStamp: ProcessStamp) {
        let (pages, waiters, cursorWaiters, stopping, matched) = state.withLock {
            state -> ([LivePage], [CheckedContinuation<Bool, Never>], [State.CursorWaiter], Bool, Bool) in
            let kernelMatches = state.kernel?.process.stamp == kernelStamp
            let pageKeys = state.pages.compactMap { $0.value.kernelStamp == kernelStamp ? $0.key : nil }
            let createKeys = state.creating.compactMap { $0.value.kernelStamp == kernelStamp ? $0.key : nil }
            let cursorKeys = state.cursorWaiters.compactMap { $0.value.kernelStamp == kernelStamp ? $0.key : nil }
            let matched = kernelMatches || !pageKeys.isEmpty || !createKeys.isEmpty || !cursorKeys.isEmpty
            guard matched else { return ([], [], [], state.stopping, false) }

            if kernelMatches { state.kernel = nil }
            let pages = pageKeys.compactMap { state.pages.removeValue(forKey: $0) }
            let kernelIDs = state.byKernel.compactMap { $0.value.kernelStamp == kernelStamp ? $0.key : nil }
            for id in kernelIDs { state.byKernel[id] = nil }
            let waiters = createKeys.compactMap { state.creating.removeValue(forKey: $0)?.continuation }
            let cursorWaiters = cursorKeys.compactMap { state.cursorWaiters.removeValue(forKey: $0) }
            return (pages, waiters, cursorWaiters, state.stopping, true)
        }
        guard matched else { return }
        abortAllRecordings(reason: "engine_restarted")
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
        let (kernel, launching, busID, timers, waiters, cursorWaiters, presentWatchers, pages) = state.withLock {
            state -> (BrowserKernel?, Task<BrowserKernel, any Error>?, UUID?, [Task<Void, Never>], [State.CreateWaiter], [State.CursorWaiter], [AsyncStream<PresentState>.Continuation], [LivePage]) in
            state.stopping = true
            let timers = Array(state.idleTimers.values)
            let waiters = Array(state.creating.values)
            let cursorWaiters = Array(state.cursorWaiters.values)
            let presentWatchers = state.presentWatchers.values.flatMap { Array($0.values) }
            let pages = Array(state.pages.values)
            let launching = state.launching
            let busID = state.busID
            state.idleTimers = [:]
            state.creating = [:]
            state.cursorWaiters = [:]
            state.presentWatchers = [:]
            state.pages = [:]
            state.byKernel = [:]
            state.materializing = [:]
            state.launching = nil
            state.busID = nil
            return (state.kernel, launching, busID, timers, waiters, cursorWaiters, presentWatchers, pages)
        }
        if let busID { processor.bus.unsubscribe(busID) }
        launching?.cancel()
        for timer in timers { timer.cancel() }
        for waiter in waiters { waiter.continuation.resume(returning: false) }
        for waiter in cursorWaiters { waiter.continuation.resume() }
        for watcher in presentWatchers { watcher.finish() }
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

    /// A live page whose owning kernel is still running. A just-exited kernel can
    /// leave a brief zombie entry here until its stdout reader delivers the exit callback.
    func usableLive(_ surface: SurfaceID) -> LivePage? {
        guard let page = live(surface) else { return nil }
        if let kernel = state.withLock({ $0.kernel }), kernel.process.stamp == page.kernelStamp {
            guard let status = kernel.process.exitStatus else { return page }
            kernelExited(status, kernelStamp: kernel.process.stamp)
        } else {
            kernelExited(0, kernelStamp: page.kernelStamp)
        }
        return nil
    }

    /// The kernel generation that owns this page, or nil once that generation has exited.
    func kernel(for page: LivePage) -> BrowserKernel? {
        state.withLock { state in
            guard let kernel = state.kernel, kernel.process.stamp == page.kernelStamp, kernel.process.exitStatus == nil else { return nil }
            return kernel
        }
    }

    /// Creates the page in the kernel and prepares its DevTools session.
    @discardableResult
    func materialize(_ surface: SurfaceID, url: String, consoleCapture: Bool, policy: JSON, threadID: ThreadID? = nil,
                     incognito: Bool = false, profile: String? = nil, initialSize: (width: Int, height: Int, scale: Double)? = nil) async throws -> LivePage {
        enum Start {
            case existing(LivePage)
            case task(Task<LivePage, any Error>)
        }
        let start = state.withLock { state -> Start in
            if let inFlight = state.materializing[surface] { return .task(inFlight) }
            if let existing = state.pages[surface] { return .existing(existing) }
            let launching = Task<LivePage, any Error> {
                try await performMaterialize(surface, url: url, consoleCapture: consoleCapture, policy: policy, threadID: threadID,
                                             incognito: incognito, profile: profile, initialSize: initialSize)
            }
            state.materializing[surface] = launching
            return .task(launching)
        }
        switch start {
        case let .existing(page):
            return page
        case let .task(task):
            defer { state.withLock { _ = $0.materializing.removeValue(forKey: surface) } }
            return try await task.value
        }
    }

    private func performMaterialize(_ surface: SurfaceID, url: String, consoleCapture: Bool, policy: JSON, threadID: ThreadID?,
                                    incognito: Bool, profile: String?, initialSize: (width: Int, height: Int, scale: Double)?) async throws -> LivePage {
        if let existing = usableLive(surface) { return existing }
        let kernel = try await kernel()
        let id = state.withLock { state -> Int in
            defer { state.nextKernelPage += 1 }
            return state.nextKernelPage
        }
        let channel = DevToolsChannel(page: id) { [weak kernel] data in kernel?.devtools(page: id, data) }
        let page = LivePage(surface: surface, kernelPage: id, threadID: threadID, incognito: incognito, driver: PageDriver(page: id, channel: channel),
                            kernelStamp: kernel.process.stamp)
        if let initialSize, let size = clampedViewport(width: initialSize.width, height: initialSize.height, scale: initialSize.scale) {
            page.state.withLock { $0.viewport = size }
        }
        state.withLock { state in
            state.pages[surface] = page
            state.byKernel[State.KernelPageKey(stamp: kernel.process.stamp, page: id)] = page
            if let threadID, let space = state.spaces[threadID] {
                page.driver.setHumanControlled(space.controller.isExplicitHuman || space.waitingHandback)
            }
            state.floors[surface] = state.floors[surface] ?? page.driver.currentSeq
        }
        let size = page.size
        let cleanProfile = BrowserSettingsStore.sanitizeProfile(profile)
        if !incognito, let cleanProfile { settingsStore.registerProfile(cleanProfile) }
        let resolvedProfile = incognito ? "ephemeral-\(surface.rawValue)" : (cleanProfile ?? "default")
        let downloads = resolvedDownloadsDirectory(forSurface: surface)
        let created = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            state.withLock { $0.creating[id] = State.CreateWaiter(kernelStamp: kernel.process.stamp, continuation: continuation) }
            kernel.control(["op": "create", "page": JSON(id), "url": JSON(url), "width": JSON(size.width), "height": JSON(size.height),
                            "scale": JSON(size.scale), "profile": JSON(resolvedProfile), "downloads": JSON(downloads), "policy": policy])
            Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.state.withLock { $0.creating.removeValue(forKey: id) }?.continuation.resume(returning: false)
            }
        }
        guard created else {
            state.withLock { state in
                if state.pages[surface] === page { state.pages[surface] = nil }
                let key = State.KernelPageKey(stamp: page.kernelStamp, page: id)
                if state.byKernel[key] === page { state.byKernel[key] = nil }
            }
            channel.close()
            throw KernelError.launchFailed
        }
        await page.driver.start(consoleCapture: consoleCapture)
        let stillLive = state.withLock { state in
            state.pages[surface] === page && state.byKernel[State.KernelPageKey(stamp: kernel.process.stamp, page: id)] === page
                && kernel.process.exitStatus == nil
        }
        guard stillLive else {
            if let status = kernel.process.exitStatus {
                kernelExited(status, kernelStamp: kernel.process.stamp)
            }
            channel.close()
            throw KernelError.launchFailed
        }
        Task.detached { [weak self, weak page] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, let page else { return }
            self.reconcileViewers(page)
        }
        return page
    }

    /// Closing from the engine detaches the kernel mapping, so there will be
    /// no later "closed" callback to settle prompts or discard per-tab state.
    func pageDidClose(_ surface: SurfaceID) async {
        abortRecording(forSurface: surface, reason: "page_closed")
        if let page = live(surface) { closeInKernel(page) }
        state.withLock { $0.floors[surface] = nil }
        await settlePermissionRequests(for: surface)
    }

    func closeInKernel(_ page: LivePage) {
        state.withLock { state in
            if state.pages[page.surface] === page { state.pages[page.surface] = nil }
            let key = State.KernelPageKey(stamp: page.kernelStamp, page: page.kernelPage)
            if state.byKernel[key] === page { state.byKernel[key] = nil }
        }
        if let kernel = state.withLock({ $0.kernel }), kernel.process.stamp == page.kernelStamp {
            kernel.control(["op": "close", "page": JSON(page.kernelPage)])
        }
        page.driver.channel.close()
        let watchers = page.state.withLock { state -> [AsyncStream<WatchEvent>.Continuation] in
            state.closed = true
            defer { state.watchers = [:] }
            return Array(state.watchers.values)
        }
        watchers.forEach { $0.finish() }
    }

    private func kernelEvent(_ event: JSON, kernelStamp: ProcessStamp) {
        guard let name = event["ev"]?.string, let id = event["page"]?.int else { return }
        if name == "created" || name == "createFailed" {
            let waiter = state.withLock { state -> State.CreateWaiter? in
                guard state.creating[id]?.kernelStamp == kernelStamp else { return nil }
                return state.creating.removeValue(forKey: id)
            }
            if let waiter {
                waiter.continuation.resume(returning: name == "created")
                return
            }
            if name == "created", event["opener"]?.int == nil,
               let kernel = state.withLock({ $0.kernel }), kernel.process.stamp == kernelStamp {
                kernel.control(["op": "close", "page": JSON(id)])
            }
            if name == "created", let opener = event["opener"]?.int {
                // Register synchronously so the opener's receipt can name the page (§7.1.4).
                enum PopupGate { case reject, accept(LivePage, LivePage) }
                let gate: PopupGate = state.withLock { state in
                    guard let parent = state.byKernel[State.KernelPageKey(stamp: kernelStamp, page: opener)] else { return .reject }
                    if let thread = parent.threadID {
                        let liveCount = state.pages.values.filter { $0.threadID == thread }.count
                        guard liveCount < Self.pageBudget else { return .reject }
                    }
                    guard let kernel = state.kernel, kernel.process.stamp == kernelStamp else { return .reject }
                    let channel = DevToolsChannel(page: id) { [weak kernel] data in kernel?.devtools(page: id, data) }
                    let page = LivePage(surface: SurfaceID.make(), kernelPage: id, threadID: parent.threadID, incognito: parent.incognito,
                                        driver: PageDriver(page: id, channel: channel), kernelStamp: parent.kernelStamp)
                    let size = parent.size
                    page.state.withLock { $0.viewport = size }
                    state.pages[page.surface] = page
                    state.byKernel[State.KernelPageKey(stamp: kernelStamp, page: id)] = page
                    return .accept(parent, page)
                }
                switch gate {
                case .reject:
                    if let kernel = state.withLock({ $0.kernel }), kernel.process.stamp == kernelStamp {
                        kernel.control(["op": "close", "page": JSON(id)])
                    }
                case let .accept(parent, page):
                    parent.driver.openedPage(id, url: event["url"]?.string ?? "")
                    Task.detached { [weak self] in await self?.adoptPopup(page, parent: parent, url: event["url"]?.string ?? "") }
                }
            }
            return
        }
        guard let page = state.withLock({ $0.byKernel[State.KernelPageKey(stamp: kernelStamp, page: id)] }) else { return }
        page.driver.handleKernel(event)
        switch name {
        case "address", "title":
            let surface = page.surface
            let url = name == "address" ? event["url"]?.string : nil
            let title = name == "title" ? event["title"]?.string : nil
            if !page.incognito {
                if let url, !url.isEmpty { dataStore.recordVisit(url: url, title: page.driver.title) }
                if let title, !title.isEmpty { dataStore.updateTitle(url: page.driver.url, title: title) }
            }
            Task.detached { [weak self] in _ = try? await self?.processor.submit(.browser(.pageUpdated(page: surface, url: url, title: title))) }
            page.broadcast(.page(page.liveState()))
        case "download":
            if !page.incognito { recordKernelDownload(page: page, event: event) }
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
        case "authRequired":
            let authHost = event["host"]?.string ?? ""
            Task.detached { [weak self] in await self?.automaticHandoff(page: page, reason: "signin", note: authHost) }
        case "certificateError":
            let raw = event["url"]?.string ?? ""
            let certHost = URL(string: raw)?.host ?? raw
            Task.detached { [weak self] in await self?.automaticHandoff(page: page, reason: "confirmation", note: certHost) }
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
            if shouldReload, let kernel = state.withLock({ $0.kernel }), kernel.process.stamp == page.kernelStamp {
                kernel.control(["op": "reload", "page": JSON(page.kernelPage)])
            }
        case "closed":
            let stopping = state.withLock { state -> Bool in
                if state.pages[page.surface] === page { state.pages[page.surface] = nil }
                let key = State.KernelPageKey(stamp: page.kernelStamp, page: page.kernelPage)
                if state.byKernel[key] === page { state.byKernel[key] = nil }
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
        _ = try? await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: page.surface, threadID: thread, origin: origin, openedBy: parent.surface, url: url, incognito: parent.incognito))))
        let humanControlled = space.map { $0.controller.isExplicitHuman || $0.waitingHandback } ?? false
        page.driver.setHumanControlled(humanControlled)
        if humanControlled {
            state.withLock { $0.floors[page.surface] = page.driver.currentSeq }
        }
        await page.driver.start(consoleCapture: false)
        reconcileViewers(page)
    }

    private func video(_ frame: KernelVideoFrame, kernelStamp: ProcessStamp) {
        guard let page = state.withLock({ $0.byKernel[State.KernelPageKey(stamp: kernelStamp, page: frame.page)] }) else { return }
        page.state.withLock { state in
            if frame.isConfig { state.lastConfig = frame } else if frame.isKeyframe { state.lastKeyframe = frame }
        }
        page.broadcastVideo(frame)
    }

}
