import Foundation
import os
import Testing
import VeilEngine
@testable import VeilProviders

/// Replays a real Claude Code 2.1.340 stream-json recording through the
/// adapter. The fixture is abridged and paths/ids are redacted, but frame
/// order, control envelopes, tool/result and usage shapes come from the real CLI.
final class RecordedClaudeServer: Sendable {
    let toClient: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let inbox: AsyncStream<JSONValue>
    private let inboxContinuation: AsyncStream<JSONValue>.Continuation
    private let frames: [(outbound: Bool, message: JSONValue)]
    let mismatches = OSAllocatedUnfairLock(initialState: [String]())
    let clientFrames = OSAllocatedUnfairLock(initialState: [JSONValue]())
    private let promptUUID = OSAllocatedUnfairLock<String?>(initialState: nil)

    init(fixture name: String) throws {
        let folder = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
        frames = try text.split(separator: "\n").map { line in
            let entry = try JSONValue.parse(Data(line.utf8))
            return (entry["dir"] == "out", entry["msg"] ?? .null)
        }
        (toClient, output) = AsyncStream<Data>.makeStream()
        (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
    }

    func receive(_ line: Data) -> Bool {
        guard let message = try? JSONValue.parse(line.dropLast()) else { return false }
        if message["type"] == "user", let uuid = message["uuid"]?.string {
            promptUUID.withLock { $0 = uuid }
        }
        clientFrames.withLock { $0.append(message) }
        inboxContinuation.yield(message)
        return true
    }

    private func send(_ message: JSONValue) {
        var outgoing = message
        if let actual = promptUUID.withLock({ $0 }), var obj = outgoing.object {
            let placeholder = "11111111-1111-4111-8111-111111111111"
            if obj["user_message_uuid"]?.string == placeholder {
                obj["user_message_uuid"] = .string(actual)
            }
            if let uuids = obj["user_message_uuids"]?.array {
                obj["user_message_uuids"] = .array(uuids.map { $0.string == placeholder ? .string(actual) : $0 })
            }
            outgoing = .object(obj)
        }
        var line = try! outgoing.serialized()
        line.append(0x0A)
        output.yield(line)
    }

    private func compare(_ expected: JSONValue, _ actual: JSONValue, index: Int) -> String? {
        guard expected["type"] == actual["type"] else { return "frame \(index): type differs" }
        switch expected["type"]?.string {
        case "control_request":
            guard expected["request"]?["subtype"] == actual["request"]?["subtype"] else { return "frame \(index): control subtype differs" }
            switch expected["request"]?["subtype"]?.string {
            case "set_model": guard expected["request"]?["model"] == actual["request"]?["model"] else { return "frame \(index): model differs" }
            case "set_permission_mode": guard expected["request"]?["mode"] == actual["request"]?["mode"] else { return "frame \(index): mode differs" }
            case "apply_flag_settings": guard expected["request"]?["settings"] == actual["request"]?["settings"] else { return "frame \(index): flag settings differ" }
            default: break
            }
        case "user":
            guard expected["message"] == actual["message"], actual["uuid"]?.string.flatMap(UUID.init(uuidString:)) != nil,
                  (actual["parent_tool_use_id"] == nil || actual["parent_tool_use_id"]?.isNull == true), actual["client_composed"]?.bool == true
            else { return "frame \(index): user frame differs" }
        case "control_response":
            guard expected["response"]?["subtype"] == actual["response"]?["subtype"],
                  expected["response"]?["request_id"] == actual["response"]?["request_id"],
                  expected["response"]?["response"]?["behavior"] == actual["response"]?["response"]?["behavior"],
                  expected["response"]?["response"]?["decisionClassification"] == actual["response"]?["response"]?["decisionClassification"]
            else { return "frame \(index): control response differs" }
        default:
            break
        }
        return nil
    }

    func run() async {
        var inbound = inbox.makeAsyncIterator()
        for (index, frame) in frames.enumerated() {
            if !frame.outbound {
                send(frame.message)
                continue
            }
            guard let actual = await inbound.next() else {
                mismatches.withLock { $0.append("frame \(index): client went quiet") }
                break
            }
            if let mismatch = compare(frame.message, actual, index: index) { mismatches.withLock { $0.append(mismatch) } }
        }
        output.finish()
    }

    /// Repeat the recording's control replies and terminal result on one
    /// connection, correlating them with this run's request ids.
    func answerTurns(rejectOnce: String? = nil, contextSummary: JSONValue? = nil) async {
        var rejected = false
        var answers: [String: JSONValue] = [:]
        for (request, reply) in zip(frames, frames.dropFirst()) where request.outbound && !reply.outbound {
            if let subtype = request.message["request"]?["subtype"]?.string, let response = reply.message["response"] {
                answers[subtype] = response["response"] ?? [:]
            }
        }
        guard let result = frames.first(where: { !$0.outbound && $0.message["type"] == "result" })?.message else {
            Issue.record("missing recorded result")
            output.finish()
            return
        }
        for await message in inbox {
            if message["type"] == "user" {
                if contextSummary != nil {
                    send(["type": "assistant", "message": ["content": [], "usage": ["input_tokens": 480, "output_tokens": 20]]])
                    send(["type": "assistant", "parent_tool_use_id": "child", "message": ["content": [], "usage": ["input_tokens": 41]]])
                }
                send(result)
            } else if let type = message["request"]?["subtype"]?.string, let id = message["request_id"] {
                if type == rejectOnce, !rejected {
                    rejected = true
                    send(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "rejected"]])
                } else {
                    var answer = answers[type] ?? [:]
                    if type == "get_context_usage", let contextSummary { answer = contextSummary }
                    if type == "set_permission_mode", let mode = message["request"]?["mode"], mode != "manual" {
                        answer = ["mode": mode]
                    }
                    send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": answer]])
                }
            }
        }
        output.finish()
    }
}

@Suite struct RecordedClaudeTests {
    @Test func contextIncludesCacheOnceAndUsesTheNativeCompactionPolicy() {
        let frame: JSONValue = ["message": ["usage": [
            "input_tokens": 100, "cache_creation_input_tokens": 800, "cache_read_input_tokens": 6000,
            "output_tokens": 50, "output_tokens_details": ["thinking_tokens": 20],
        ]]]
        #expect(ClaudeMapping.context(frame) == ContextUsage(usedTokens: 6950))
        #expect(ClaudeMapping.context(["message": ["model": "<synthetic>", "usage": ["input_tokens": 0]]]) == nil)
        #expect(ClaudeMapping.context(["context_usage": ["total_tokens": 40, "raw_max_tokens": 120], "isSynthetic": true])
                == ContextUsage(usedTokens: 40, windowTokens: 120))
        #expect(ClaudeMapping.contextSummary(["totalTokens": 6950, "rawMaxTokens": 200000, "maxTokens": 167000,
                                             "isAutoCompactEnabled": true, "autoCompactThreshold": 167000])
                == ContextUsage(usedTokens: 6950, windowTokens: 200000, autoCompactTokens: 167000))
        #expect(ClaudeMapping.contextSummary(["totalTokens": 0, "rawMaxTokens": 200000, "isAutoCompactEnabled": false,
                                             "autoCompactThreshold": 167000]) == ContextUsage(usedTokens: 0, windowTokens: 200000))
        #expect(ClaudeMapping.contextSummary(["totalTokens": -1, "rawMaxTokens": 100]) == nil)
        #expect(ContextUsage.request(["inputTokens": 100, "outputTokens": 12, "cachedInputTokens": 50], window: nil)
                == ContextUsage(usedTokens: 112))
        #expect(ContextUsage.request([:], window: 1000) == nil)
    }

    @Test func lightweightContextSummaryEnrichesTheCompletedMainTurn() async throws {
        let peer = try RecordedClaudeServer(fixture: "claude-2.1.340-write-with-approval.ndjson")
        let replay = Task {
            await peer.answerTurns(contextSummary: ["totalTokens": 507, "rawMaxTokens": 200000,
                                                    "isAutoCompactEnabled": true, "autoCompactThreshold": 167000])
        }
        defer { replay.cancel() }
        let selection = ModelSelection(instance: InstanceID("pin_x"), model: "sonnet")
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: selection.instance,
                                     workspacePath: "/work/demo", selection: selection, runtimeMode: .supervised, environment: [:])
        let connection = ClaudeConnection(input: peer.toClient, writer: { peer.receive($0) })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "native", request: request)
        try await session.initialize()
        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "Continue")],
                                              selection: selection, runtimeMode: .supervised))
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            await session.close()
        }
        defer { deadline.cancel() }
        var completed: String?
        var readings = [ContextUsage]()
        for await event in session.events {
            if case .turnCompleted(.completed) = event.event { completed = event.nativeTurnID }
            if case let .contextUpdated(usage?) = event.event {
                readings.append(usage)
                if usage.windowTokens != nil {
                    #expect(completed != nil && event.nativeTurnID == completed)
                    break
                }
            }
        }
        await session.close()
        #expect(readings == [ContextUsage(usedTokens: 500), ContextUsage(usedTokens: 507, windowTokens: 200000, autoCompactTokens: 167000)])
        let queries = peer.clientFrames.withLock { $0.compactMap { $0["request"] }.filter { $0["subtype"] == "get_context_usage" } }
        #expect(queries == [["subtype": "get_context_usage", "detail": "summary"]])
    }

    @Test func followUpsWriteOnlyChangedSettingsAndRetryARejectedChange() async throws {
        let recorded = try RecordedClaudeServer(fixture: "claude-2.1.340-write-with-approval.ndjson")
        let replay = Task { await recorded.answerTurns(rejectOnce: "set_permission_mode") }
        defer { replay.cancel() }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: recorded.toClient, writer: { recorded.receive($0) })
        let selection = ModelSelection(instance: instance, model: "sonnet", options: ["effort": "low"])
        let request = SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                     workspacePath: "/work/demo", selection: selection, runtimeMode: .supervised, environment: [:])
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "native", request: request)
        try await session.initialize()
        var events = session.events.makeAsyncIterator()
        func send(_ selection: ModelSelection, mode: RuntimeMode = .supervised) async throws {
            try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "Continue")],
                                                  selection: selection, runtimeMode: mode))
            while let event = await events.next() {
                if case .turnCompleted = event.event { return }
            }
            Issue.record("connection ended before result")
        }
        func writes() -> [String] {
            recorded.clientFrames.withLock { frames in
                defer { frames.removeAll() }
                return frames.compactMap { $0["request"]?["subtype"]?.string ?? $0["type"]?.string }
            }
        }

        await #expect(throws: ProviderFailure.self) { try await send(selection) }
        #expect(writes() == ["initialize", "set_model", "apply_flag_settings", "set_permission_mode"])
        try await send(selection)
        #expect(writes() == ["set_permission_mode", "user"])
        try await send(selection)
        #expect(writes() == ["user"])
        var changed = selection
        changed.options["effort"] = "high"
        try await send(changed)
        #expect(writes() == ["apply_flag_settings", "user"])
        try await send(changed, mode: .autoAcceptEdits)
        #expect(writes() == ["set_permission_mode", "user"])
        changed.model = nil
        try await send(changed, mode: .autoAcceptEdits)
        #expect(recorded.clientFrames.withLock { $0.first?["request"]?["model"]?.string } == "default")
        #expect(writes() == ["set_model", "user"])
        changed.model = "default"
        try await send(changed, mode: .autoAcceptEdits)
        #expect(writes() == ["user"])
        changed.options["effort"] = "default"
        try await send(changed, mode: .autoAcceptEdits)
        #expect(recorded.clientFrames.withLock { $0.first?["request"]?["settings"]?["effortLevel"] } == JSONValue.null)
        #expect(writes() == ["apply_flag_settings", "user"])
        changed.options.removeValue(forKey: "effort")
        try await send(changed, mode: .autoAcceptEdits)
        #expect(writes() == ["user"])
        await session.close()
    }

    @Test func writeTurnWithApprovalRecordedOn2_1_340() async throws {
        let recorded = try RecordedClaudeServer(fixture: "claude-2.1.340-write-with-approval.ndjson")
        let replay = Task { await recorded.run() }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: recorded.toClient, writer: { recorded.receive($0) })
        let selection = ModelSelection(instance: instance, model: "sonnet", options: ["effort": "low"])
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "7E86BA6D-BE44-450C-BBEE-48B89B7D8EC6",
                                    request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                            workspacePath: "/work/demo", selection: selection,
                                                            runtimeMode: .supervised, environment: [:]))
        try await session.initialize()
        var iterator = session.events.makeAsyncIterator()
        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "7E86BA6D-BE44-450C-BBEE-48B89B7D8EC6"))
        guard case let .modelsPublished(models) = await iterator.next()?.event else { Issue.record("expected models"); return }
        #expect(models.first?.id == "sonnet")
        #expect(models.first?.efforts.contains("low") == true)

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "Use the Write tool to create hello.txt with the exact content hi. Then stop.")],
                                              selection: selection, runtimeMode: .supervised))
        var events: [SessionEvent] = []
        while let event = await iterator.next() {
            events.append(event)
            if case let .requestOpened(request) = event.event {
                #expect(request.kind == .fileChangeApproval)
                #expect(request.paths == ["/work/demo/hello.txt"])
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept, optionID: "allow"))
            }
            if case .turnCompleted = event.event { break }
        }
        await replay.value
        #expect(recorded.mismatches.withLock { $0 } == [])

        let kinds = events.map(\.event)
        #expect(kinds.last == .turnCompleted(.completed))
        #expect(kinds.contains { if case let .textDelta(_, kind, text) = $0 { kind == .reasoning && text.contains("The user asked") } else { false } })
        #expect(kinds.contains { if case let .textDelta(_, kind, text) = $0 { kind == .assistantMessage && text.contains("Created `hello.txt`") } else { false } })
        let file = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .fileChange { item } else { nil } }.first
        #expect(file?.fileChanges?.first?.path == "/work/demo/hello.txt")
        #expect(file?.fileChanges?.first?.kind == .add)
        #expect(kinds.contains(.usageUpdated(Usage(inputTokens: 35108, cachedInputTokens: 17408, outputTokens: 639, reasoningTokens: 510))))
        let readings = kinds.compactMap { if case let .contextUpdated(context) = $0 { context } else { nil } }
        #expect(readings.map(\.usedTokens) == [17865, 18505])
        await session.close()
    }

    @Test func approvalMappingSeparatesCommandsFilesAndOtherTools() {
        let bash: JSONValue = ["tool_name": "Bash", "input": ["command": "ls -la"], "decision_reason": "run shell"]
        let bashReq = ClaudeMapping.approval(id: "r1", request: bash, workspace: "/w")
        #expect(bashReq.kind == .commandApproval && bashReq.autoApproveAfterGuardrails)

        let write: JSONValue = ["tool_name": "Write", "input": ["file_path": "/w/a.txt"]]
        let file = ClaudeMapping.approval(id: "r2", request: write, workspace: "/w")
        #expect(file.kind == .fileChangeApproval && file.paths == ["/w/a.txt"] && file.autoApproveAfterGuardrails)

        let mcpBrowser: JSONValue = ["tool_name": "mcp__veil__veil_browser_open", "input": ["url": "https://example.com"]]
        let mcpReq = ClaudeMapping.approval(id: "r3", request: mcpBrowser, workspace: "/w")
        #expect(mcpReq.kind == .permissionApproval && mcpReq.autoApproveAfterGuardrails)

        let askUser: JSONValue = ["tool_name": "AskUserQuestion", "input": ["questions": []]]
        #expect(!ClaudeMapping.approval(id: "r4", request: askUser, workspace: "/w").autoApproveAfterGuardrails)

        let richAsk: JSONValue = [
            "tool_name": "AskUserQuestion",
            "input": [
                "questions": [[
                    "question": "Which targets?",
                    "header": "Targets",
                    "multiSelect": true,
                    "options": [
                        ["label": "macOS (Recommended)", "description": "Desktop app"],
                        ["label": "iOS", "description": "Mobile companion"]
                    ]
                ]]
            ]
        ]
        let askReq = ClaudeMapping.approval(id: "r4b", request: richAsk, workspace: "/w")
        #expect(askReq.kind == .question)
        #expect(!askReq.autoApproveAfterGuardrails)
        #expect(askReq.questions.count == 1)
        #expect(askReq.questions[0].multiSelect == true)
        #expect(askReq.questions[0].options.map(\.recommended) == [true, false])
        #expect(ClaudeMapping.askQuestions(richAsk["input"] ?? .object([:])).first?.id == "Which targets?")

        let exitPlan: JSONValue = ["tool_name": "ExitPlanMode", "input": [:]]
        #expect(!ClaudeMapping.approval(id: "r5", request: exitPlan, workspace: "/w").autoApproveAfterGuardrails)
    }

    @Test func askUserQuestionRespondSendsUpdatedInputAnswers() async throws {
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let sent = OSAllocatedUnfairLock(initialState: [JSONValue]())
        let connection = ClaudeConnection(input: toClient, writer: { data in
            if let msg = try? JSONValue.parse(data.dropLast()) {
                sent.withLock { $0.append(msg) }
                if msg["type"]?.string == "control_request",
                   let reqID = msg["request_id"]?.string {
                    var line = try! JSONValue.object([
                        "type": "control_response",
                        "response": ["subtype": "success", "request_id": .string(reqID), "response": ["models": []]]
                    ]).serialized()
                    line.append(0x0A)
                    output.yield(line)
                }
            }
            return true
        })
        let instance = InstanceID("pin_claude")
        let session = ClaudeSession(
            connection: connection,
            process: nil,
            nativeID: "sess-ask",
            request: SessionRequest(
                threadID: ThreadID("thr_ask"),
                sessionID: SessionID("ses_ask"),
                instanceID: instance,
                workspacePath: "/w",
                selection: ModelSelection(instance: instance),
                runtimeMode: .supervised,
                environment: [:]
            )
        )
        try await session.initialize()

        let controlFrame: JSONValue = [
            "type": "control_request",
            "request_id": "req-ask-1",
            "request": [
                "subtype": "can_use_tool",
                "tool_name": "AskUserQuestion",
                "input": [
                    "questions": [[
                        "id": "db",
                        "header": "DB",
                        "question": "Which DB?",
                        "options": [["label": "Postgres"], ["label": "SQLite"]]
                    ]]
                ]
            ]
        ]
        var line = try controlFrame.serialized()
        line.append(0x0A)
        output.yield(line)

        var opened: AgentRequest?
        for await envelope in session.events {
            if case let .requestOpened(req) = envelope.event {
                opened = req
                break
            }
        }
        let req = try #require(opened)
        #expect(req.kind == .question)

        try await session.respond(
            nativeRequestID: req.nativeID,
            kind: .question,
            decision: RequestDecision(kind: .answer, answers: [.init(questionID: "db", values: ["Postgres", "SQLite"])])
        )

        let responses = sent.withLock { $0.filter { $0["type"]?.string == "control_response" } }
        let answerPayload = try #require(responses.last?["response"]?["response"])
        #expect(answerPayload["behavior"] == "allow")
        #expect(answerPayload["updatedInput"]?["answers"]?["db"] == "Postgres, SQLite")
        await session.close()
    }

    @Test func multiBlockAssistantUsesDistinctIDsAndFileChangeCountsPatchLines() async throws {
        let record = ClaudeMapping.fileChange(path: "/w/f.swift", result: [
            "filePath": "/w/f.swift",
            "structuredPatch": [[
                "lines": ["--- a/f.swift", "+++ b/f.swift", " unchanged", "-old1", "-old2", "+new1"],
            ]],
        ])
        #expect(record.additions == 1 && record.deletions == 2)

        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        @Sendable func send(_ msg: JSONValue) {
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let responder = Task {
            for await msg in inbox {
                if let _ = msg["request"]?["subtype"]?.string, let id = msg["request_id"] {
                    send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": [:]]])
                } else if msg["type"] == "user" {
                    send(["type": "assistant", "message": ["id": "msg-1", "content": [
                        ["type": "thinking", "thinking": "step 1"],
                        ["type": "text", "text": "answer"],
                    ]]])
                    send(["type": "result", "subtype": "success", "is_error": false])
                }
            }
        }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "7E86BA6D-BE44-450C-BBEE-48B89B7D8EC6",
                                    request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                            workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                                            runtimeMode: .autoAcceptEdits, environment: [:]))
        try await session.initialize()
        var iterator = session.events.makeAsyncIterator()
        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "hi")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .autoAcceptEdits))
        var itemIDs: [(ItemKind, String)] = []
        while let event = await iterator.next() {
            if case let .itemCompleted(item) = event.event {
                itemIDs.append((item.kind, item.nativeID))
            }
            if case .turnCompleted = event.event { break }
        }
        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()
        #expect(itemIDs.count == 2)
        #expect(itemIDs[0] == (.reasoning, "claude-msg-1-0"))
        #expect(itemIDs[1] == (.assistantMessage, "claude-msg-1-1"))
    }

    @Test func streamEventsUseMessageStartIDAndSettleOnBlockStopAndRedactedAssistant() async throws {
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        @Sendable func send(_ msg: JSONValue) {
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let responder = Task {
            for await msg in inbox {
                if msg["request"]?["subtype"]?.string != nil, let id = msg["request_id"] {
                    send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": [:]]])
                } else if msg["type"] == "user" {
                    send(["type": "stream_event", "event": ["type": "message_start", "message": ["id": "msg-stream", "role": "assistant"]]])
                    send(["type": "stream_event", "event": ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "First "]]])
                    send(["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "thought"]]])
                    send(["type": "stream_event", "event": ["type": "content_block_stop", "index": 0]])
                    // Subsequent redacted assistant block arrives empty, then text streams without block_stop before assistant.
                    send(["type": "assistant", "message": ["id": "msg-stream", "content": [["type": "thinking", "thinking": ""]]]])
                    send(["type": "stream_event", "event": ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]]])
                    send(["type": "stream_event", "event": ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "Answer"]]])
                    send(["type": "assistant", "message": ["id": "msg-stream", "content": [["type": "thinking", "thinking": ""], ["type": "text", "text": ""]]]])
                    send(["type": "result", "subtype": "success", "is_error": false])
                }
            }
        }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "7E86BA6D-BE44-450C-BBEE-48B89B7D8EC6",
                                    request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                            workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                                            runtimeMode: .autoAcceptEdits, environment: [:]))
        try await session.initialize()
        var iterator = session.events.makeAsyncIterator()
        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "hi")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .autoAcceptEdits))
        var events: [AgentEvent] = []
        while let event = await iterator.next() {
            events.append(event.event)
            if case .turnCompleted = event.event { break }
        }
        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()

        let reasoningDeltas = events.compactMap { if case let .textDelta(id, .reasoning, text) = $0 { (id, text) } else { nil } }
        #expect(reasoningDeltas.map(\.0) == ["claude-msg-stream-0", "claude-msg-stream-0"])
        #expect(reasoningDeltas.map(\.1) == ["First ", "thought"])

        let reasoningDone = try #require(events.firstIndex {
            if case let .itemCompleted(item) = $0 { item.nativeID == "claude-msg-stream-0" && item.kind == .reasoning } else { false }
        })
        let textStart = try #require(events.firstIndex {
            if case let .textDelta(id, .assistantMessage, _) = $0 { id == "claude-msg-stream-1" } else { false }
        })
        #expect(reasoningDone < textStart)
        #expect(events.contains {
            if case let .itemCompleted(item) = $0 { item.nativeID == "claude-msg-stream-1" && item.kind == .assistantMessage } else { false }
        })
    }

    @Test func compactSendsSlashCompactAndUpdatesContextOnBoundary() async throws {
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        let send: @Sendable (JSONValue) -> Void = { msg in
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let sentPrompts = OSAllocatedUnfairLock(initialState: [String]())
        let responder = Task {
            for await msg in inbox {
                if msg["request"]?["subtype"]?.string != nil, let id = msg["request_id"] {
                    send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": [:]]])
                } else if msg["type"] == "user" {
                    let text = msg["message"]?["content"]?.array?.first?["text"]?.string ?? ""
                    sentPrompts.withLock { $0.append(text) }
                    let uuid = msg["uuid"]?.string ?? ""
                    send(["type": "command_lifecycle", "state": "started", "command_uuid": .string(uuid)])
                    send(["type": "system", "subtype": "compact_boundary", "compact_metadata": ["pre_tokens": 90_000, "post_tokens": 12_500]])
                    send(["type": "result", "subtype": "success", "is_error": false])
                }
            }
        }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "7E86BA6D-BE44-450C-BBEE-48B89B7D8EC6",
                                    request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                            workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                                            runtimeMode: .autoAcceptEdits, environment: [:]))
        try await session.initialize()
        var iterator = session.events.makeAsyncIterator()
        try await session.compact()
        var events: [AgentEvent] = []
        while let event = await iterator.next() {
            events.append(event.event)
            if case .turnCompleted = event.event { break }
        }
        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()

        #expect(ClaudeDriver.capabilities.compaction)
        #expect(sentPrompts.withLock { $0 } == ["/compact"])
        #expect(events.contains(.contextUpdated(ContextUsage(usedTokens: 12_500))))
        #expect(events.last == .turnCompleted(.completed))
    }

    @Test func completedToolCallPreservesArgumentsSummaryAlongsideResultSummary() async throws {
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        let send: @Sendable (JSONValue) -> Void = { msg in
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let responder = Task {
            for await msg in inbox {
                if msg["request"]?["subtype"]?.string != nil, let id = msg["request_id"] {
                    send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": [:]]])
                } else if msg["type"] == "user" {
                    send(["type": "assistant", "message": ["id": "msg-tool", "content": [[
                        "type": "tool_use",
                        "id": "tool-1",
                        "name": "mcp__veil__veil_browser_act",
                        "input": ["epoch": 11, "page": "p1", "steps": [["click": ["target": "@30"]]]],
                    ]]]])
                    send(["type": "user", "message": ["content": [[
                        "type": "tool_result",
                        "tool_use_id": "tool-1",
                        "is_error": true,
                        "content": [["type": "text", "text": "no_match"]],
                    ]]]])
                    send(["type": "result", "subtype": "success", "is_error": false])
                }
            }
        }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "7E86BA6D-BE44-450C-BBEE-48B89B7D8EC6",
                                    request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                            workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                                            runtimeMode: .autoAcceptEdits, environment: [:]))
        try await session.initialize()
        var iterator = session.events.makeAsyncIterator()
        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "click")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .autoAcceptEdits))
        var completedItem: AgentItem?
        while let event = await iterator.next() {
            if case let .itemCompleted(item) = event.event, item.nativeID == "tool-1" {
                completedItem = item
            }
            if case .turnCompleted = event.event { break }
        }
        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()

        let item = try #require(completedItem)
        #expect(item.status == .failed)
        #expect(item.toolCall?.tool == "mcp__veil__veil_browser_act")
        #expect(item.toolCall?.argumentsSummary?.contains("\"epoch\":11") == true)
        #expect(item.toolCall?.resultSummary == "no_match")
    }

    @Test func claudeAuditRegressionsTodoPlanSearchElicitationResetAndRateLimit() async throws {
        // 1. TodoWrite -> PlanDetails, WebSearch/WebFetch -> .webSearch, ExitPlanMode -> plan approval, empty usage -> nil.
        let todo = ClaudeMapping.todoPlan(["todos": [
            ["content": "Read files", "status": "completed"],
            ["content": "Fix bug", "status": "in_progress"],
        ]])
        #expect(todo?.steps == [.init(text: "Read files", status: .completed), .init(text: "Fix bug", status: .inProgress)])

        let searchItem = ClaudeMapping.toolItem(id: "ws-1", block: ["name": "WebSearch", "input": ["query": "swift 6"]], status: .completed)
        #expect(searchItem.kind == .webSearch && searchItem.text == "swift 6")

        let exitPlan = ClaudeMapping.approval(id: "ep-1", request: ["tool_name": "ExitPlanMode", "input": ["plan": "Step 1\nStep 2"]], workspace: "/w")
        #expect(exitPlan.kind == .permissionApproval && exitPlan.reason == "Step 1\nStep 2" && !exitPlan.autoApproveAfterGuardrails)

        let suggested = ClaudeMapping.approval(id: "perm-s", request: [
            "tool_name": "Write",
            "input": ["file_path": "/w/a.txt"],
            "permission_suggestions": [["type": "addRules", "rules": [["toolName": "Write"]]]],
        ], workspace: "/w")
        #expect(suggested.options.contains { $0.kind == .acceptForSession })

        #expect(ClaudeMapping.usage([:]) == nil)

        // 2. conversation_reset, rate_limit_event, elicitation control request in live session loop.
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        let send: @Sendable (JSONValue) -> Void = { msg in
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let sentControlResponses = OSAllocatedUnfairLock(initialState: [JSONValue]())
        let responder = Task {
            for await msg in inbox {
                if msg["type"] == "control_response" {
                    sentControlResponses.withLock { $0.append(msg) }
                } else if msg["request"]?["subtype"]?.string != nil, let id = msg["request_id"] {
                    send(["type": "control_response", "response": [
                        "subtype": "success",
                        "request_id": id,
                        "response": ["models": [["value": "sonnet", "supportsFastMode": true]]],
                    ]])
                } else if msg["type"] == "user" {
                    send(["type": "conversation_reset"])
                    send(["type": "rate_limit_event", "rate_limit_info": ["status": "rejected", "resetsAt": 1_800_000_000]])
                    send(["type": "control_request", "request_id": "elicit-1", "request": [
                        "subtype": "elicitation",
                        "server_name": "github",
                        "message": "Enter token",
                        "requested_schema": ["type": "object", "properties": ["token": ["type": "string", "title": "Token", "format": "password"]]],
                    ]])
                }
            }
        }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "ses-cl",
                                    request: SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance,
                                                            workspacePath: "/w", selection: ModelSelection(instance: instance, model: "sonnet"),
                                                            runtimeMode: .supervised, environment: [:]))
        try await session.initialize()
        var iter = session.events.makeAsyncIterator()
        #expect(await iter.next()?.event == .sessionReady(nativeSessionID: "ses-cl"))
        guard case let .modelsPublished(models)? = await iter.next()?.event else { Issue.record("expected models"); return }
        #expect(models.first?.serviceTiers.map(\.id) == ["fast"])

        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "hi")],
                                              selection: ModelSelection(instance: instance, model: "sonnet"), runtimeMode: .supervised))
        var sawReset = false
        while let ev = await iter.next() {
            if ev.event == .contextUpdated(nil) { sawReset = true }
            if case let .requestOpened(req) = ev.event, req.nativeID == "elicit-1" {
                #expect(req.kind == .mcpElicitation && req.questions.first?.id == "token")
                try await session.respond(nativeRequestID: "elicit-1", kind: .mcpElicitation,
                                          decision: RequestDecision(kind: .accept, answers: [.init(questionID: "token", values: ["sec-123"])]))
                break
            }
        }
        #expect(sawReset)
        try await Task.sleep(for: .milliseconds(30))
        let replies = sentControlResponses.withLock { $0 }
        #expect(replies.first?["response"]?["response"]?["action"] == "accept")
        #expect(replies.first?["response"]?["response"]?["content"]?["token"] == "sec-123")

        // Emit 429 error result so rateLimitResetAt is preserved on turnCompleted(.limited).
        send(["type": "result", "subtype": "error_during_execution", "is_error": true, "api_error_status": 429])
        while let ev = await iter.next() {
            if case let .turnCompleted(outcome) = ev.event {
                #expect(outcome == .limited(resetAt: Date(timeIntervalSince1970: 1_800_000_000)))
                break
            }
        }
        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()
    }

    @Test func setRuntimeModeAndInterruptSettlePendingApprovals() async throws {
        let mcpReq = ClaudeMapping.approval(
            id: "r-mcp",
            request: ["tool_name": "mcp__veil__veil_browser_open", "input": ["url": "https://example.com"]],
            workspace: "/w"
        )
        #expect(mcpReq.builtinVeilMCP)
        #expect(mcpReq.options.map(\.kind) == [.accept, .decline, .cancel])

        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        let send: @Sendable (JSONValue) -> Void = { msg in
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let sent = OSAllocatedUnfairLock(initialState: [JSONValue]())
        let responder = Task {
            for await msg in inbox {
                sent.withLock { $0.append(msg) }
                if msg["type"] == "control_request", let id = msg["request_id"] {
                    send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": .object([:])]])
                } else if msg["type"] == "user" {
                    send(["type": "control_request", "request_id": "use-1", "request": [
                        "subtype": "can_use_tool",
                        "tool_name": "Bash",
                        "tool_use_id": "tu-1",
                        "input": ["command": "ls"],
                    ]])
                }
            }
        }
        let instance = InstanceID("pin_claude")
        let connection = ClaudeConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        })
        let session = ClaudeSession(connection: connection, process: nil, nativeID: "ses-cl-2",
                                    request: SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance,
                                                            workspacePath: "/w", selection: ModelSelection(instance: instance, model: "sonnet"),
                                                            runtimeMode: .supervised, environment: [:]))
        try await session.initialize()
        var iter = session.events.makeAsyncIterator()
        _ = await iter.next() // sessionReady

        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "run")],
                                              selection: ModelSelection(instance: instance, model: "sonnet"), runtimeMode: .supervised))
        while let ev = await iter.next() {
            if case let .requestOpened(req) = ev.event, req.nativeID == "use-1" { break }
        }

        // 1. Mid-turn switch sends set_permission_mode and deduplicates identical requests.
        try await session.setRuntimeMode(.auto)
        try await session.setRuntimeMode(.auto)
        let modeRequests = sent.withLock { $0 }.filter { $0["request"]?["subtype"] == "set_permission_mode" }
        #expect(modeRequests.compactMap { $0["request"]?["mode"]?.string } == ["manual", "auto"])

        // 2. Interrupt settles any pending approval with interrupt: true and withdraws it.
        try await session.interrupt()
        var withdrawn: String?
        while let ev = await iter.next() {
            if case let .requestWithdrawn(id) = ev.event {
                withdrawn = id
                break
            }
        }
        #expect(withdrawn == "use-1")
        let allSent = sent.withLock { $0 }
        let cancelReply = try #require(allSent.first { $0["type"] == "control_response" && $0["response"]?["request_id"] == "use-1" })
        #expect(cancelReply["response"]?["response"]?["behavior"] == "deny")
        #expect(cancelReply["response"]?["response"]?["interrupt"] == true)
        #expect(allSent.contains { $0["request"]?["subtype"] == "interrupt" })

        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()
    }
}
