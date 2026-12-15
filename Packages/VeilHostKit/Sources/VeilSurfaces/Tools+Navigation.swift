import Foundation
import VeilEngine

extension BrowserService {

    // MARK: Navigation tools

    func open(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        let deadline = ContinuousClock.now + .seconds(60)
        if let rawArg = arguments["url"], !rawArg.isNull, rawArg.string == nil {
            throw StepFailure("invalid_argument", ["field": "url", "expected": "a string URL"])
        }
        var lifecycle = "default"
        if let raw = arguments["lifecycle"], !raw.isNull {
            guard let value = raw.string, ["default", "ephemeral", "deliverable", "handoff"].contains(value) else {
                throw StepFailure("invalid_argument", ["field": "lifecycle", "expected": "default, ephemeral, deliverable or handoff"])
            }
            lifecycle = value
        }
        for field in ["newTab", "incognito", "show"] {
            if let raw = arguments[field], !raw.isNull, raw.bool == nil {
                throw StepFailure("invalid_argument", ["field": JSON(field), "expected": "a boolean"])
            }
        }
        let ephemeral = lifecycle == "ephemeral"
        let mark = PageLifecycleMark(rawValue: lifecycle)
        let incognito = arguments["incognito"]?.bool ?? false
        let showPanel = arguments["show"]?.bool ?? true
        let raw = arguments["url"]?.string ?? ""
        let url = raw.isEmpty ? "about:blank" : (Self.normalizedURL(raw) ?? raw)
        try await checkSite(url, thread: thread)
        // Wait out implicit human input before selecting a tab. Charge the
        // page budget only if we actually need another one.
        var space = try await acquire(thread, deadline: deadline)
        let pages = await spacePages(thread)
        let existing = !incognito && mark == nil && arguments["newTab"]?.bool != true
            ? reusablePage(in: pages, active: space.activeLabel, url: url, ephemeral: ephemeral) : nil
        let surface = existing?.id ?? SurfaceID.make()
        if let existing {
            if existing.label != space.activeLabel {
                space = try await acquire(thread, page: surface, deadline: deadline)
            }
        } else {
            guard pages.count < Self.pageBudget else {
                throw StepFailure("page_budget_reached", ["pages": pageList(pages), "budget": JSON(Self.pageBudget)])
            }
            let seed = BrowserPageSeed(id: surface, threadID: thread, origin: .agent, url: url,
                                       ephemeral: ephemeral, incognito: incognito, lifecycleMark: mark)
            _ = try await processor.submit(.browser(.pageOpened(seed)))
        }
        let capture = await consoleCapture(url, thread: thread)
        let live: LivePage
        if let current = usableLive(surface) {
            live = current
            await live.driver.setConsoleCapture(capture)
        } else {
            // After a kernel restart, load only the approved destination. Restoring
            // the tab's previous address first would trigger an unrelated request.
            do {
                live = try await materialize(surface, url: "about:blank", consoleCapture: capture, policy: await policy(for: thread, controller: space.controller),
                                             threadID: thread, incognito: incognito, initialSize: resolvedInitialViewport(for: thread))
            } catch {
                if existing == nil { _ = try? await processor.submit(.browser(.pageClosed(page: surface))) }
                throw error
            }
        }
        try await assertAgentMayReturn(thread, requireAgent: true)
        if showPanel { await setPresent(true, thread: thread, surface: live.surface) }
        beginPageActivity(thread, on: live, space: space)
        defer { endPageActivity(thread, on: live) }
        var receipt: [String: JSON] = [:]
        if existing != nil, let current = live.driver.mainFrame?.url, Self.sameAddress(current, url) {
            // Keep unsaved form values, JS state, history and scroll position intact.
            receipt = ["url": JSON(current), "committed": false, "unchanged": true]
        } else if existing?.lifecycleMark != nil {
            // A previously delivered page changed while we were selecting it.
            // Never turn an exact-match lookup into a navigation on that tab.
            throw StepFailure("stale_snapshot", ["page": JSON(existing?.label ?? "")])
        } else if url != "about:blank" {
            let isCancelled: @Sendable () -> Bool = { [weak self] in self?.state.withLock { $0.cancelled.contains(thread) } ?? true }
            do {
                receipt = try await load(live, url: url, waitUntil: "load", isCancelled: isCancelled)
            } catch is ActionCancelled {
                throw await refuse(thread, "browser.control_taken", await processor.read { $0.browserSpaces[thread] })
            } catch let failure as StepFailure {
                // Do not leak a new tab for a failed first navigation. A committed
                // document that timed out during loading can still be inspected.
                if existing == nil, failure.details["committed"]?.bool != true {
                    _ = try? await processor.submit(.browser(.closePages(thread: thread, pages: [live.surface])))
                }
                throw failure
            }
        }
        guard let record = await processor.read({ $0.browserPages[live.surface] }), record.status == .open else {
            throw StepFailure("page_closed")
        }
        return try await navigationResult(thread, record: record, live: live, space: space, receipt: receipt, reused: existing != nil)
    }

    /// Normalize the authority and an empty root path only. Queries, fragments
    /// and escaped paths can identify distinct application states.
    static func sameAddress(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        func normalized(_ raw: String) -> String? {
            guard var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), let host = parts.host else { return nil }
            parts.scheme = scheme
            parts.host = host.lowercased()
            if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
            if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
            return parts.string
        }
        guard let address = normalized(lhs) else { return false }
        return address == normalized(rhs)
    }

    private func reusablePage(in pages: [BrowserPageRecord], active: String?, url: String, ephemeral: Bool) -> BrowserPageRecord? {
        let eligible = pages.filter { $0.ephemeral == ephemeral && canReuse($0) }
        func address(_ page: BrowserPageRecord) -> String { live(page.id)?.driver.mainFrame?.url ?? page.url }
        let current = eligible.first { $0.label == active }
        if let current, Self.sameAddress(address(current), url) { return current }
        if let match = eligible.last(where: { Self.sameAddress(address($0), url) }) { return match }
        // Asking for a blank tab must never clear a populated one.
        guard url != "about:blank" else { return nil }
        // A live result from an earlier finish(keep:) can be revisited at its
        // current address, but it is never a destination for another URL.
        if !ephemeral, let result = pages.last(where: { page in
            guard page.lifecycleMark == .deliverable, page.agentMayClose, !page.incognito,
                  let live = live(page.id), live.driver.dialog == nil, let current = live.driver.mainFrame?.url else { return false }
            return Self.sameAddress(current, url)
        }) { return result }
        return eligible.last { address($0) == "about:blank" } ?? current ?? eligible.last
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
        let space = try await acquire(thread, page: record.id, deadline: deadline)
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
        return try await navigationResult(thread, record: record, live: live, space: space, receipt: receipt)
    }

    private func navigationResult(_ thread: ThreadID, record: BrowserPageRecord, live: LivePage, space: BrowserSpaceRecord,
                                  receipt: [String: JSON], reused: Bool? = nil) async throws -> BrowserToolResult {
        try await assertAgentMayReturn(thread, requireAgent: true)
        let snapshot = try await snapshotText(thread, page: record, live: live, options: SnapshotOptions(), epoch: space.epoch)
        var notices = await pageBudgetNotices(thread)
        if let change = await checkWebMcpChanged(live: live, pageLabel: record.label ?? "") { notices.append(change) }
        try await assertAgentMayReturn(thread, requireAgent: true)
        var out: [String: JSON] = ["ok": true, "page": JSON(record.label ?? ""), "epoch": JSON(Int(space.epoch)),
                                   "navigation": .object(receipt), "snapshot": JSON(snapshot)]
        if let reused { out["reused"] = JSON(reused) }
        if record.incognito { out["incognito"] = true }
        if !notices.isEmpty { out["notices"] = .array(notices) }
        return BrowserToolResult(.object(out), text: snapshot)
    }

}
