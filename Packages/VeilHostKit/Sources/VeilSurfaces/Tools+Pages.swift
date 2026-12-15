import Foundation
import VeilEngine

extension BrowserService {
    // MARK: Pages

    func spacePages(_ thread: ThreadID) async -> [BrowserPageRecord] {
        await processor.read { state in
            state.browserPages.values.filter { $0.threadID == thread && $0.status == .open }.sorted { ($0.label?.count ?? 0, $0.label ?? "") < ($1.label?.count ?? 0, $1.label ?? "") }
        }
    }

    func activePage(_ thread: ThreadID, in pages: [BrowserPageRecord]) async -> BrowserPageRecord? {
        let label = await processor.read { $0.browserSpaces[thread]?.activeLabel }
        return pages.first { $0.label == label } ?? pages.last
    }

    /// Automatic tab management never disturbs an output, a human's work,
    /// a recording, or a tab waiting for an answer.
    func canCleanUp(_ page: BrowserPageRecord) -> Bool {
        guard page.agentMayClose, page.lifecycleMark == nil else { return false }
        if let thread = page.threadID, state.withLock({ $0.activeRecordings[thread]?.surfaceID == page.id }) { return false }
        guard let live = live(page.id) else { return true }
        return live.driver.dialog == nil && live.state.withLock { $0.videoSinks.isEmpty }
    }

    func canReuse(_ page: BrowserPageRecord) -> Bool {
        !page.incognito && page.openedBy == nil && canCleanUp(page)
    }

    func pageBudgetNotices(_ thread: ThreadID) async -> [JSON] {
        let pages = await spacePages(thread)
        guard pages.count >= Self.pageBudget - 2 else { return [] }
        return [["code": "page_budget_near", "pages": JSON(pages.count), "budget": JSON(Self.pageBudget),
                 "reusable": .array(pages.filter(canReuse).compactMap(\.label).map(JSON.string))]]
    }

    func pageList(_ pages: [BrowserPageRecord], active: SurfaceID? = nil) -> JSON {
        .array(pages.map { page in
            var entry: [String: JSON] = ["page": JSON(page.label ?? ""), "title": JSON(page.title), "url": JSON(page.url), "origin": JSON(page.origin.rawValue)]
            entry["closable"] = JSON(page.agentMayClose)
            entry["reusable"] = JSON(canReuse(page))
            if let mark = page.lifecycleMark { entry["mark"] = JSON(mark.rawValue) }
            if page.ephemeral { entry["ephemeral"] = true }
            if page.incognito { entry["incognito"] = true }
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
            record = await activePage(thread, in: pages)
        }
        guard let record else {
            try await assertAgentMayReturn(thread)
            throw StepFailure("page_closed", ["pages": pageList(pages)])
        }
        return (record, try await ensureLive(record.id))
    }

    func pagesTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        let hasMark = arguments["mark"]?.isNull == false
        let hasClose = arguments["close"]?.isNull == false
        let hasCloseOthers = arguments["closeOthers"]?.isNull == false
        if hasCloseOthers && (hasClose || hasMark) {
            throw StepFailure("invalid_argument", ["field": "closeOthers", "expected": "one page label to keep, without close or mark"])
        }
        var labels = [String]()
        if hasClose {
            guard let items = arguments["close"]?.array, items.allSatisfy({ $0.string != nil }) else {
                throw StepFailure("invalid_argument", ["field": "close", "expected": "an array of page labels"])
            }
            labels = items.compactMap(\.string)
        }
        if hasCloseOthers && arguments["closeOthers"]?.string == nil {
            throw StepFailure("invalid_argument", ["field": "closeOthers", "expected": "one page label to keep"])
        }
        let changesPages = hasMark || hasCloseOthers || !labels.isEmpty
        if changesPages { try await acquire(thread, deadline: .now + .seconds(30)) }
        var pages = await spacePages(thread)
        func resolve(_ label: String) throws -> BrowserPageRecord {
            guard let page = pages.first(where: { $0.label == label }) else {
                throw StepFailure("page_closed", ["page": JSON(label), "pages": pageList(pages)])
            }
            return page
        }
        let closing: [BrowserPageRecord]
        var keeping: SurfaceID?
        if let label = arguments["closeOthers"]?.string {
            let keep = try resolve(label)
            keeping = keep.id
            closing = pages.filter { $0.id != keep.id && canCleanUp($0) }
        } else {
            let targets = try labels.map(resolve)
            guard targets.allSatisfy(\.agentMayClose) else {
                throw StepFailure("invalid_argument", ["field": "close", "expected": "only labels listed as closable"])
            }
            let ids = Set(targets.map(\.id))
            closing = pages.filter { ids.contains($0.id) }
        }
        if hasMark {
            try await applyPageLifecycleMarks(thread: thread, arguments: arguments, pages: pages)
        }
        if !closing.isEmpty || keeping != nil {
            _ = try await processor.submit(.browser(.closePages(thread: thread, pages: closing.map(\.id), keeping: keeping)))
        }
        if changesPages { pages = await spacePages(thread) }
        let active = await activePage(thread, in: pages)
        let epoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        try await assertAgentMayReturn(thread, requireAgent: changesPages)
        return BrowserToolResult(["ok": true, "epoch": JSON(Int(epoch)), "pages": pageList(pages, active: active?.id),
                                  "closed": .array(closing.compactMap(\.label).map(JSON.string)), "budget": JSON(Self.pageBudget)])
    }
}
