import Foundation
import VeilEngine

/// Viewport override, panel visibility presentation, virtual clipboard, and page
/// lifecycle mark tools.
extension BrowserService {
    func viewportTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        let deadline = ContinuousClock.now + .seconds(30)
        let reset = arguments["reset"]?.bool ?? false
        let (record, live) = try await target(thread, arguments)
        let space = try await acquire(thread, page: record.id, deadline: deadline)

        if reset {
            let restored = await clearViewportOverride(on: live)
            try await assertAgentMayReturn(thread, requireAgent: true)
            return BrowserToolResult([
                "ok": true,
                "page": JSON(record.label ?? ""),
                "epoch": JSON(Int(space.epoch)),
                "reset": true,
                "width": JSON(restored.width),
                "height": JSON(restored.height),
                "scale": JSON(restored.scale),
            ])
        }

        guard let width = arguments["width"]?.int, width >= 200, width <= 3840 else {
            throw StepFailure("invalid_argument", ["field": "width", "expected": "an integer between 200 and 3840"])
        }
        guard let height = arguments["height"]?.int, height >= 200, height <= 2400 else {
            throw StepFailure("invalid_argument", ["field": "height", "expected": "an integer between 200 and 2400"])
        }
        let scale: Double
        if let rawScale = arguments["scale"], !rawScale.isNull {
            guard let s = rawScale.double, s.isFinite, s >= 1, s <= 3 else {
                throw StepFailure("invalid_argument", ["field": "scale", "expected": "a number between 1 and 3"])
            }
            scale = s
        } else {
            scale = live.size.scale
        }

        let kernel = kernel(for: live)
        live.state.withLock {
            if $0.viewportOverride == nil {
                $0.preOverrideSize = $0.viewport
            }
            $0.viewportOverride = (width, height, scale)
            $0.resize(to: (width, height, scale), page: live.kernelPage, kernel: kernel)
        }
        _ = try? await live.driver.call("Emulation.setDeviceMetricsOverride", [
            "width": JSON(width),
            "height": JSON(height),
            "deviceScaleFactor": JSON(scale),
            "mobile": JSON(width <= 520),
        ], timeout: .seconds(5))
        live.broadcast(.page(live.liveState()))

        try await assertAgentMayReturn(thread, requireAgent: true)
        return BrowserToolResult([
            "ok": true,
            "page": JSON(record.label ?? ""),
            "epoch": JSON(Int(space.epoch)),
            "width": JSON(width),
            "height": JSON(height),
            "scale": JSON(scale),
        ])
    }

    func presentTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        guard let visible = arguments["visible"]?.bool else {
            throw StepFailure("invalid_argument", ["field": "visible", "expected": "a boolean"])
        }
        let pages = await spacePages(thread)
        var targetSurface: SurfaceID?
        var targetLabel: String?
        if let label = arguments["page"]?.string, !label.isEmpty {
            guard let matched = pages.first(where: { $0.label == label }) else {
                throw StepFailure("page_closed", ["page": JSON(label), "pages": pageList(pages)])
            }
            targetSurface = matched.id
            targetLabel = matched.label
        } else {
            let active = await activePage(thread, in: pages)
            targetSurface = active?.id
            targetLabel = active?.label
        }

        await setPresent(visible, thread: thread, surface: targetSurface)
        try await assertAgentMayReturn(thread)
        let current = presentState(for: thread)
        var body: [String: JSON] = ["ok": true, "visible": JSON(current.visible), "seq": JSON(Int(current.seq))]
        if let targetLabel { body["page"] = JSON(targetLabel) }
        return BrowserToolResult(.object(body))
    }

    func clipboardTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        guard let action = arguments["action"]?.string, ["read", "write", "clear"].contains(action) else {
            throw StepFailure("invalid_argument", ["field": "action", "expected": "read, write or clear"])
        }
        if action == "read" {
            try await allowRead(thread)
            let items = clipboard.read(thread: thread)
            try await assertAgentMayReturn(thread)
            return BrowserToolResult([
                "ok": true,
                "text": JSON(clipboard.readText(thread: thread)),
                "items": .array(items.map { item in
                    ["entries": .array(item.entries.map { entry in
                        var obj: [String: JSON] = ["mimeType": JSON(entry.mimeType)]
                        if let text = entry.text { obj["text"] = JSON(text) }
                        if let base64 = entry.base64 { obj["base64"] = JSON(base64) }
                        return .object(obj)
                    })]
                }),
            ])
        }

        _ = try await acquire(thread, deadline: .now + .seconds(15))
        if action == "clear" {
            clipboard.clear(thread: thread)
            try await assertAgentMayReturn(thread, requireAgent: true)
            return BrowserToolResult(["ok": true, "cleared": true])
        }

        if let text = arguments["text"]?.string {
            try clipboard.writeText(thread: thread, text: text)
        } else if let rawItems = arguments["items"]?.array {
            var parsed: [ClipboardItem] = []
            for rawItem in rawItems {
                guard let rawEntries = rawItem["entries"]?.array, !rawEntries.isEmpty else {
                    throw StepFailure("invalid_argument", ["field": "items", "expected": "items with non-empty entries"])
                }
                var entries: [ClipboardEntry] = []
                for rawEntry in rawEntries {
                    guard let mime = rawEntry["mimeType"]?.string, !mime.isEmpty else {
                        throw StepFailure("invalid_argument", ["field": "items.entries.mimeType", "expected": "a MIME type string"])
                    }
                    entries.append(ClipboardEntry(mimeType: mime, text: rawEntry["text"]?.string, base64: rawEntry["base64"]?.string))
                }
                parsed.append(ClipboardItem(entries: entries))
            }
            try clipboard.write(thread: thread, items: parsed)
        } else {
            throw StepFailure("invalid_argument", ["field": "text", "expected": "text or items array"])
        }
        try await assertAgentMayReturn(thread, requireAgent: true)
        return BrowserToolResult(["ok": true, "written": true, "textLength": JSON(clipboard.readText(thread: thread).count)])
    }

    func applyPageLifecycleMarks(thread: ThreadID, arguments: JSON, pages: [BrowserPageRecord]) async throws {
        guard let markObj = arguments["mark"]?.object,
              let label = markObj["page"]?.string,
              let statusRaw = markObj["status"]?.string else {
            throw StepFailure("invalid_argument", ["field": "mark", "expected": "{ page, status: deliverable | handoff | clear }"])
        }
        guard let page = pages.first(where: { $0.label == label }) else {
            throw StepFailure("page_closed", ["page": JSON(label), "pages": pageList(pages)])
        }
        let mark: PageLifecycleMark?
        switch statusRaw {
        case "deliverable": mark = .deliverable
        case "handoff": mark = .handoff
        case "clear", "none": mark = nil
        default:
            throw StepFailure("invalid_argument", ["field": "mark.status", "expected": "deliverable, handoff or clear"])
        }
        _ = try await processor.submit(.browser(.markPage(page: page.id, mark: mark, ephemeral: nil)))
    }

    func handoff(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        guard let note = arguments["note"]?.string, !note.isEmpty else { throw StepFailure("invalid_argument", ["field": "note", "expected": "one sentence for the person"]) }
        let reason: String
        if let rawReason = arguments["reason"], !rawReason.isNull {
            guard let value = rawReason.string,
                  ["signin", "captcha", "two_factor", "device_chooser", "confirmation", "other"].contains(value) else {
                throw StepFailure("invalid_argument", ["field": "reason", "expected": "signin, captcha, two_factor, device_chooser, confirmation or other"])
            }
            reason = value
        } else {
            reason = "other"
        }
        do {
            abortRecording(for: thread, reason: "control_taken")
            await setHumanControlled(true, in: thread)
            _ = try await processor.submit(.browser(.handoff(thread: thread, reason: reason, note: String(note.prefix(300)))))
        } catch let error as DomainError where error.code == "browser.control_taken" || error.code == "browser.space_ended" {
            throw await refuse(thread, error.code, await processor.read { $0.browserSpaces[thread] })
        }
        await advanceFloors(in: thread)
        let activePage = await activePage(thread, in: spacePages(thread))
        await setPresent(true, thread: thread, surface: activePage?.id)
        guard let requestID = await processor.read({ $0.browserSpaces[thread]?.handoffRequestID }) else { throw StepFailure("page_unresponsive") }
        let deadline = ContinuousClock.now + handoffWait
        while ContinuousClock.now < deadline {
            let (request, space) = await processor.read { ($0.requests[requestID], $0.browserSpaces[thread]) }
            if let request, request.status != .open {
                await advanceFloors(in: thread)
                await syncHumanControlled(in: thread)
                if space?.lifecycle == .ended {
                    throw await refuse(thread, "browser.space_ended", space)
                }
                let completed = request.resolution?.decision.kind == .accept
                let feedback = request.resolution?.decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let text: String
                if completed {
                    text = "The person handed the browser back. Take a fresh snapshot before acting."
                } else if !feedback.isEmpty {
                    text = "The person skipped this browser step with a note: \(feedback). Decide how to continue without it."
                } else {
                    text = "The person did not complete that step. Decide how to continue without it."
                }
                return BrowserToolResult(["ok": true, "returned": true, "completed": JSON(completed), "activePage": JSON(space?.activeLabel ?? ""),
                                          "epoch": JSON(Int(space?.epoch ?? 1))],
                                         text: text)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        _ = try? await processor.submit(.browser(.refused(thread: thread, code: "browser.control_taken")))
        await setHumanControlled(true, in: thread)
        return BrowserToolResult(["ok": true, "returned": false],
                                 text: "The person has not handed the browser back yet. End this turn now; you will be resumed automatically when they do.")
    }

    func finish(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        let outcome: String?
        if let rawOutcome = arguments["outcome"], !rawOutcome.isNull {
            guard let value = rawOutcome.string, ["done", "failed"].contains(value) else {
                throw StepFailure("invalid_argument", ["field": "outcome", "expected": "done or failed"])
            }
            outcome = value
        } else {
            outcome = nil
        }
        var keepLabels: [String]?
        var keepAll = false
        if let rawKeep = arguments["keep"], !rawKeep.isNull {
            if rawKeep.string == "all" {
                keepAll = true
            } else if let items = rawKeep.array {
                var parsed: [String] = []
                for item in items {
                    guard let label = item.string else {
                        throw StepFailure("invalid_argument", ["field": "keep", "expected": "page labels or \"all\""])
                    }
                    parsed.append(label)
                }
                keepLabels = parsed
            } else {
                throw StepFailure("invalid_argument", ["field": "keep", "expected": "page labels or \"all\""])
            }
        }
        let (space, turn) = await processor.read { ($0.browserSpaces[thread], $0.threads[thread]?.activeTurnID) }
        if let space {
            if space.lifecycle == .ended, let ended = space.endedTurnID, ended == turn {
                throw await refuse(thread, "browser.space_ended", space)
            }
            if space.controller.isExplicitHuman || space.waitingHandback {
                throw await refuse(thread, "browser.control_taken", space)
            }
        }
        let pages = await spacePages(thread)
        var keep: [SurfaceID] = []
        if keepAll {
            keep = pages.map(\.id)
        } else {
            for label in keepLabels ?? [] {
                guard let page = pages.first(where: { $0.label == label }) else { throw StepFailure("page_closed", ["page": JSON(label), "pages": pageList(pages)]) }
                keep.append(page.id)
            }
        }
        do {
            _ = try await processor.submit(.browser(.finish(thread: thread, keep: keep, outcome: outcome, note: arguments["note"]?.string)))
        } catch let error as DomainError where error.code == "browser.control_taken" || error.code == "browser.space_ended" {
            throw await refuse(thread, error.code, await processor.read { $0.browserSpaces[thread] })
        }
        let closed = pages.filter { $0.agentMayClose && !keep.contains($0.id) }.compactMap(\.label)
        let kept = pages.filter { keep.contains($0.id) }.compactMap(\.label)
        let preserved = pages.filter { !$0.agentMayClose && !keep.contains($0.id) }.count
        return BrowserToolResult(["ok": true, "closed": .array(closed.map { JSON.string($0) }), "kept": .array(kept.map { JSON.string($0) }), "preserved": JSON(preserved)])
    }

    func checkEvaluationControl(_ thread: ThreadID, epoch: UInt64) async throws {
        let current = await processor.read { $0.browserSpaces[thread] }
        guard let current, current.controller == .agent(thread), current.epoch == epoch,
              !current.waitingHandback, !state.withLock({ $0.cancelled.contains(thread) }) else {
            throw await refuse(thread, current?.lifecycle == .ended ? "browser.space_ended" : "browser.control_taken", current)
        }
    }

    func eval(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        guard let script = arguments["script"]?.string, !script.isEmpty else { throw StepFailure("invalid_argument", ["field": "script", "expected": "an async function body"]) }
        guard await context(thread)?.allowEval == true else { throw StepFailure("eval_not_allowed") }
        let (record, live) = try await target(thread, arguments)
        let acquired = try await acquire(thread, page: record.id, deadline: .now + .seconds(30))
        let frame = await committedMainFrame(live, actingFor: thread)
        try await checkEvaluationControl(thread, epoch: acquired.epoch)
        guard frame != nil else { throw StepFailure("page_unresponsive") }
        let argument = (arguments["arg"] ?? .null).text
        let expression = "(async (arg) => {\n\(script)\n})(\(argument))"
        let result = try await live.driver.channel.call("Runtime.evaluate", [
            "expression": JSON(expression), "awaitPromise": true, "returnByValue": true, "timeout": 10_000,
        ], timeout: .seconds(12)) { send in
            state.withLock { state in
                guard !state.cancelled.contains(thread), !Task.isCancelled, state.pages[record.id] === live else { return false }
                send()
                return true
            }
        }
        live.refs.invalidateAll()
        try await checkEvaluationControl(thread, epoch: acquired.epoch)
        if let exception = result["exceptionDetails"] {
            return .failure("invalid_argument", ["field": "script", "exception": JSON(String((exception["exception"]?["description"]?.string ?? exception["text"]?.string ?? "").prefix(500)))])
        }
        var value = result["result"]?["value"] ?? .null
        if value.text.count > 20_000 { value = JSON(String(value.text.prefix(20_000)) + "…") }
        return BrowserToolResult(["ok": true, "page": JSON(record.label ?? ""), "value": value])
    }
}
