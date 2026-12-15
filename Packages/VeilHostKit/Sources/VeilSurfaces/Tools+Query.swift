import Foundation
import VeilEngine

/// Read-only semantic query and readable content extraction tools (work in all
/// runtime modes without requiring `veil_browser_eval`).
extension BrowserService {
    func queryTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        guard let rawTarget = arguments["target"]?.string, !rawTarget.isEmpty else {
            throw StepFailure("invalid_argument", ["field": "target", "expected": JSON(Locator.syntax)])
        }
        let locator: Locator
        do {
            locator = try Locator.parse(rawTarget)
        } catch {
            throw StepFailure("invalid_argument", ["field": "target", "expected": JSON(Locator.syntax)])
        }

        let allowedProperties = Set(["count", "text", "innerText", "textContent", "allTexts", "value", "attr", "visible", "enabled", "checked", "box", "all"])
        var properties = arguments["properties"]?.array?.compactMap(\.string) ?? []
        if properties.isEmpty, let single = arguments["property"]?.string {
            properties = [single]
        }
        if properties.isEmpty { properties = ["count", "text", "value", "visible", "enabled"] }
        guard properties.allSatisfy({ allowedProperties.contains($0) }) else {
            throw StepFailure("invalid_argument", ["field": "properties", "expected": "count, text, innerText, textContent, allTexts, value, attr, visible, enabled, checked, box or all"])
        }
        let attrName = arguments["attribute"]?.string ?? arguments["attr"]?.string
        if properties.contains("attr") && (attrName == nil || attrName?.isEmpty == true) {
            throw StepFailure("invalid_argument", ["field": "attribute", "expected": "attribute name when querying attr"])
        }
        let wantAll = properties.contains("all")
        let limit = max(1, min(arguments["limit"]?.int ?? 20, 100))

        let (record, live) = try await target(thread, arguments)
        let startEpoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        let runner = ActionRunner(driver: live.driver, refs: live.refs, answerDialog: { _, _, _ in }, cue: { _ in })
        let matched = try await runner.candidates(locator)
        let count = matched.count

        var items: [JSON] = []
        var allTexts: [String] = []
        for node in matched.prefix(limit) {
            let info = try await live.driver.helper("readNode", node: node.backendNodeID, frame: node.frame, [attrName.map { JSON($0) } ?? .null])
            if info["error"]?.string != nil { continue }
            var entry: [String: JSON] = ["ref": JSON("@\(live.refs.ref(for: node.key))")]
            if wantAll || properties.contains("text") || properties.contains("innerText") {
                let t = info["innerText"]?.string ?? ""
                entry["innerText"] = JSON(String(t.prefix(2000)))
            }
            if wantAll || properties.contains("textContent") {
                entry["textContent"] = JSON(String((info["textContent"]?.string ?? "").prefix(2000)))
            }
            if properties.contains("allTexts") {
                allTexts.append(String((info["innerText"]?.string ?? info["textContent"]?.string ?? "").prefix(1000)))
            }
            if wantAll || properties.contains("value") { entry["value"] = info["value"] ?? .null }
            if wantAll || properties.contains("attr") { entry["attr"] = info["attr"] ?? .null }
            if wantAll || properties.contains("visible") { entry["visible"] = info["visible"] ?? false }
            if wantAll || properties.contains("enabled") { entry["enabled"] = info["enabled"] ?? false }
            if wantAll || properties.contains("checked") { entry["checked"] = info["checked"] ?? .null }
            if wantAll || properties.contains("box") { entry["box"] = info["box"] ?? .null }
            if wantAll {
                entry["tagName"] = info["tagName"] ?? ""
                entry["role"] = info["role"] ?? ""
                entry["name"] = info["name"] ?? ""
            }
            items.append(.object(entry))
        }

        try await assertAgentMayReturn(thread)
        if let current = await processor.read({ $0.browserSpaces[thread] }),
           current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
            throw await refuse(thread, "browser.control_taken", current)
        }

        var result: [String: JSON] = [
            "ok": true,
            "page": JSON(record.label ?? ""),
            "count": JSON(count),
            "matches": .array(items),
        ]
        if properties.contains("allTexts") {
            result["allTexts"] = .array(allTexts.map { JSON.string($0) })
        }
        return BrowserToolResult(.object(result))
    }

    func readTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        let format = arguments["format"]?.string ?? "markdown"
        guard ["markdown", "text"].contains(format) else {
            throw StepFailure("invalid_argument", ["field": "format", "expected": "markdown or text"])
        }
        let maxChars: Int
        if let rawMax = arguments["maxChars"], !rawMax.isNull {
            guard let m = rawMax.int else { throw StepFailure("invalid_argument", ["field": "maxChars", "expected": "an integer"]) }
            maxChars = max(500, min(m, 80_000))
        } else {
            maxChars = 20_000
        }

        let (record, live) = try await target(thread, arguments)
        let startEpoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        guard let main = await committedMainFrame(live) else { throw StepFailure("page_unresponsive") }
        let extracted = try await live.driver.helper("extractReadableContent", frame: main.id, [JSON(maxChars), JSON(format)])

        try await assertAgentMayReturn(thread)
        if let current = await processor.read({ $0.browserSpaces[thread] }),
           current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
            throw await refuse(thread, "browser.control_taken", current)
        }

        let title = extracted["title"]?.string ?? record.title
        let url = extracted["url"]?.string ?? record.url
        let contentText = extracted["text"]?.string ?? ""
        let truncated = extracted["truncated"]?.bool ?? false
        let header = "[\(record.label ?? "?") \(SnapshotBuilder.quote(String(title.prefix(80)))) | \(url)]"
        let fullText = contentText.isEmpty ? "\(header)\n(empty)" : "\(header)\n\n\(contentText)"
        return BrowserToolResult([
            "ok": true,
            "page": JSON(record.label ?? ""),
            "title": JSON(title),
            "url": JSON(url),
            "truncated": JSON(truncated),
        ], text: fullText)
    }

    func console(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        if let rawSince = arguments["since"], !rawSince.isNull, rawSince.int == nil {
            throw StepFailure("invalid_argument", ["field": "since", "expected": "an integer cursor"])
        }
        let kindFilter = arguments["kind"]?.string ?? "all"
        guard ["all", "console", "network"].contains(kindFilter) else {
            throw StepFailure("invalid_argument", ["field": "kind", "expected": "all, console or network"])
        }
        let levelSet: Set<String>?
        if let rawLevels = arguments["levels"], !rawLevels.isNull {
            guard let items = rawLevels.array else {
                throw StepFailure("invalid_argument", ["field": "levels", "expected": "array of error, warn, info, log or debug"])
            }
            let normalized = items.compactMap { $0.string?.lowercased() }.map { $0 == "warning" ? "warn" : $0 }
            levelSet = Set(normalized)
        } else {
            levelSet = nil
        }
        let textFilter = arguments["filter"]?.string?.lowercased()
        let limit = max(1, min(arguments["limit"]?.int ?? 100, 500))

        let (record, live) = try await target(thread, arguments)
        let startEpoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
        let since = max(arguments["since"]?.int ?? 0, state.withLock { $0.floors[live.surface] } ?? 0)
        let filtered = live.driver.diagnostics(after: since).filter { entry in
            if kindFilter == "console", entry.kind != .console { return false }
            if kindFilter == "network", entry.kind != .network { return false }
            if let levelSet, !levelSet.contains(entry.level) { return false }
            if let textFilter, !textFilter.isEmpty {
                let inText = entry.text.lowercased().contains(textFilter)
                let inURL = entry.url?.lowercased().contains(textFilter) ?? false
                if !inText && !inURL { return false }
            }
            return true
        }
        let entries = filtered.suffix(limit)
        let list: [JSON] = entries.map { entry in
            var item: [String: JSON] = [
                "kind": JSON(entry.kind.rawValue),
                "level": JSON(entry.level),
                "text": JSON(entry.text),
                "timestampMs": JSON(Int(entry.timestampMs)),
            ]
            if let method = entry.method { item["method"] = JSON(method) }
            if let url = entry.url { item["url"] = JSON(url) }
            if let status = entry.status { item["status"] = JSON(status) }
            return .object(item)
        }
        try await assertAgentMayReturn(thread)
        if let current = await processor.read({ $0.browserSpaces[thread] }),
           current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
            throw await refuse(thread, "browser.control_taken", current)
        }
        return BrowserToolResult(["ok": true, "page": JSON(record.label ?? ""), "entries": .array(list), "cursor": JSON(live.driver.currentSeq)])
    }
}
