import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

/// Replays a session recorded from the real `zcode app-server` 0.18.4 (§7.11):
/// server frames are sent in recorded order, the adapter's own frames must
/// match what it sent live, and response ids are remapped.
final class RecordedZCodeServer: Sendable {
    let toClient: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let inbox: AsyncStream<JSONValue>
    private let inboxContinuation: AsyncStream<JSONValue>.Continuation
    private let frames: [(outbound: Bool, message: JSONValue)]
    let mismatches = OSAllocatedUnfairLock(initialState: [String]())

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
        inboxContinuation.yield(message)
        return true
    }

    private func send(_ message: JSONValue) {
        var line = try! message.serialized()
        line.append(0x0A)
        output.yield(line)
    }

    func run() async {
        var ids: [Int64: JSONValue] = [:]
        var inbound = inbox.makeAsyncIterator()
        for (index, frame) in frames.enumerated() {
            guard frame.outbound else {
                var message = frame.message
                if message["method"] == nil, let recorded = message["id"]?.int, let actual = ids[recorded], case var .object(object) = message {
                    object["id"] = actual
                    message = .object(object)
                }
                send(message)
                continue
            }
            guard let actual = await inbound.next() else {
                mismatches.withLock { $0.append("frame \(index): client went quiet") }
                break
            }
            let method = frame.message["method"]?.string
            if actual["method"]?.string != method {
                mismatches.withLock { $0.append("frame \(index): expected \(method ?? "a response"), got \(actual["method"]?.string ?? "a response")") }
            }
            if method != nil, let recorded = frame.message["id"]?.int, let id = actual["id"] {
                ids[recorded] = id
            }
            if method == "session/create" || method == "session/resume" {
                for key in ["model", "thoughtLevel"] where actual["params"]?[key] != frame.message["params"]?[key] {
                    mismatches.withLock { $0.append("frame \(index): \(key) differs from the recording") }
                }
            }
            // Reverse-request answers are deterministic; compare what was sent.
            // Historically recorded runtimePreferences had the two flags true;
            // we intentionally pin them false so Veil retains interactive control.
            if method == nil, let expected = frame.message["result"], !expected.isNullOrEmptyObject {
                if expected["modelContextBudgetStrategy"] != nil, var obj = expected.object {
                    obj["agentAlwaysBackgroundEnabled"] = false
                    obj["askUserQuestionAutoResolutionEnabled"] = false
                    if actual["result"] != .object(obj) {
                        mismatches.withLock { $0.append("frame \(index): runtimePreferences differs from expectation") }
                    }
                } else if actual["result"] != expected {
                    mismatches.withLock { $0.append("frame \(index): answer differs from the recording") }
                }
            }
        }
        output.finish()
    }
}

private extension JSONValue {
    /// `{}` answers (e.g. the compacted `{language: null}`) compare loosely.
    var isNullOrEmptyObject: Bool {
        if isNull { return true }
        if case let .object(object) = self { return object.isEmpty }
        return false
    }
}

@Suite struct RecordedZCodeTests {
    @Test func writeWithPermissionRecordedOn0_18_4() async throws {
        let recorded = try RecordedZCodeServer(fixture: "zcode-0.18.4-write-with-permission.ndjson")
        let replay = Task { await recorded.run() }
        let instance = InstanceID("pin_x")
        let server = ZCodeAppServer(rpc: JSONRPCConnection(input: recorded.toClient, writer: { recorded.receive($0) }), process: nil, observer: nil)
        let selection = ModelSelection(instance: instance, model: "7039641d-4a91-44d9-b22c-7f5565cbf8c5/glm-5.3", options: ["effort": "max"])
        let request = SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                     workspacePath: "/w", selection: selection, runtimeMode: .supervised, environment: [:])
        let session = try await server.openSession(request)
        var iterator = session.events.makeAsyncIterator()
        guard let ready = await iterator.next(), case .sessionReady = ready.event else {
            Issue.record("no sessionReady"); return
        }

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "write hello.txt")],
                                              selection: selection, runtimeMode: .supervised))
        var events: [SessionEvent] = []
        while let event = await iterator.next() {
            events.append(event)
            if case let .requestOpened(request) = event.event {
                let accept = try #require(request.options.first { $0.kind == .accept })
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind,
                                          decision: RequestDecision(kind: .accept, optionID: accept.id))
            }
            if case .turnCompleted = event.event { break }
        }
        await session.close()

        let kinds = events.map(\.event)
        let catalog = try #require(kinds.compactMap { if case let .modelsPublished(models) = $0 { models } else { nil } }.first)
        #expect(catalog.count == 13)
        #expect(Set(catalog.compactMap(\.providerName)) == ["APS", "ST", "iPad"])
        #expect(Set(catalog.compactMap(\.providerID)).count == 3)
        #expect(catalog.allSatisfy { $0.id.hasPrefix(($0.providerID ?? "") + "/") })
        // The turn id is native, never fabricated, and present on every turn event.
        // (The model catalog is published ahead of the turn, straight from the recording.)
        #expect(kinds.contains(.turnStarted(nativeTurnID: "turn_970c7b95-a937-4872-97ae-61f871bfdacd")))
        #expect(kinds.last == .turnCompleted(.completed))
        #expect(events.allSatisfy { $0.nativeTurnID == nil || $0.nativeTurnID == "turn_970c7b95-a937-4872-97ae-61f871bfdacd" })

        // The approval is the agent's own, verbatim: allow_once/allow_project/deny with native ids.
        let requests = kinds.compactMap { if case let .requestOpened(request) = $0 { request } else { nil } }
        #expect(requests.count == 1)
        #expect(requests[0].kind == .fileChangeApproval)
        #expect(requests[0].options.map(\.kind) == [.accept, .acceptForSession, .decline])
        #expect(requests[0].paths == ["/w/hello.txt"])

        // The Write tool is a file-change item that runs to completion.
        let files = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .fileChange { item } else { nil } }
        #expect(files.count == 1)
        #expect(files[0].fileChanges?.first?.path == "/w/hello.txt")
        #expect(files[0].status == .completed)

        // 0.18.4 reuses one assistantMessageId for reasoning and the final
        // answer. The engine keys rows by (turn, nativeID), regardless of kind.
        var streamed = ""
        var answers = Set<String>(), reasoning = Set<String>()
        var completedText: [String] = []
        var completedReasoning: [String] = []
        for event in kinds {
            if case let .textDelta(id, kind, text) = event {
                if kind == .assistantMessage { answers.insert(id); streamed += text }
                if kind == .reasoning { reasoning.insert(id) }
            }
            if case let .itemCompleted(item) = event, item.kind == .assistantMessage { completedText.append(item.nativeID) }
            if case let .itemCompleted(item) = event, item.kind == .reasoning { completedReasoning.append(item.nativeID) }
        }
        #expect(streamed.contains("hello.txt"))
        #expect(reasoning.count == 2)
        #expect(answers.isDisjoint(with: reasoning))
        #expect(completedText.count == 1)
        #expect(Set(completedText) == answers)
        #expect(completedReasoning.count == 2)
        #expect(Set(completedReasoning) == reasoning)
        let firstReasoningDone = try #require(kinds.firstIndex { if case let .itemCompleted(item) = $0 { item.kind == .reasoning } else { false } })
        let fileStarted = try #require(kinds.firstIndex { if case let .itemStarted(item) = $0 { item.kind == .fileChange } else { false } })
        let secondReasoningDone = try #require(kinds.lastIndex { if case let .itemCompleted(item) = $0 { item.kind == .reasoning } else { false } })
        let answerStarted = try #require(kinds.firstIndex { if case let .textDelta(_, kind, _) = $0 { kind == .assistantMessage } else { false } })
        #expect(firstReasoningDone < fileStarted)
        #expect(secondReasoningDone > fileStarted && secondReasoningDone < answerStarted)

        // Usage arrives with the completion.
        #expect(kinds.contains { if case .usageUpdated = $0 { true } else { false } })
        let readings = kinds.compactMap { if case let .contextUpdated(context) = $0 { context } else { nil } }
        #expect(readings.map(\.usedTokens) == [15578, 262772])
        #expect(readings.last?.windowTokens == 500000)

        // Resume on the same server replays the recorded second half.
        let resumed = try await server.openSession(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_y"), instanceID: instance,
                                                                  workspacePath: "/w", selection: selection, runtimeMode: .supervised,
                                                                  resumeNativeSessionID: "sess_743d85ed-7f36-4052-9c15-6ac26951a1ab", environment: [:]))
        var iterator2 = resumed.events.makeAsyncIterator()
        guard let ready2 = await iterator2.next(), case let .sessionReady(id2) = ready2.event else {
            Issue.record("no resume ready"); return
        }
        #expect(id2 == "sess_743d85ed-7f36-4052-9c15-6ac26951a1ab")
        await resumed.close()
        await replay.value
        #expect(recorded.mismatches.withLock { $0 } == [])
    }

    @Test(arguments: [false, true])
    func implicitEffortUsesTheSelectedModelsCatalogBeforeSending(resume: Bool) async throws {
        // Like the picker and CLI, name the model without an effort override.
        // A bare model ref is rejected by both create and setModel on 0.18.4.
        let peer = ScriptedZCodeServer(answers: [
            resume ? "session/resume" : "session/create": [
                "session": ["sessionId": "s"],
                "settings": ["model": [
                    "current": ["providerId": "p", "modelId": "flash", "options": ["reasoningLevel": "enabled"]],
                    "available": [
                        ["ref": ["providerId": "p", "modelId": "flash"],
                         "reasoning": ["levels": [["value": "disabled"], ["value": "enabled"]], "defaultLevel": "enabled"]],
                        ["ref": ["providerId": "p", "modelId": "glm-5.3"],
                         "reasoning": ["levels": [["value": "low"], ["value": "max"]], "defaultLevel": "max"]],
                    ],
                ]],
            ],
            "session/subscribe": [:], "session/setThoughtLevel": [:],
            "session/send": [:], "session/close": ["closed": true],
        ])
        let server = ZCodeAppServer(rpc: JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }), process: nil, observer: nil)
        let instance = InstanceID("pin_x")
        let selection = ModelSelection(instance: instance, model: "p/glm-5.3")
        let session = try await server.openSession(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"),
                                                                 instanceID: instance, workspacePath: "/w", selection: selection,
                                                                 runtimeMode: .supervised, resumeNativeSessionID: resume ? "s" : nil, environment: [:]))
        func send(_ selection: ModelSelection, _ number: Int) async throws {
            try await session.startTurn(TurnStart(turnID: TurnID("trn_\(number)"), input: [TurnInput(itemID: ItemID("itm_\(number)"), text: "x")],
                                                  selection: selection, runtimeMode: .supervised))
        }
        try await send(selection, 1)
        try await send(ModelSelection(instance: instance, model: selection.model, options: ["effort": "low"]), 2)
        try await send(ModelSelection(instance: instance, model: "p/flash", options: ["effort": ""]), 3)
        await session.close()

        let calls = peer.requests.withLock { $0 }
        #expect(calls.first?["params"]?["model"] == nil)
        #expect(calls.first?["params"]?["thoughtLevel"] == nil)
        let changes = calls.filter { $0["method"] == "session/setModel" }
        #expect(changes.map { $0["params"]?["model"]?["modelId"]?.string } == ["glm-5.3", "flash"])
        #expect(changes.map { $0["params"]?["model"]?["options"]?["reasoningLevel"]?.string } == ["max", "enabled"])
        #expect(changes.allSatisfy { $0["params"]?["persistAsWorkspaceLastUsed"] == false })
        #expect(calls.contains { $0["method"] == "session/setThoughtLevel" && $0["params"]?["thoughtLevel"] == "low" })
        #expect(calls.compactMap { $0["method"]?.string }.filter { ["session/setModel", "session/send"].contains($0) }
                == ["session/setModel", "session/send", "session/send", "session/setModel", "session/send"])
    }

    @Test(arguments: [false, true])
    func switchingProvidersChecksTheFullRefBeforeSending(wrongProvider: Bool) async throws {
        let current: JSONValue = ["providerId": "one", "modelId": "family/shared", "options": ["reasoningLevel": "low"]]
        var answers: [String: JSONValue] = [
            "session/create": ["session": ["sessionId": "s"], "settings": ["model": [
                "current": current, "available": [["ref": current, "providerLabel": "One"]],
            ]]],
            "provider/refreshRegistry": ["refreshed": true],
            "session/subscribe": [:], "session/send": [:], "session/close": [:],
        ]
        if wrongProvider { answers["session/setModel"] = ["settings": ["model": ["current": current]]] }
        let peer = ScriptedZCodeServer(answers: answers)
        let server = ZCodeAppServer(rpc: JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }), process: nil, observer: nil)
        let instance = InstanceID("pin_x")
        let session = try await server.openSession(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"),
                                                                 instanceID: instance, workspacePath: "/w", selection: .init(instance: instance),
                                                                 runtimeMode: .supervised, environment: [:]))
        await server.refreshRegistry([ModelInfo(id: "two/family/shared", defaultEffort: "high", providerID: "two", providerName: "Two")])
        let selection = ModelSelection(instance: instance, model: "two/family/shared")
        do {
            try await session.startTurn(TurnStart(turnID: TurnID("trn_1"), input: [TurnInput(itemID: ItemID("itm_1"), text: "x")],
                                                  selection: selection, runtimeMode: .supervised))
            #expect(!wrongProvider)
        } catch let failure as ProviderFailure {
            #expect(wrongProvider)
            #expect(failure.error.code == VPErrorCode.providerModelUnavailable)
        }
        await session.close()
        let calls = peer.requests.withLock { $0 }
        let change = try #require(calls.first { $0["method"] == "session/setModel" }?["params"])
        #expect(change["model"] == ["providerId": "two", "modelId": "family/shared", "options": ["reasoningLevel": "high"]])
        #expect(change["persistAsWorkspaceLastUsed"] == false)
        #expect(calls.contains { $0["method"] == "session/send" } == !wrongProvider)
    }

    @Test func resumedSessionCanReceiveMissingHistoryBeforeTheCurrentMessage() async throws {
        let peer = ScriptedZCodeServer(answers: [
            "session/resume": ["session": ["sessionId": "s"]],
            "session/subscribe": [:], "session/send": [:], "session/close": ["closed": true],
        ])
        let server = ZCodeAppServer(rpc: JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }), process: nil, observer: nil)
        let selection = ModelSelection(instance: InstanceID("pin_x"))
        let session = try await server.openSession(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"),
                                                                 instanceID: selection.instance, workspacePath: "/w", selection: selection,
                                                                 runtimeMode: .supervised, resumeNativeSessionID: "s", environment: [:]))
        let background = TurnInput(itemID: ItemID("itm_context"), text: "<veil_handoff>Earlier decision</veil_handoff>", handoffFrom: "kiro")
        let user = TurnInput(itemID: ItemID("itm_current"), text: "Continue")
        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [background, user], selection: selection, runtimeMode: .supervised))
        await session.close()
        let sends = peer.requests.withLock { $0.filter { $0["method"] == "session/send" } }
        #expect(sends.count == 1)
        #expect(sends.first?["params"]?["inputId"] == "itm_current")
        #expect(sends.first?["params"]?["content"]?.string == background.text + "\n\nContinue")
    }

    @Test func reasoningErrorsAreActionableWithoutReclassifyingOtherProtocolErrors() {
        let unavailable = JSONRPCConnection.RemoteError(code: -32603, message: "Provider Registry 中不存在 Model: [object Object]")
        #expect(ZCodeMapping.configurationFailure(unavailable, step: "configure").error.code == VPErrorCode.providerModelUnavailable)
        for message in ["Reasoning level is required for p/m", "Reasoning effort \"bad\" is not supported by p/m",
                        "Unsupported reasoning effort: bad"] {
            let error = JSONRPCConnection.RemoteError(code: -32603, message: message)
            let failure = ZCodeMapping.configurationFailure(error, step: "session/create")
            #expect(failure.error.code == VPErrorCode.providerInvalidEffort)
            #expect(failure.error.args == ["driver": "zcode"])
        }
        let other = JSONRPCConnection.RemoteError(code: -32603, message: "Other failure")
        #expect(ZCodeMapping.configurationFailure(other, step: "session/create").error.code == VPErrorCode.providerProtocolError)
        #expect(ZCodeMapping.configurationFailure(other, step: "configure").error.code == VPErrorCode.turnStartFailed)
    }

    @Test func mappingTranslatesProtocolShapes() {
        // Permission options keep their native ids; kind mapping covers the trio.
        let options: [JSONValue] = [
            ["optionId": "o1", "kind": "allow_once", "name": "允许一次", "response": ["decision": "allow", "reason": "Approved once"]],
            ["optionId": "o2", "kind": "allow_always", "name": "始终允许", "response": ["decision": "allow"]],
            ["optionId": "o3", "kind": "deny", "name": "拒绝", "response": ["decision": "deny"]],
        ]
        #expect(ZCodeMapping.options(options).map(\.kind) == [.accept, .acceptForSession, .decline])
        // The answer echoes the option's own response object, verbatim.
        #expect(ZCodeMapping.permissionResponse(options: options, decision: RequestDecision(kind: .accept, optionID: "o1"))
            == ["decision": "allow", "reason": "Approved once"])
        // A bare refusal falls back to the request's own deny option.
        #expect(ZCodeMapping.permissionResponse(options: options, decision: RequestDecision(kind: .decline, optionID: nil))
            == ["decision": "deny"])

        // Model catalog ids round-trip, including model ids that contain slashes.
        let ref = ZCodeMapping.modelRef("prov-1/devin/claude-fable-5-2", effort: "high")
        #expect(ref["providerId"]?.string == "prov-1")
        #expect(ref["modelId"]?.string == "devin/claude-fable-5-2")
        #expect(ref["options"]?["reasoningLevel"]?.string == "high")

        // Failures classify honestly.
        let unauthenticated = ZCodeMapping.failure(["code": "model_request_failed", "attribution": ["statusCode": 401]],
                                                   instance: InstanceID("pin_x"), model: nil)
        #expect(unauthenticated.code == VPErrorCode.providerNotLoggedIn)
        let missing = ZCodeMapping.failure(["code": "model_request_failed", "attribution": ["statusCode": 404]],
                                           instance: InstanceID("pin_x"), model: "m")
        #expect(missing.code == VPErrorCode.providerModelUnavailable)
        let noModel = ZCodeMapping.failure(["code": "CONFIGURATION_ERROR", "message": "Select a model before continuing"],
                                           instance: InstanceID("pin_x"), model: nil)
        #expect(noModel.code == VPErrorCode.providerNotLoggedIn)

        // ZCode 429 rate-limit maps to .limited(resetAt: nil) in turn.completed, and started tools absorb inputs.
        let zRate = ZCodeMapping.failure(["code": "model_request_failed", "attribution": ["statusCode": 429]],
                                         instance: InstanceID("pin_x"), model: "m")
        #expect(zRate.code == VPErrorCode.providerRateLimited)

        var streamedEvents: [AgentEvent] = []
        let zEvents = ZCodeEvents()
        zEvents.handle([
            "type": "tool.updated",
            "turnId": "t1",
            "payload": ["kind": "started", "toolCallId": "zc-1", "toolName": "Bash", "input": ["command": "echo ok"]],
        ], instance: InstanceID("pin_x"), model: "m") { streamedEvents.append($0.event) }
        zEvents.handle([
            "type": "turn.completed",
            "turnId": "t1",
            "payload": ["status": "failed", "error": ["code": "model_request_failed", "attribution": ["statusCode": 429]]],
        ], instance: InstanceID("pin_x"), model: "m") { streamedEvents.append($0.event) }

        #expect(streamedEvents.contains {
            if case let .itemStarted(item) = $0 { item.nativeID == "zc-1" && item.command?.command == "echo ok" } else { false }
        })
        #expect(streamedEvents.contains(.turnCompleted(.limited(resetAt: nil))))

        let startedTool = ZCodeMapping.toolItem(
            toolCallID: "zc-2",
            toolName: "Bash",
            input: ["command": "ls"],
            result: nil,
            error: nil,
            completed: false,
            durationMs: nil
        )
        #expect(startedTool?.command?.command == "ls" && startedTool?.status == .inProgress)
    }

    @Test func interactionReannounceDedupesAndCachesReplies() async throws {
        let peer = ScriptedZCodeServer(answers: [
            "session/create": [
                "session": ["sessionId": "s"],
                "settings": ["model": ["current": ["providerId": "p", "modelId": "m"]]],
            ],
            "session/subscribe": [:],
            "session/close": ["closed": true],
        ])
        let server = ZCodeAppServer(rpc: JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }), process: nil, observer: nil)
        let instance = InstanceID("pin_x")
        let session = try await server.openSession(SessionRequest(
            threadID: ThreadID("thr_x"),
            sessionID: SessionID("ses_x"),
            instanceID: instance,
            workspacePath: "/w",
            selection: ModelSelection(instance: instance),
            runtimeMode: .supervised,
            environment: [:]
        ))

        let collector = Task { () -> [AgentRequest] in
            var opened: [AgentRequest] = []
            for await env in session.events {
                if case let .requestOpened(req) = env.event {
                    opened.append(req)
                }
            }
            return opened
        }

        let params: JSONValue = [
            "requestId": "perm-1",
            "sessionId": "s",
            "toolCallId": "call-1",
            "toolName": "Write",
            "input": ["file_path": "/w/a.txt"],
            "options": [
                ["optionId": "allow_once", "kind": "allow_once", "name": "Allow once", "response": ["decision": "allow", "reason": "ok"]],
                ["optionId": "deny", "kind": "deny", "name": "Deny", "response": ["decision": "deny"]],
            ],
        ]
        #expect(session.handle(request: "srv-1", method: "interaction/requestPermission", params: params))
        #expect(session.handle(request: "srv-2", method: "interaction/requestPermission", params: params))

        try await session.respond(nativeRequestID: "perm-1", kind: .fileChangeApproval, decision: RequestDecision(kind: .accept, optionID: "allow_once"))

        // Late reannounce after resolution returns cached reply without reopening.
        #expect(session.handle(request: "srv-3", method: "interaction/requestPermission", params: params))

        let replies = await peer.waitForRequests(5)
        let replyIDs = Set(replies.compactMap { $0["id"]?.string })
        #expect(replyIDs == ["srv-1", "srv-2", "srv-3"])
        #expect(replies.filter { $0["id"]?.string != nil }.allSatisfy { $0["result"] == ["decision": "allow", "reason": "ok"] })

        await session.close()
        let opened = await collector.value
        #expect(opened.count == 1)
    }

    @Test func userInputExitPlanModeAndFeedbackMapping() {
        // Permission option kinds and feedback propagation.
        let permOptions: [JSONValue] = [
            ["optionId": "a1", "kind": "allow", "response": ["decision": "allow"]],
            ["optionId": "a2", "kind": "allow_session", "response": ["decision": "allow"]],
            ["optionId": "d1", "kind": "reject_always", "response": ["decision": "deny", "reason": "default deny"]],
        ]
        #expect(ZCodeMapping.options(permOptions).map(\.kind) == [.accept, .acceptForSession, .declineForSession])
        #expect(
            ZCodeMapping.permissionResponse(
                options: permOptions,
                decision: RequestDecision(kind: .decline, optionID: "d1", feedback: "use git worktree instead")
            ) == ["decision": "deny", "reason": "use git worktree instead"]
        )

        // AskUserQuestion via input.questions uses full question text as id.
        let askReq = ZCodeMapping.userInputRequest(id: "u1", params: [
            "toolCallId": "call-ask",
            "input": ["questions": [[
                "header": "Target",
                "question": "Which environment?",
                "multiSelect": true,
                "options": [
                    ["label": "Staging", "value": "staging"],
                    ["label": "Prod", "value": "prod"],
                ],
            ]]],
        ])
        #expect(askReq.questions.count == 1)
        #expect(askReq.questions[0].id == "Which environment?")
        #expect(askReq.questions[0].header == "Target")
        let askResp = ZCodeMapping.userInputResponse(
            decision: RequestDecision(kind: .answer, answers: [.init(questionID: "Which environment?", values: ["Staging", "Prod"])]),
            params: [
                "input": ["questions": [[
                    "header": "Target",
                    "question": "Which environment?",
                    "options": [["label": "Staging", "value": "staging"], ["label": "Prod", "value": "prod"]],
                ]]],
            ]
        )
        #expect(askResp == [
            "action": "accept",
            "content": ["answer_0": "staging, prod", "answers": ["Which environment?": "staging, prod"]],
        ])

        // ExitPlanMode exposes plan text and translates "Approve" -> "approve".
        let planParams: JSONValue = [
            "toolCallId": "call-plan",
            "schema": ["interaction": "plan_approval", "toolName": "ExitPlanMode"],
            "input": ["plan": "1. Edit A\n2. Test B"],
            "questions": [[
                "header": "Plan",
                "question": "Review this implementation plan.",
                "options": [["label": "Approve", "value": "approve"]],
            ]],
        ]
        let planReq = ZCodeMapping.userInputRequest(id: "u2", params: planParams)
        #expect(planReq.reason == "1. Edit A\n2. Test B")
        #expect(planReq.questions[0].id == "Review this implementation plan.")
        let planApprove = ZCodeMapping.userInputResponse(
            decision: RequestDecision(kind: .answer, answers: [.init(questionID: "Review this implementation plan.", values: ["Approve"])]),
            params: planParams
        )
        #expect(planApprove == [
            "action": "accept",
            "content": ["answers": ["Review this implementation plan.": "approve"], "answer_0": "approve"],
        ])
        let planDecline = ZCodeMapping.userInputResponse(
            decision: RequestDecision(kind: .decline, feedback: "Keep step 1 smaller"),
            params: planParams
        )
        #expect(planDecline == ["action": "decline", "reason": "Keep step 1 smaller"])
    }

    @Test func toolSuccessFalseBashExitCodeProgressAndBatch() {
        let events = ZCodeEvents()
        var stream: [AgentEvent] = []

        events.handle(["type": "turn.started", "turnId": "t1"], instance: InstanceID("pin_x"), model: nil) { stream.append($0.event) }
        events.handle([
            "type": "tool.updated", "turnId": "t1",
            "payload": ["kind": "started", "toolCallId": "b1", "toolName": "bash", "input": ["command": "missing_cmd"]],
        ], instance: InstanceID("pin_x"), model: nil) { stream.append($0.event) }
        events.handle([
            "type": "tool.updated", "turnId": "t1",
            "payload": ["kind": "progress", "toolCallId": "b1", "stdoutTail": "running step 1"],
        ], instance: InstanceID("pin_x"), model: nil) { stream.append($0.event) }
        events.handle([
            "type": "tool.updated", "turnId": "t1",
            "payload": ["kind": "result", "toolCallId": "b1", "duration": 25,
                        "result": ["success": false, "content": "command not found", "perf": ["exitCode": 127]]],
        ], instance: InstanceID("pin_x"), model: nil) { stream.append($0.event) }

        let bashProgress = stream.compactMap { if case let .itemUpdated(i) = $0, i.nativeID == "b1" { i } else { nil } }.first
        #expect(bashProgress?.command?.outputSummary == "running step 1")

        let bashDone = stream.compactMap { if case let .itemCompleted(i) = $0, i.nativeID == "b1" { i } else { nil } }.first
        #expect(bashDone?.status == .failed)
        #expect(bashDone?.command?.exitCode == 127)
        #expect(bashDone?.commandFullOutput == "command not found")

        // Generic tool with success:false in result still fails cleanly.
        let genericFail = ZCodeMapping.toolItem(
            toolCallID: "g1", toolName: "Read", input: ["path": "/w/x.txt"],
            result: ["success": false, "error": "boom"], error: nil, completed: true, durationMs: 5
        )
        #expect(genericFail?.status == .failed)
        #expect(genericFail?.toolCall?.resultSummary == "boom")

        let editByPath = ZCodeMapping.toolItem(
            toolCallID: "e1", toolName: "edit", input: ["path": "/w/edit.txt"],
            result: nil, error: nil, completed: false, durationMs: nil
        )
        #expect(editByPath?.kind == .fileChange && editByPath?.fileChanges?.first?.path == "/w/edit.txt")

        // Batch closes unfinished tools without clobbering finished tools.
        events.handle([
            "type": "tool.updated", "turnId": "t1",
            "payload": ["kind": "started", "toolCallId": "r1", "toolName": "Read", "input": ["file_path": "/w/a.txt"]],
        ], instance: InstanceID("pin_x"), model: nil) { stream.append($0.event) }
        events.handle([
            "type": "tool.updated", "turnId": "t1",
            "payload": ["kind": "batch", "toolCallIds": ["b1", "r1"], "successCount": 1, "errorCount": 0],
        ], instance: InstanceID("pin_x"), model: nil) { stream.append($0.event) }
        let b1Completed = stream.filter { if case let .itemCompleted(i) = $0, i.nativeID == "b1" { true } else { false } }
        let r1Completed = stream.filter { if case let .itemCompleted(i) = $0, i.nativeID == "r1" { true } else { false } }
        #expect(b1Completed.count == 1)
        #expect(r1Completed.count == 1)
    }

    @Test func ignoresForeignAndBackgroundTurnsAndUnwrapsNestedFailures() {
        let events = ZCodeEvents()
        var stream: [AgentEvent] = []
        let deliver: (SessionEvent) -> Void = { stream.append($0.event) }

        events.handle(["type": "turn.started", "turnId": "t-main", "payload": [:]], instance: InstanceID("pin_x"), model: nil, deliver: deliver)
        events.handle(["type": "turn.started", "turnId": "t-bg", "payload": ["inputSource": "background_task"]], instance: InstanceID("pin_x"), model: nil, deliver: deliver)
        events.handle(["type": "model.streaming", "turnId": "t-bg", "payload": ["kind": "text_delta", "delta": "bg text", "assistantMessageId": "m-bg"]], instance: InstanceID("pin_x"), model: nil, deliver: deliver)
        events.handle(["type": "turn.completed", "turnId": "t-bg", "payload": ["resultType": "success"]], instance: InstanceID("pin_x"), model: nil, deliver: deliver)

        #expect(!stream.contains { if case .turnCompleted = $0 { true } else { false } })
        #expect(!stream.contains { if case let .textDelta(_, _, text) = $0 { text == "bg text" } else { false } })

        events.handle([
            "type": "turn.completed", "turnId": "t-main",
            "payload": ["resultType": "error_max_turns"],
        ], instance: InstanceID("pin_x"), model: nil, deliver: deliver)
        if case let .turnCompleted(.failed(err)) = stream.last {
            #expect(err.args["reason"] == "error_max_turns")
        } else {
            Issue.record("expected failed turn with error_max_turns reason")
        }

        let wrappedRate = ZCodeMapping.failure([
            "code": "UNKNOWN_ERROR",
            "message": "Turn execution failed",
            "cause": ["code": "model_rate_limited"],
        ], instance: InstanceID("pin_x"), model: "m")
        #expect(wrappedRate.code == VPErrorCode.providerRateLimited)

        let biz1308 = ZCodeMapping.failure([
            "code": "UNKNOWN_ERROR",
            "cause": ["code": 1308],
        ], instance: InstanceID("pin_x"), model: "m")
        #expect(biz1308.code == VPErrorCode.providerRateLimited)

        let wrappedAuth = ZCodeMapping.failure([
            "code": "UNKNOWN_ERROR",
            "cause": ["attribution": ["statusCode": 401]],
        ], instance: InstanceID("pin_x"), model: "m")
        #expect(wrappedAuth.code == VPErrorCode.providerNotLoggedIn)

        let wrappedNotFound = ZCodeMapping.failure([
            "code": "UNKNOWN_ERROR",
            "cause": ["underlyingErrorDetail": "HTTP 404 Model Not Found"],
        ], instance: InstanceID("pin_x"), model: "m")
        #expect(wrappedNotFound.code == VPErrorCode.providerModelUnavailable)
    }

    @Test func resumeModeSyncStateUpdatedAndToolDenylistRetry() async throws {
        final class DenylistPeer: Sendable {
            let toClient: AsyncStream<Data>
            private let output: AsyncStream<Data>.Continuation
            let calls = OSAllocatedUnfairLock(initialState: [JSONValue]())

            init() {
                (toClient, output) = AsyncStream<Data>.makeStream()
            }

            func receive(_ data: Data) -> Bool {
                guard let msg = try? JSONValue.parse(Data(data.dropLast())) else { return false }
                let attempt = calls.withLock { state -> Int in
                    state.append(msg)
                    return state.filter { $0["method"] == "session/create" }.count
                }
                guard let method = msg["method"]?.string, let id = msg["id"], !id.isNull else { return true }
                let envelope: JSONValue
                if method == "session/create", attempt == 1 {
                    envelope = ["id": id, "error": ["code": -32602, "message": "Unrecognized key(s) in object: 'toolDenylist'"]]
                } else if method == "session/create" {
                    envelope = [
                        "id": id,
                        "result": [
                            "session": ["sessionId": "s-new"],
                            "settings": [
                                "mode": ["current": "build"],
                                "model": ["current": ["providerId": "p", "modelId": "m"]],
                            ],
                        ],
                    ]
                } else if method == "session/resume" {
                    envelope = ["id": id, "result": ["session": ["sessionId": "s-resumed"], "settings": ["mode": ["current": "build"]]]]
                } else {
                    envelope = ["id": id, "result": [:]]
                }
                var line = try! envelope.serialized()
                line.append(0x0A)
                output.yield(line)
                return true
            }
        }

        let peer = DenylistPeer()
        let server = ZCodeAppServer(rpc: JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }), process: nil, observer: nil)
        let instance = InstanceID("pin_x")

        // Create hits Unrecognized key: toolDenylist once, retries without it.
        let s1 = try await server.openSession(SessionRequest(
            threadID: ThreadID("thr_1"), sessionID: SessionID("ses_1"), instanceID: instance,
            workspacePath: "/w", selection: ModelSelection(instance: instance), runtimeMode: .supervised, environment: [:]
        ))
        // State update flips mode to plan; next turn enforces supervised (build).
        s1.handle(stateUpdated: ["patch": ["mode": ["current": "plan"]]])
        try await s1.startTurn(TurnStart(turnID: TurnID("t1"), input: [TurnInput(itemID: ItemID("i1"), text: "hi")],
                                       selection: ModelSelection(instance: instance), runtimeMode: .supervised))
        await s1.close()

        // Resumed session starts in build mode even though request says autoAcceptEdits (edit), so first turn switches mode.
        let s2 = try await server.openSession(SessionRequest(
            threadID: ThreadID("thr_2"), sessionID: SessionID("ses_2"), instanceID: instance,
            workspacePath: "/w", selection: ModelSelection(instance: instance), runtimeMode: .autoAcceptEdits,
            resumeNativeSessionID: "s-resumed", environment: [:]
        ))
        try await s2.startTurn(TurnStart(turnID: TurnID("t2"), input: [TurnInput(itemID: ItemID("i2"), text: "hi")],
                                       selection: ModelSelection(instance: instance), runtimeMode: .autoAcceptEdits))
        await s2.close()

        let sent = peer.calls.withLock { $0 }
        let creates = sent.filter { $0["method"] == "session/create" }
        #expect(creates.count == 2)
        #expect(creates[0]["params"]?["toolDenylist"]?.array?.contains("CronCreate") == true)
        #expect(creates[1]["params"]?["toolDenylist"] == nil)

        let setModes = sent.filter { $0["method"] == "session/setMode" }.compactMap { $0["params"]?["mode"]?.string }
        #expect(setModes == ["build", "edit"])
    }
}
