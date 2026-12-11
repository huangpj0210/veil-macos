import Foundation
import VeilEngine
import VeilProtocol

/// A tool's answer: structured JSON, model-facing text (a snapshot or guidance),
/// an optional image, and an optional embedded MCP resource (e.g. a recorded `.mp4`).
public struct BrowserToolResult: Sendable {
    public struct EmbeddedResource: Sendable {
        public var uri: String
        public var mimeType: String
        public var data: Data

        public init(uri: String, mimeType: String, data: Data) {
            self.uri = uri
            self.mimeType = mimeType
            self.data = data
        }
    }

    public var json: JSON
    public var text: String?
    public var image: Data?
    public var resource: EmbeddedResource?
    public var isError: Bool

    public init(_ json: JSON, text: String? = nil, image: Data? = nil, resource: EmbeddedResource? = nil, isError: Bool = false) {
        self.json = json
        self.text = text
        self.image = image
        self.resource = resource
        self.isError = isError
    }

    static func failure(_ code: String, _ details: [String: JSON] = [:], snapshot: String? = nil) -> BrowserToolResult {
        var error = details
        error["code"] = JSON(code)
        var body: [String: JSON] = ["ok": false, "error": .object(error)]
        if let snapshot { body["snapshot"] = JSON(snapshot) }
        return BrowserToolResult(.object(body), text: BrowserCatalog.guidance(code), isError: true)
    }
}

extension BrowserService {
    static let pageBudget = 8

    private func sanitizeFailure(_ thread: ThreadID, _ fallback: @autoclosure () -> BrowserToolResult) async -> BrowserToolResult {
        do {
            try await assertAgentMayReturn(thread)
        } catch let stop as Refusal {
            return stop.result
        } catch {}
        return fallback()
    }

    /// Runs a tool for a thread's agent (architecture §8.6). Unknown tools and
    /// bad arguments come back as `invalid_argument` with the expected form.
    public func callTool(_ name: String, arguments: JSON, thread: ThreadID, inlineVideoResource: Bool = false) async -> BrowserToolResult {
        guard BrowserCatalog.tools.contains(where: { $0.name == name }) else { return .failure("invalid_argument", ["field": "tool"]) }
        do {
            try await ensureAccess(thread)
        } catch let failure as StepFailure {
            return await sanitizeFailure(thread, .failure(failure.code, failure.details))
        } catch {
            return await sanitizeFailure(thread, .failure("engine_unavailable"))
        }
        guard isAvailable else { return .failure("engine_unavailable") }
        do {
            return try await gate(thread).run {
                try await assertAgentMayReturn(thread)
                return switch name {
                case "veil_browser_open": try await open(thread, arguments)
                case "veil_browser_navigate": try await navigate(thread, arguments)
                case "veil_browser_pages": try await pagesTool(thread, arguments)
                case "veil_browser_snapshot": try await snapshotTool(thread, arguments)
                case "veil_browser_act": try await act(thread, arguments, inlineVideoResource: inlineVideoResource)
                case "veil_browser_screenshot": try await screenshot(thread, arguments)
                case "veil_browser_record": try await recordTool(thread, arguments, inlineVideoResource: inlineVideoResource)
                case "veil_browser_console": try await console(thread, arguments)
                case "veil_browser_handoff": try await handoff(thread, arguments)
                case "veil_browser_finish": try await finish(thread, arguments)
                case "veil_browser_query": try await queryTool(thread, arguments)
                case "veil_browser_inspect": try await inspectTool(thread, arguments)
                case "veil_browser_viewport": try await viewportTool(thread, arguments)
                case "veil_browser_present": try await presentTool(thread, arguments)
                case "veil_browser_clipboard": try await clipboardTool(thread, arguments)
                case "veil_browser_assets": try await assetsTool(thread, arguments)
                case "veil_browser_read": try await readTool(thread, arguments)
                case "veil_browser_webmcp": try await webmcpTool(thread, arguments)
                default: try await eval(thread, arguments)
                }
            }
        } catch let stop as Refusal {
            return stop.result
        } catch let failure as StepFailure {
            return await sanitizeFailure(thread, .failure(failure.code, failure.details))
        } catch is KernelError {
            return await sanitizeFailure(thread, .failure("engine_unavailable"))
        } catch let error as CDPError {
            return await sanitizeFailure(thread, .failure(error == .dialogOpen ? "dialog_open" : "page_unresponsive"))
        } catch let error as DomainError {
            return await sanitizeFailure(thread, .failure(error.code == "browser.page_closed" ? "page_closed" : "invalid_argument", error.args.mapValues { JSON.string($0) }))
        } catch {
            return await sanitizeFailure(thread, .failure("page_unresponsive"))
        }
    }

    struct Refusal: Error { var result: BrowserToolResult }

    // MARK: Control

    /// Read-only tools need no control, but nothing is readable while a person
    /// holds the space explicitly, during handback, nor after the task ended in this turn (§4.5.5).
    func allowRead(_ thread: ThreadID) async throws {
        try await assertAgentMayReturn(thread)
    }

    func assertAgentMayReturn(_ thread: ThreadID, requireAgent: Bool = false) async throws {
        let (space, turn) = await processor.read { ($0.browserSpaces[thread], $0.threads[thread]?.activeTurnID) }
        guard let space else {
            if requireAgent { throw await refuse(thread, "browser.control_taken", nil) }
            return
        }
        if space.lifecycle == .ended, let ended = space.endedTurnID, ended == turn { throw await refuse(thread, "browser.space_ended", space) }
        if space.controller.isExplicitHuman || space.waitingHandback { throw await refuse(thread, "browser.control_taken", space) }
        if requireAgent, space.controller != .agent(thread) { throw await refuse(thread, "browser.control_taken", space) }
    }

    /// T1, waiting out a person's implicit control within the call's limit (T4).
    @discardableResult
    func acquire(_ thread: ThreadID, deadline: ContinuousClock.Instant) async throws -> BrowserSpaceRecord {
        while true {
            do {
                _ = try await processor.submit(.browser(.acquire(thread: thread)))
                guard let space = await processor.read({ $0.browserSpaces[thread] }) else { throw StepFailure("page_unresponsive") }
                if space.controller.isExplicitHuman || space.waitingHandback {
                    throw await refuse(thread, "browser.control_taken", space)
                }
                guard space.controller == .agent(thread) else {
                    guard ContinuousClock.now < deadline else { throw StepFailure("human_active") }
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                state.withLock { _ = $0.cancelled.remove(thread) }
                return space
            } catch let error as DomainError where error.code == "browser.human_active" {
                guard ContinuousClock.now < deadline else { throw StepFailure("human_active") }
                try await Task.sleep(for: .milliseconds(200))
            } catch let error as DomainError where error.code == "browser.control_taken" || error.code == "browser.space_ended" {
                throw await refuse(thread, error.code, await processor.read { $0.browserSpaces[thread] })
            }
        }
    }

    func refuse(_ thread: ThreadID, _ code: String, _ space: BrowserSpaceRecord?) async -> Refusal {
        let (latestSpace, activeTurnID) = await processor.read { ($0.browserSpaces[thread], $0.threads[thread]?.activeTurnID) }
        let resolvedSpace = latestSpace ?? space
        let shouldRecord: Bool
        if code == "browser.control_taken" {
            shouldRecord = resolvedSpace?.controller.isExplicitHuman == true || resolvedSpace?.waitingHandback == true
        } else {
            shouldRecord = activeTurnID != nil
        }
        if shouldRecord {
            _ = try? await processor.submit(.browser(.refused(thread: thread, code: code)))
        }
        let short = code == "browser.control_taken" ? "control_taken" : "space_ended"
        var details: [String: JSON] = [:]
        if short == "control_taken", let resolvedSpace, case let .human(_, hold) = resolvedSpace.controller {
            details["hold"] = JSON(hold.rawValue)
            details["since"] = JSON(ISO8601DateFormatter().string(from: resolvedSpace.since))
        }
        // A hard stop carries the code and one sentence, nothing from the page (§4.5.5).
        return Refusal(result: .failure(short, details))
    }

    // MARK: Pages

    func spacePages(_ thread: ThreadID) async -> [BrowserPageRecord] {
        await processor.read { state in
            state.browserPages.values.filter { $0.threadID == thread && $0.status == .open }.sorted { ($0.label?.count ?? 0, $0.label ?? "") < ($1.label?.count ?? 0, $1.label ?? "") }
        }
    }

    func pageList(_ pages: [BrowserPageRecord], active: SurfaceID? = nil) -> JSON {
        .array(pages.map { page in
            var entry: [String: JSON] = ["page": JSON(page.label ?? ""), "title": JSON(page.title), "url": JSON(page.url), "origin": JSON(page.origin.rawValue)]
            if let mark = page.lifecycleMark { entry["mark"] = JSON(mark.rawValue) }
            if page.ephemeral { entry["ephemeral"] = true }
            if page.id == active { entry["active"] = true }
            return .object(entry)
        })
    }

    /// The page a call names, or the most recently used one.
    func target(_ thread: ThreadID, _ arguments: JSON) async throws -> (BrowserPageRecord, LivePage) {
        try await assertAgentMayReturn(thread)
        let pages = await spacePages(thread)
        let record: BrowserPageRecord?
        if let rawPage = arguments["page"], !rawPage.isNull {
            guard let label = rawPage.string else {
                throw StepFailure("invalid_argument", ["field": "page", "expected": "a page label string"])
            }
            record = pages.first { $0.label == label }
        } else {
            record = pages.max { $0.updatedAt < $1.updatedAt }
        }
        guard let record else {
            try await assertAgentMayReturn(thread)
            throw StepFailure("page_closed", ["pages": pageList(pages)])
        }
        return (record, try await ensureLive(record.id))
    }

    func header(_ thread: ThreadID, page: BrowserPageRecord, epoch: UInt64) async -> String {
        let pages = await spacePages(thread)
        let list = pages.map { other in
            let label = other.label ?? "?"
            return other.id == page.id ? label + "*" : label + (other.title.isEmpty ? "" : " " + SnapshotBuilder.quote(String(other.title.prefix(40))))
        }.joined(separator: ", ")
        return "[\(page.label ?? "?") \(SnapshotBuilder.quote(String(page.title.prefix(80)))) | pages: \(list) | epoch \(epoch)]"
    }

    func snapshotText(_ thread: ThreadID, page: BrowserPageRecord, live: LivePage, options: SnapshotOptions, epoch: UInt64) async throws -> String {
        try await snapshotRendered(thread, page: page, live: live, options: options, epoch: epoch, diff: false).text
    }

    /// BRW-07: loopback, declared and approved sites; anything at full access.
    func checkSite(_ url: String, thread: ThreadID) async throws {
        try await checkSiteWithSettings(url, thread: thread)
    }

    // MARK: Tools

    func open(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        let deadline = ContinuousClock.now + .seconds(60)
        if let rawArg = arguments["url"], !rawArg.isNull, rawArg.string == nil {
            throw StepFailure("invalid_argument", ["field": "url", "expected": "a string URL"])
        }
        let lifecycle = arguments["lifecycle"]?.string ?? "default"
        guard ["default", "ephemeral", "deliverable", "handoff"].contains(lifecycle) else {
            throw StepFailure("invalid_argument", ["field": "lifecycle", "expected": "default, ephemeral, deliverable or handoff"])
        }
        let showPanel = arguments["show"]?.bool
        let raw = arguments["url"]?.string ?? ""
        let url = raw.isEmpty ? "about:blank" : (Self.normalizedURL(raw) ?? raw)
        try await checkSite(url, thread: thread)
        let pages = await spacePages(thread)
        guard pages.count < Self.pageBudget else { throw StepFailure("page_budget_reached", ["pages": pageList(pages)]) }
        let space = try await acquire(thread, deadline: deadline)
        let surface = SurfaceID.make()
        _ = try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: surface, threadID: thread, origin: .agent, url: url,
                                                                            ephemeral: lifecycle == "ephemeral"))))
        if lifecycle == "deliverable" || lifecycle == "handoff" {
            let mark: PageLifecycleMark = lifecycle == "deliverable" ? .deliverable : .handoff
            _ = try? await processor.submit(.browser(.markPage(page: surface, mark: mark, ephemeral: nil)))
        }
        let capture = await consoleCapture(url, thread: thread)
        let live = try await materialize(surface, url: "about:blank", consoleCapture: capture, policy: await policy(for: thread, controller: space.controller),
                                         threadID: thread, initialSize: resolvedInitialViewport(for: thread))
        beginPageActivity(thread, on: live, space: space)
        defer { endPageActivity(thread, on: live) }
        var receipt: [String: JSON] = [:]
        if url != "about:blank" {
            let isCancelled: @Sendable () -> Bool = { [weak self] in self?.state.withLock { $0.cancelled.contains(thread) } ?? true }
            do {
                receipt = try await load(live, url: url, waitUntil: "load", isCancelled: isCancelled)
            } catch is ActionCancelled {
                throw await refuse(thread, "browser.control_taken", await processor.read { $0.browserSpaces[thread] })
            }
        }
        guard let record = await processor.read({ $0.browserPages[surface] }) else { throw StepFailure("page_closed") }
        if let showPanel { await setPresent(showPanel, thread: thread, surface: surface) }
        try await assertAgentMayReturn(thread, requireAgent: true)
        let snapshot = try await snapshotText(thread, page: record, live: live, options: SnapshotOptions(), epoch: space.epoch)
        let webmcpNotice = await checkWebMcpChanged(live: live, pageLabel: record.label ?? "")
        try await assertAgentMayReturn(thread, requireAgent: true)
        var out: [String: JSON] = ["ok": true, "page": JSON(record.label ?? ""), "epoch": JSON(Int(space.epoch)),
                                   "navigation": .object(receipt), "snapshot": JSON(snapshot)]
        if let webmcpNotice { out["notices"] = .array([webmcpNotice]) }
        return BrowserToolResult(.object(out), text: snapshot)
    }

    func consoleCapture(_ url: String, thread: ThreadID) async -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        if Self.isLoopbackHost(host) { return true }
        guard let context = await context(thread) else { return false }
        return Self.siteMatches(host, declared: context.declaredSites)
    }

    /// Loads a URL and waits for the load state; an uncommitted navigation is stopped at the limit so the page stays usable (§7.1.6).
    func load(_ live: LivePage, url: String, waitUntil: String, limit: Duration = .seconds(15), isCancelled: @Sendable () -> Bool = { false }) async throws -> [String: JSON] {
        if isCancelled() { throw ActionCancelled() }
        let baseline = live.driver.navigationBaseline()
        let before = baseline.mainNavigations
        let startSeq = baseline.seq
        let result: JSON
        do {
            result = try await live.driver.call("Page.navigate", ["url": JSON(url)], timeout: limit)
        } catch CDPError.timeout {
            _ = try? await live.driver.call("Page.stopLoading", timeout: .seconds(2))
            throw StepFailure("page_unresponsive", ["committed": false, "url": JSON(live.driver.url)])
        }
        if let error = result["errorText"]?.string, !error.isEmpty {
            let blocked = live.driver.observations(after: startSeq).contains { if case .navigationBlocked = $0.kind { true } else { false } }
            throw StepFailure(blocked ? "site_not_allowed" : "navigation_failed", ["reason": JSON(error), "url": JSON(url)])
        }
        let targetLoader = result["loaderId"]?.string
        let expectation: PageDriver.NavigationExpectation = if let targetLoader, !targetLoader.isEmpty, targetLoader != baseline.loader {
            .loader(targetLoader)
        } else {
            .sameDocument
        }
        try await waitForLoad(live, waitUntil: waitUntil, expectation: expectation, after: baseline, limit: limit, isCancelled: isCancelled)
        return ["url": JSON(live.driver.mainFrame?.url ?? url), "committed": JSON(live.driver.mainNavigations > before || result["loaderId"] != nil)]
    }

    func waitForLoad(_ live: LivePage, waitUntil: String, expectation: PageDriver.NavigationExpectation,
                     after baseline: PageDriver.NavigationBaseline, limit: Duration,
                     isCancelled: @Sendable () -> Bool = { false }) async throws {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if isCancelled() { throw ActionCancelled() }
            let progress = live.driver.navigationProgress(waitUntil: waitUntil, expectation: expectation, after: baseline)
            if progress.ready { return }
            if live.driver.dialog != nil { return }
            try await Task.sleep(for: .milliseconds(50))
            if isCancelled() { throw ActionCancelled() }
        }
        let progress = live.driver.navigationProgress(waitUntil: waitUntil, expectation: expectation, after: baseline)
        if progress.ready || live.driver.dialog != nil { return }
        let currentURL = live.driver.mainFrame?.url ?? live.driver.url
        if !progress.committed {
            _ = try? await live.driver.call("Page.stopLoading", timeout: .seconds(2))
            throw StepFailure("page_unresponsive", ["committed": false, "url": JSON(currentURL)])
        }
        throw StepFailure("timeout", ["waitUntil": JSON(waitUntil), "committed": true, "url": JSON(currentURL), "title": JSON(live.driver.title)])
    }

    func navigate(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        let deadline = ContinuousClock.now + .seconds(60)
        let action: String?
        if let rawAction = arguments["action"], !rawAction.isNull {
            guard let value = rawAction.string, ["back", "forward", "reload"].contains(value) else {
                throw StepFailure("invalid_argument", ["field": "action", "expected": "back, forward or reload"])
            }
            action = value
        } else {
            action = nil
        }
        if let rawURL = arguments["url"], !rawURL.isNull, rawURL.string == nil {
            throw StepFailure("invalid_argument", ["field": "url", "expected": "url, or action back, forward or reload"])
        }
        let waitUntil: String
        if let rawWait = arguments["waitUntil"], !rawWait.isNull {
            guard let value = rawWait.string, ["domcontentloaded", "load", "networkidle"].contains(value) else {
                throw StepFailure("invalid_argument", ["field": "waitUntil", "expected": "domcontentloaded, load or networkidle"])
            }
            waitUntil = value
        } else {
            waitUntil = "load"
        }
        var url = arguments["url"]?.string.flatMap { Self.normalizedURL($0) ?? $0 }
        let targetURL: String?
        if action == nil {
            guard let resolved = url, !resolved.isEmpty else {
                throw StepFailure("invalid_argument", ["field": "url", "expected": "url, or action back, forward or reload"])
            }
            targetURL = resolved
        } else {
            targetURL = nil
        }
        let (record, live) = try await target(thread, arguments)
        if let targetURL { try await checkSite(targetURL, thread: thread) }
        let space = try await acquire(thread, deadline: deadline)
        beginPageActivity(thread, on: live, space: space)
        defer { endPageActivity(thread, on: live) }
        let isCancelled: @Sendable () -> Bool = { [weak self] in self?.state.withLock { $0.cancelled.contains(thread) } ?? true }
        var receipt: [String: JSON] = [:]
        do {
            switch action {
            case "reload":
                let baseline = live.driver.navigationBaseline()
                _ = try await live.driver.call("Page.reload", timeout: .seconds(15))
                try await waitForLoad(live, waitUntil: waitUntil, expectation: .newDocument, after: baseline, limit: .seconds(15), isCancelled: isCancelled)
                receipt = ["url": JSON(live.driver.mainFrame?.url ?? live.driver.url)]
            case "back", "forward":
                let history = try await live.driver.call("Page.getNavigationHistory", timeout: .seconds(5))
                let index = (history["currentIndex"]?.int ?? 0) + (action == "back" ? -1 : 1)
                guard let entry = history["entries"]?[index], let id = entry["id"]?.int else { throw StepFailure("navigation_failed", ["reason": "no_history"]) }
                url = entry["url"]?.string
                if let historyURL = url {
                    try await checkSite(historyURL, thread: thread)
                    if isCancelled() { throw ActionCancelled() }
                    try await assertAgentMayReturn(thread, requireAgent: true)
                    await live.driver.setConsoleCapture(await consoleCapture(historyURL, thread: thread))
                }
                if isCancelled() { throw ActionCancelled() }
                try await assertAgentMayReturn(thread, requireAgent: true)
                let baseline = live.driver.navigationBaseline()
                _ = try await live.driver.call("Page.navigateToHistoryEntry", ["entryId": JSON(id)], timeout: .seconds(15))
                try await waitForLoad(live, waitUntil: waitUntil, expectation: .historyChange, after: baseline, limit: .seconds(15), isCancelled: isCancelled)
                receipt = ["url": JSON(url ?? live.driver.mainFrame?.url ?? live.driver.url)]
            default:
                guard let targetURL else {
                    throw StepFailure("invalid_argument", ["field": "url", "expected": "url, or action back, forward or reload"])
                }
                await live.driver.setConsoleCapture(await consoleCapture(targetURL, thread: thread))
                receipt = try await load(live, url: targetURL, waitUntil: waitUntil, isCancelled: isCancelled)
            }
        } catch is ActionCancelled {
            throw await refuse(thread, "browser.control_taken", await processor.read { $0.browserSpaces[thread] })
        }
        try await assertAgentMayReturn(thread, requireAgent: true)
        let snapshot = try await snapshotText(thread, page: record, live: live, options: SnapshotOptions(), epoch: space.epoch)
        let webmcpNotice = await checkWebMcpChanged(live: live, pageLabel: record.label ?? "")
        try await assertAgentMayReturn(thread, requireAgent: true)
        var out: [String: JSON] = ["ok": true, "page": JSON(record.label ?? ""), "epoch": JSON(Int(space.epoch)),
                                   "navigation": .object(receipt), "snapshot": JSON(snapshot)]
        if let webmcpNotice { out["notices"] = .array([webmcpNotice]) }
        return BrowserToolResult(.object(out), text: snapshot)
    }

    func pagesTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        var closeLabels: [String] = []
        if let rawClose = arguments["close"], !rawClose.isNull {
            guard let items = rawClose.array else {
                throw StepFailure("invalid_argument", ["field": "close", "expected": "an array of page labels"])
            }
            for item in items {
                guard let label = item.string else {
                    throw StepFailure("invalid_argument", ["field": "close", "expected": "an array of page labels"])
                }
                closeLabels.append(label)
            }
        }
        var pages = await spacePages(thread)
        if arguments["mark"] != nil && !arguments["mark"]!.isNull {
            _ = try await acquire(thread, deadline: .now + .seconds(30))
            try await applyPageLifecycleMarks(thread: thread, arguments: arguments, pages: pages)
            pages = await spacePages(thread)
            try await assertAgentMayReturn(thread, requireAgent: true)
        }
        if !closeLabels.isEmpty {
            try await acquire(thread, deadline: .now + .seconds(30))
            for label in closeLabels {
                try await assertAgentMayReturn(thread, requireAgent: true)
                guard let page = pages.first(where: { $0.label == label }) else { throw StepFailure("page_closed", ["page": JSON(label), "pages": pageList(pages)]) }
                guard page.origin == .agent else { throw StepFailure("invalid_argument", ["field": "close", "expected": "labels of pages you opened; pages people opened stay"]) }
                _ = try await processor.submit(.browser(.pageClosed(page: page.id)))
            }
            pages = await spacePages(thread)
            try await assertAgentMayReturn(thread, requireAgent: true)
        }
        try await assertAgentMayReturn(thread)
        let epoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        let active = pages.max { $0.updatedAt < $1.updatedAt }?.id
        return BrowserToolResult(["ok": true, "epoch": JSON(Int(epoch)), "pages": pageList(pages, active: active)])
    }

    func snapshotTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        var options = SnapshotOptions()
        if let rawScope = arguments["scope"], !rawScope.isNull {
            guard let value = rawScope.string, let scope = SnapshotScope(rawValue: value) else {
                throw StepFailure("invalid_argument", ["field": "scope", "expected": "viewport, page or subtree"])
            }
            options.scope = scope
        }
        if let rawDetail = arguments["detail"], !rawDetail.isNull {
            guard let value = rawDetail.string, let detail = SnapshotDetail(rawValue: value) else {
                throw StepFailure("invalid_argument", ["field": "detail", "expected": "full or interactive"])
            }
            options.detail = detail
        }
        if let rawMax = arguments["maxChars"], !rawMax.isNull {
            guard let max = rawMax.int else {
                throw StepFailure("invalid_argument", ["field": "maxChars", "expected": "an integer"])
            }
            options.maxChars = Swift.max(500, Swift.min(max, 50_000))
        }
        let wantDiff = arguments["diff"]?.bool ?? false
        let includeScreenshot = arguments["includeScreenshot"]?.bool ?? false
        let (record, live) = try await target(thread, arguments)
        if options.scope == .subtree {
            guard let raw = arguments["root"]?.string, case let .ref(ref)? = try? Locator.parse(raw), let key = live.refs.key(for: ref) else {
                throw StepFailure("invalid_argument", ["field": "root", "expected": "a ref such as @12 for scope=subtree"])
            }
            guard live.driver.frame(key.frame)?.loader == key.loader else { throw StepFailure("stale_ref", ["ref": JSON(raw)]) }
            options.root = key
        }
        let epoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        let rendered = try await snapshotRendered(thread, page: record, live: live, options: options, epoch: epoch, diff: wantDiff)
        let imageData: Data? = includeScreenshot ? (try? await captureViewportPNG(live: live)) : nil
        try await assertAgentMayReturn(thread)
        if let current = await processor.read({ $0.browserSpaces[thread] }),
           current.epoch != epoch || current.controller.isExplicitHuman || current.waitingHandback {
            throw await refuse(thread, "browser.control_taken", current)
        }
        var body: [String: JSON] = ["ok": true, "page": JSON(record.label ?? ""), "epoch": JSON(Int(epoch)), "snapshot": JSON(rendered.text)]
        if wantDiff {
            body["diff"] = JSON(rendered.isDiff)
            body["unchanged"] = JSON(rendered.unchanged)
        }
        return BrowserToolResult(.object(body), text: rendered.text, image: imageData)
    }

    func act(_ thread: ThreadID, _ arguments: JSON, inlineVideoResource: Bool = false) async throws -> BrowserToolResult {
        let timeoutSeconds: Int
        if let rawTimeout = arguments["timeoutMs"], !rawTimeout.isNull {
            guard let ms = rawTimeout.int else {
                throw StepFailure("invalid_argument", ["field": "timeoutMs", "expected": "an integer"])
            }
            timeoutSeconds = min(120, max(5, ms / 1000))
        } else {
            timeoutSeconds = 60
        }
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        guard let steps = arguments["steps"]?.array, !steps.isEmpty else { throw StepFailure("invalid_argument", ["field": "steps", "expected": "a non-empty list of steps"]) }
        let providedEpoch: UInt64?
        if let rawEpoch = arguments["epoch"], !rawEpoch.isNull {
            guard let value = rawEpoch.int, value >= 0 else {
                throw StepFailure("invalid_argument", ["field": "epoch", "expected": "a non-negative integer"])
            }
            providedEpoch = UInt64(value)
        } else {
            providedEpoch = nil
        }
        let wantSnapshot: String
        if let rawSnapshot = arguments["snapshot"], !rawSnapshot.isNull {
            guard let value = rawSnapshot.string, ["viewport", "page", "diff", "both", "none"].contains(value) else {
                throw StepFailure("invalid_argument", ["field": "snapshot", "expected": "viewport, page, diff, both or none"])
            }
            wantSnapshot = value
        } else {
            wantSnapshot = "viewport"
        }
        let (record, live) = try await target(thread, arguments)
        let before = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        let space = try await acquire(thread, deadline: deadline)
        func snapshot() async -> (text: String, isDiff: Bool, unchanged: Bool)? {
            guard wantSnapshot != "none" else { return nil }
            let scope: SnapshotScope = wantSnapshot == "page" ? .page : .viewport
            return try? await snapshotRendered(thread, page: record, live: live, options: SnapshotOptions(scope: scope),
                                                 epoch: space.epoch, diff: wantSnapshot == "diff")
        }
        if before != space.epoch || (providedEpoch != nil && providedEpoch != space.epoch) {
            try await assertAgentMayReturn(thread, requireAgent: true)
            let snap = await snapshot()
            try await assertAgentMayReturn(thread, requireAgent: true)
            return .failure("stale_snapshot", ["epoch": JSON(Int(space.epoch))], snapshot: snap?.text)
        }
        let allowEval = await context(thread)?.allowEval ?? false
        let floor = live.driver.currentSeq
        let serviceFloor = state.withLock { $0.floors[live.surface] ?? 0 }
        let kernel = state.withLock { $0.kernel }
        let size = live.size
        let isCancelled: @Sendable () -> Bool = { [weak self] in self?.state.withLock { $0.cancelled.contains(thread) } ?? true }
        let broadcastCue: @Sendable (OverlayCue) -> Void = { [weak self] cue in
            guard let self else { return }
            let current = self.state.withLock { state -> BrowserSpaceRecord? in
                guard !state.cancelled.contains(thread) else { return nil }
                return state.spaces[thread]
            } ?? space
            guard !self.state.withLock({ $0.cancelled.contains(thread) }),
                  current.controller == .agent(thread), !current.waitingHandback else { return }
            let normalized: OverlayCue = switch cue {
            case let .cursor(x, y, kind, label, moveSeq): .cursor(x: x / Double(size.width), y: y / Double(size.height), kind: kind, label: label, moveSeq: moveSeq)
            case let .pulse(x, y, kind): .pulse(x: x / Double(size.width), y: y / Double(size.height), kind: kind)
            }
            live.broadcast(.overlay(self.overlay(current, acting: true, cue: normalized, page: live)))
        }
        let runner = ActionRunner(
            driver: live.driver,
            refs: live.refs,
            answerDialog: { id, accept, text in
                kernel?.control(["op": "dialog", "page": JSON(live.kernelPage), "id": JSON(id), "accept": JSON(accept), "text": JSON(text)])
            },
            cue: broadcastCue,
            emitCursor: { x, y, kind, label in
                // Overlay cues are purely visual hints and never block actions (§5.2.1).
                broadcastCue(.cursor(x: x, y: y, kind: kind, label: label, moveSeq: 0))
            },
            clipboardRead: { [clipboard] in clipboard.read(thread: thread) },
            downloadsDirectory: threadDownloadsDirectory(thread),
            allowDownloadSite: { [weak self] url in try await self?.checkDownloadSite(url, thread: thread, page: record.id) },
            onDownloadSaved: { [weak self] name, path, url, bytes in self?.recordToolDownload(name: name, path: path, url: url, bytes: bytes) },
            isCancelled: isCancelled,
            allowExpressions: allowEval,
            batchStartSeq: max(floor, serviceFloor),
            observationFloor: serviceFloor
        )
        beginPageActivity(thread, on: live, space: space)
        defer { endPageActivity(thread, on: live) }

        let actRecording = try await beginActRecording(thread: thread, record: record, live: live, epoch: space.epoch, rawRecord: arguments["record"], batchTimeoutSeconds: timeoutSeconds)
        var recordingFinalized = false
        defer {
            if !recordingFinalized { abortActRecording(actRecording, reason: "cancelled") }
        }

        func stoppedResult(step index: Int) async -> BrowserToolResult {
            let (spaceNow, activeTurn) = await processor.read { ($0.browserSpaces[thread], $0.threads[thread]?.activeTurnID) }
            let byEnd = spaceNow?.lifecycle == .ended && spaceNow?.endedTurnID == activeTurn
            let code = byEnd ? "browser.space_ended" : "browser.control_taken"
            let short = byEnd ? "space_ended" : "control_taken"
            abortActRecording(actRecording, reason: short)
            recordingFinalized = true
            _ = await refuse(thread, code, spaceNow)
            return BrowserToolResult(["ok": false, "receipts": .array(receipts), "stopped": ["code": JSON(short), "step": JSON(index)]],
                                     text: BrowserCatalog.guidance(short), isError: true)
        }

        var receipts: [JSON] = []
        var failure: (Int, StepFailure)?
        for (index, step) in steps.enumerated() {
            // Taken over between steps: stop, report what ran, no snapshot (§4.5.4).
            if isCancelled() { return await stoppedResult(step: index) }
            guard let (kind, args) = step.object?.first, step.object?.count == 1 else {
                failure = (index, StepFailure("invalid_argument", ["field": JSON("steps[\(index)]"), "expected": "one key naming the step"]))
                break
            }
            if kind != "dialog", let dialog = live.driver.dialog {
                failure = (index, StepFailure("dialog_open", ["type": JSON(dialog.type), "message": JSON(String(dialog.message.prefix(200)))]))
                break
            }
            if kind == "upload", let files = args["files"]?.array?.compactMap(\.string) {
                guard let workspace = await context(thread)?.workspacePath else { failure = (index, StepFailure("invalid_argument", ["field": "files"])); break }
                let root = URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path
                let rootPrefix = root.hasSuffix("/") ? root : root + "/"
                let resolved = files.map { path in
                    let candidate = path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(fileURLWithPath: workspace).appendingPathComponent(path)
                    return candidate.resolvingSymlinksInPath().path
                }
                guard resolved.allSatisfy({ $0.hasPrefix(rootPrefix) && FileManager.default.fileExists(atPath: $0) }) else {
                    failure = (index, StepFailure("invalid_argument", ["field": "files", "expected": "existing files inside the workspace"]))
                    break
                }
                var copy = args.object ?? [:]
                copy["files"] = .array(resolved.map { JSON.string($0) })
                let seq = live.driver.currentSeq
                let started = ContinuousClock.now
                do {
                    var receipt = try await runner.run(kind, .object(copy), deadline: deadline)
                    if isCancelled() { return await stoppedResult(step: index) }
                    try await assertAgentMayReturn(thread, requireAgent: true)
                    _ = try? await live.driver.call("Runtime.evaluate", ["expression": "0"], timeout: .seconds(1))
                    if isCancelled() { return await stoppedResult(step: index) }
                    try await assertAgentMayReturn(thread, requireAgent: true)
                    receipt.merge(await observations(live, after: seq, thread: thread)) { $1 }
                    let stepMs = Self.millis(since: started)
                    receipt["step"] = JSON(index)
                    receipt["ok"] = true
                    receipt["ms"] = JSON(stepMs)
                    receipts.append(.object(receipt))
                    recordStepMarker(actRecording, step: index, action: kind, label: args["label"]?.string, ok: true, ms: stepMs)
                } catch is ActionCancelled {
                    return await stoppedResult(step: index)
                } catch let error as Refusal {
                    throw error
                } catch let error as StepFailure {
                    recordStepMarker(actRecording, step: index, action: kind, label: args["label"]?.string, ok: false, ms: Self.millis(since: started))
                    failure = (index, error); break
                }
                continue
            }
            let seq = live.driver.currentSeq
            let started = ContinuousClock.now
            do {
                var receipt = try await runner.run(kind, args, deadline: deadline)
                if isCancelled() { return await stoppedResult(step: index) }
                try await assertAgentMayReturn(thread, requireAgent: true)
                // One round trip: a popup is created before the page answers, so its event arrives first (§7.1.4).
                _ = try? await live.driver.call("Runtime.evaluate", ["expression": "0"], timeout: .seconds(1))
                if isCancelled() { return await stoppedResult(step: index) }
                try await assertAgentMayReturn(thread, requireAgent: true)
                receipt.merge(await observations(live, after: seq, thread: thread)) { $1 }
                let stepMs = Self.millis(since: started)
                receipt["step"] = JSON(index)
                receipt["ok"] = true
                receipt["ms"] = JSON(stepMs)
                receipts.append(.object(receipt))
                recordStepMarker(actRecording, step: index, action: kind, label: args["label"]?.string, ok: true, ms: stepMs)
            } catch is ActionCancelled {
                return await stoppedResult(step: index)
            } catch let error as Refusal {
                throw error
            } catch let error as StepFailure {
                recordStepMarker(actRecording, step: index, action: kind, label: args["label"]?.string, ok: false, ms: Self.millis(since: started))
                failure = (index, error)
                break
            } catch CDPError.dialogOpen {
                if isCancelled() { return await stoppedResult(step: index) }
                try await assertAgentMayReturn(thread, requireAgent: true)
                var receipt = await observations(live, after: seq, thread: thread)
                let stepMs = Self.millis(since: started)
                receipt["step"] = JSON(index)
                receipt["ok"] = true
                receipt["ms"] = JSON(stepMs)
                receipts.append(.object(receipt))
                recordStepMarker(actRecording, step: index, action: kind, label: args["label"]?.string, ok: true, ms: stepMs)
                break
            }
            if live.driver.dialog != nil { break }
        }

        try await assertAgentMayReturn(thread, requireAgent: true)
        var body: [String: JSON] = ["ok": JSON(failure == nil), "epoch": JSON(Int(space.epoch)), "receipts": .array(receipts)]
        if let (index, error) = failure {
            var details = error.details
            details["step"] = JSON(index)
            details["code"] = JSON(error.code)
            body["failed"] = .object(details)
        }
        let diagnostics = self.diagnostics(live, after: max(floor, state.withLock { $0.floors[live.surface] } ?? 0))
        if !diagnostics.isEmpty { body["diagnostics"] = .object(diagnostics) }
        var notices: [JSON] = []
        let pages = await spacePages(thread)
        if pages.count >= Self.pageBudget - 2 { notices.append(["code": "page_budget_near", "pages": JSON(pages.count), "budget": JSON(Self.pageBudget)]) }
        if let webmcpNotice = await checkWebMcpChanged(live: live, pageLabel: record.label ?? "") { notices.append(webmcpNotice) }
        if !notices.isEmpty { body["notices"] = .array(notices) }
        let snap = await snapshot()
        if let snap {
            body["snapshot"] = JSON(snap.text)
            if wantSnapshot == "diff" {
                body["diff"] = JSON(snap.isDiff)
                body["unchanged"] = JSON(snap.unchanged)
            }
        }
        let imageData: Data? = (wantSnapshot == "both") ? (try? await captureViewportPNG(live: live)) : nil
        let recordedVideo = try await finishActRecording(actRecording, inlineVideoResource: inlineVideoResource, isCancelled: isCancelled)
        recordingFinalized = true
        if let recordedVideo { body["video"] = recordedVideo.json }
        try await assertAgentMayReturn(thread, requireAgent: true)
        if let latest = await processor.read({ $0.browserSpaces[thread] }) {
            live.broadcast(.overlay(overlay(latest, acting: false, page: live)))
        }
        return BrowserToolResult(.object(body), text: failure.map { BrowserCatalog.guidance($0.1.code) + (snap.map { "\n\n" + $0.text } ?? "") } ?? snap?.text,
                                 image: imageData, resource: recordedVideo?.resource, isError: failure != nil)
    }

    static func millis(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Receipt fields from what the page reported after `seq` (§7.2.4).
    func observations(_ live: LivePage, after seq: Int, thread: ThreadID) async -> [String: JSON] {
        var receipt: [String: JSON] = [:]
        var popups: [JSON] = []
        for observation in live.driver.observations(after: seq) {
            switch observation.kind {
            case let .navigated(url): receipt["navigated"] = ["url": JSON(url)]
            case let .popup(page, url):
                let surface = state.withLock { $0.byKernel[page]?.surface }
                var label: String?
                for _ in 0..<40 {
                    label = await processor.read { state in surface.flatMap { state.browserPages[$0]?.label } }
                    if label != nil { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                popups.append(["page": JSON(label ?? ""), "url": JSON(url)])
            case let .dialog(dialog): receipt["dialog"] = ["type": JSON(dialog.type), "message": JSON(String(dialog.message.prefix(500)))]
            case let .download(name, _): receipt["download"] = ["name": JSON(name)]
            case let .fileChooser(_, multiple): receipt["fileChooser"] = ["multiple": JSON(multiple)]
            case let .permission(_, origin, permissions): receipt["permissionRequest"] = ["origin": JSON(origin), "permissions": .array(permissions.map { JSON.string($0) })]
            case let .navigationBlocked(url):
                receipt["navigated"] = ["url": JSON(url), "committed": false, "blocked": "site_not_allowed"]
            case .crashed: receipt["crashed"] = true
            }
        }
        if !popups.isEmpty { receipt["popups"] = .array(popups) }
        return receipt
    }

    /// New console errors and failed requests, deduplicated and bounded (§7.2.4).
    func diagnostics(_ live: LivePage, after seq: Int) -> [String: JSON] {
        var console: [(String, Int)] = []
        var network: [(JSON, Int)] = []
        for entry in live.driver.diagnostics(after: seq) {
            switch entry.kind {
            case .console:
                guard entry.level == "error" else { continue }
                if let index = console.firstIndex(where: { $0.0 == entry.text }) { console[index].1 += 1 } else if console.count < 10 { console.append((entry.text, 1)) }
            case .network:
                var item: [String: JSON] = ["method": JSON(entry.method ?? "GET"), "url": JSON(String((entry.url ?? "").prefix(200)))]
                if let status = entry.status { item["status"] = JSON(status) } else { item["error"] = JSON(entry.text) }
                let value = JSON.object(item)
                if let index = network.firstIndex(where: { $0.0 == value }) { network[index].1 += 1 } else if network.count < 10 { network.append((value, 1)) }
            }
        }
        var result: [String: JSON] = [:]
        if !console.isEmpty { result["console"] = .array(console.map { ["level": "error", "text": JSON($0.0), "count": JSON($0.1)] }) }
        if !network.isEmpty {
            result["network"] = .array(network.map { entry in
                var object = entry.0.object ?? [:]
                if entry.1 > 1 { object["count"] = JSON(entry.1) }
                return .object(object)
            })
        }
        return result
    }

    func screenshot(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        if let rawFullPage = arguments["fullPage"], !rawFullPage.isNull, rawFullPage.bool == nil {
            throw StepFailure("invalid_argument", ["field": "fullPage", "expected": "a boolean"])
        }
        let validatedClip: (x: Double, y: Double, width: Double, height: Double)?
        if let rawClip = arguments["clip"], !rawClip.isNull {
            guard let clipObj = rawClip.object,
                  let x = clipObj["x"]?.double, x.isFinite,
                  let y = clipObj["y"]?.double, y.isFinite,
                  let width = clipObj["width"]?.double, width.isFinite, width > 0,
                  let height = clipObj["height"]?.double, height.isFinite, height > 0 else {
                throw StepFailure("invalid_argument", ["field": "clip", "expected": "an object with finite x, y and positive width, height"])
            }
            validatedClip = (x, y, width, height)
        } else {
            validatedClip = nil
        }
        let (record, live) = try await target(thread, arguments)
        let startEpoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        let metrics = try await live.driver.call("Page.getLayoutMetrics", timeout: .seconds(5))
        let viewport = metrics["cssVisualViewport"]
        let scale = 1 / live.size.scale
        var params: [String: JSON] = ["format": "png"]
        if arguments["fullPage"]?.bool == true {
            let content = metrics["cssContentSize"]
            params["captureBeyondViewport"] = true
            params["clip"] = ["x": 0, "y": 0, "width": JSON(min(content?["width"]?.double ?? 1280, 8000)),
                              "height": JSON(min(content?["height"]?.double ?? 800, 8000)), "scale": JSON(scale)]
        } else if let clip = validatedClip {
            params["clip"] = ["x": JSON((viewport?["pageX"]?.double ?? 0) + clip.x), "y": JSON((viewport?["pageY"]?.double ?? 0) + clip.y),
                              "width": JSON(min(clip.width, 8000)), "height": JSON(min(clip.height, 8000)), "scale": JSON(scale)]
        } else {
            params["clip"] = ["x": viewport?["pageX"] ?? 0, "y": viewport?["pageY"] ?? 0, "width": viewport?["clientWidth"] ?? 1280,
                              "height": viewport?["clientHeight"] ?? 800, "scale": JSON(scale)]
        }
        let result = try await live.driver.call("Page.captureScreenshot", .object(params), timeout: .seconds(15))
        guard let data = result["data"]?.string.flatMap({ Data(base64Encoded: $0) }) else { throw StepFailure("page_unresponsive") }
        try await assertAgentMayReturn(thread)
        if let current = await processor.read({ $0.browserSpaces[thread] }),
           current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
            throw await refuse(thread, "browser.control_taken", current)
        }
        return BrowserToolResult(["ok": true, "page": JSON(record.label ?? "")], image: data)
    }
}
