import Foundation
import os
import Testing
import VeilEngine
@testable import VeilProviders

/// Replays a session recorded from the real `codex app-server` (§7.11):
/// server frames are sent in recorded order, the adapter's own frames must
/// match what the real client sent, and response ids are remapped.
final class RecordedCodexServer: Sendable {
    let toClient: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let inbox: AsyncStream<JSONValue>
    private let inboxContinuation: AsyncStream<JSONValue>.Continuation
    private let frames: [(outbound: Bool, message: JSONValue)]
    let mismatches = OSAllocatedUnfairLock(initialState: [String]())
    let clientFrames = OSAllocatedUnfairLock(initialState: [JSONValue]())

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

    var frameCount: Int { frames.count }

    func receive(_ line: Data) -> Bool {
        guard let message = try? JSONValue.parse(line.dropLast()) else { return false }
        clientFrames.withLock { $0.append(message) }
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
            if let method, method != "initialized", let recorded = frame.message["id"]?.int, let id = actual["id"] {
                ids[recorded] = id
            }
            if method == nil, actual["result"] != frame.message["result"] {
                mismatches.withLock { $0.append("frame \(index): decision differs from the recording") }
            }
        }
        output.finish()
    }
}

@Suite struct RecordedCodexTests {
    @Test func editAndVerifyTurnRecordedOn0_147_0() async throws {
        let recorded = try RecordedCodexServer(fixture: "codex-0.147.0-edit-and-verify.ndjson")
        let replay = Task { await recorded.run() }
        let instance = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bd")
        let server = CodexAppServer(rpc: JSONRPCConnection(input: recorded.toClient, writer: { recorded.receive($0) }), process: nil,
                                    instanceID: instance, observer: nil)
        try await server.initialize(readingCatalog: false) // recorded before connections read the model list
        let selection = ModelSelection(instance: instance, model: "gpt-5.6-luna", options: ["effort": "low"])
        let session = try await server.openThread(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                 workspacePath: "/work/demo", selection: selection, runtimeMode: .supervised,
                                                                 environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "01a25743-5b71-77f0-bfb4-b14e34aa96bc"))

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "fix parse")],
                                              selection: selection, runtimeMode: .supervised))
        var events: [SessionEvent] = []
        while let event = await iterator.next() {
            events.append(event)
            if case let .requestOpened(request) = event.event {
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept, optionID: "accept"))
            }
            if case .turnCompleted = event.event { break }
        }
        await replay.value
        #expect(recorded.mismatches.withLock { $0 } == [])

        let kinds = events.map(\.event)
        #expect(events.allSatisfy { $0.nativeTurnID == "01a25743-5bbc-7982-a0ee-7571c5818943" })
        #expect(kinds.first == .turnStarted(nativeTurnID: "01a25743-5bbc-7982-a0ee-7571c5818943"))
        #expect(kinds.last == .turnCompleted(.completed))

        // Streamed text: two messages (commentary, final answer), never re-sent whole.
        var streamed: [String: String] = [:]
        for case let .textDelta(item, kind, text) in kinds where kind == .assistantMessage { streamed[item, default: ""] += text }
        #expect(streamed.count == 2)
        #expect(streamed.values.contains { $0.contains("parse check passed") })
        #expect(!kinds.contains { if case let .itemCompleted(item) = $0 { item.kind == .assistantMessage && item.text != nil } else { false } })
        // Reasoning items without a summary are not shown at all.
        #expect(!kinds.contains { if case let .itemStarted(item) = $0 { item.kind == .reasoning } else { false } })

        let requests = kinds.compactMap { if case let .requestOpened(request) = $0 { request } else { nil } }
        #expect(requests.map(\.kind) == [.commandApproval, .fileChangeApproval, .commandApproval])
        // Native `availableDecisions` pass through: accept and cancel, no invented "decline".
        #expect(requests[0].options.map(\.id) == ["accept", "cancel"])
        #expect(requests[1].paths.count == 1)

        let commands = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .command { item } else { nil } }
        #expect(commands.count == 2)
        #expect(commands.allSatisfy { $0.status == .completed && $0.command?.exitCode == 0 })
        #expect(commands.last?.command?.outputSummary?.contains("parse check passed") == true)
        let edit = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .fileChange { item } else { nil } }.first
        #expect(edit?.fileChanges?.first?.path.hasSuffix("src/parser.js") == true)
        #expect(edit?.fileChanges?.first?.additions == 5)
        #expect(edit?.fileChanges?.first?.deletions == 1)
        #expect(kinds.contains(.usageUpdated(Usage(inputTokens: 73484, cachedInputTokens: 65920, outputTokens: 647, reasoningTokens: 129))))
        let readings = kinds.compactMap { if case let .contextUpdated(context) = $0 { context } else { nil } }
        #expect(readings.map(\.usedTokens) == [18223, 18403, 18703, 18802])
        #expect(readings.last?.windowTokens == 258400)

        let sent = recorded.clientFrames.withLock { $0 }
        let turn = try #require(sent.first { $0["method"] == "turn/start" })
        #expect(turn["params"]?["model"] == "gpt-5.6-luna")
        #expect(turn["params"]?["effort"] == "low")
        #expect(turn["params"]?["approvalPolicy"] == "untrusted")
        await session.close()
    }

    @Test func inaccessibleModelGetsItsOwnCode() {
        // Shape recorded on 0.147.0 when config.toml names a model the account cannot use.
        let turn: JSONValue = ["status": "failed", "error": [
            "message": #"{"type":"error","status":400,"error":{"type":"invalid_request_error","code":"model_not_found","subreason":"model_not_in_accessible_catalog"}}"#,
            "codexErrorInfo": "other",
        ]]
        #expect(CodexMapping.outcome(turn, instance: InstanceID("pin_x"), model: "gpt-6.2-astra")
                == .failed(DomainError("provider.model_unavailable", ["driver": "codex", "model": "gpt-6.2-astra"])))
    }

    @Test func rawReasoningTextDeltaAndContentCompleteWithoutSummary() async throws {
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        @Sendable func send(_ msg: JSONValue) {
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let responder = Task {
            for await msg in inbox {
                guard let id = msg["id"], let method = msg["method"]?.string else { continue }
                switch method {
                case "initialize":
                    send(["id": id, "result": ["userAgent": "codex-cli"]])
                case "thread/start":
                    send(["id": id, "result": ["thread": ["id": "thr_native"]]])
                case "turn/start":
                    send(["id": id, "result": ["turn": ["id": "turn_1"]]])
                    send(["method": "turn/started", "params": ["threadId": "thr_native", "turnId": "turn_1"]])
                    // Empty summary + empty content should be ignored.
                    send(["method": "item/started", "params": ["threadId": "thr_native", "turnId": "turn_1", "item": ["id": "r0", "type": "reasoning", "summary": [], "content": []]]])
                    send(["method": "item/completed", "params": ["threadId": "thr_native", "turnId": "turn_1", "item": ["id": "r0", "type": "reasoning", "summary": [], "content": []]]])
                    // Content-only reasoning via item/reasoning/textDelta.
                    send(["method": "item/started", "params": ["threadId": "thr_native", "turnId": "turn_1", "item": ["id": "r1", "type": "reasoning", "summary": [], "content": []]]])
                    send(["method": "item/reasoning/textDelta", "params": ["threadId": "thr_native", "turnId": "turn_1", "itemId": "r1", "contentIndex": 0, "delta": "Raw step 1"]])
                    send(["method": "item/reasoning/textDelta", "params": ["threadId": "thr_native", "turnId": "turn_1", "itemId": "r1", "contentIndex": 1, "delta": "Raw step 2"]])
                    send(["method": "item/completed", "params": ["threadId": "thr_native", "turnId": "turn_1", "item": ["id": "r1", "type": "reasoning", "summary": [], "content": ["Raw step 1", "Raw step 2"]]]])
                    send(["method": "turn/completed", "params": ["threadId": "thr_native", "turnId": "turn_1", "turn": ["status": "completed"]]])
                default:
                    send(["id": id, "result": [:]])
                }
            }
        }
        let instance = InstanceID("pin_codex")
        let server = CodexAppServer(rpc: JSONRPCConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        }), process: nil, instanceID: instance, observer: nil)
        try await server.initialize(readingCatalog: false)
        let selection = ModelSelection(instance: instance, model: "gpt-5.6-luna")
        let session = try await server.openThread(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                 workspacePath: "/work/demo", selection: selection, runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next() // sessionReady
        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "think")],
                                              selection: selection, runtimeMode: .supervised))
        var events: [AgentEvent] = []
        while let event = await iterator.next() {
            events.append(event.event)
            if case .turnCompleted = event.event { break }
        }
        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()

        let deltas = events.compactMap { if case let .textDelta(id, .reasoning, text) = $0 { (id, text) } else { nil } }
        #expect(deltas.map(\.0) == ["r1-content", "r1-content"])
        #expect(deltas.map(\.1) == ["Raw step 1", "\n\nRaw step 2"])
        let completed = events.compactMap { if case let .itemCompleted(item) = $0, item.kind == .reasoning { item } else { nil } }
        #expect(completed.count == 1)
        #expect(completed.first?.nativeID == "r1-content")
        #expect(completed.first?.text == nil)
    }

    @Test func compactStartsNativeCompactionAndResetsContext() async throws {
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        let send: @Sendable (JSONValue) -> Void = { msg in
            var line = try! msg.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let responder = Task {
            for await msg in inbox {
                guard let id = msg["id"], let method = msg["method"]?.string else { continue }
                switch method {
                case "initialize":
                    send(["id": id, "result": ["userAgent": "codex-cli"]])
                case "thread/start":
                    send(["id": id, "result": ["thread": ["id": "thr_native"]]])
                case "thread/compact/start":
                    send(["id": id, "result": [:]])
                    send(["method": "turn/started", "params": ["threadId": "thr_native", "turnId": "turn_compact"]])
                    send(["method": "item/started", "params": ["threadId": "thr_native", "turnId": "turn_compact", "item": ["id": "cmp_1", "type": "contextCompaction"]]])
                    send(["method": "item/completed", "params": ["threadId": "thr_native", "turnId": "turn_compact", "item": ["id": "cmp_1", "type": "contextCompaction"]]])
                    send(["method": "thread/tokenUsage/updated", "params": [
                        "threadId": "thr_native", "turnId": "turn_compact",
                        "tokenUsage": ["total": ["inputTokens": 400, "cachedInputTokens": 0, "outputTokens": 50, "reasoningOutputTokens": 0],
                                       "last": ["inputTokens": 400, "cachedInputTokens": 0, "outputTokens": 50, "reasoningOutputTokens": 0],
                                       "modelContextWindow": 200_000],
                    ]])
                    send(["method": "turn/completed", "params": ["threadId": "thr_native", "turnId": "turn_compact", "turn": ["status": "completed"]]])
                default:
                    send(["id": id, "result": [:]])
                }
            }
        }
        let instance = InstanceID("pin_codex")
        let server = CodexAppServer(rpc: JSONRPCConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        }), process: nil, instanceID: instance, observer: nil)
        try await server.initialize(readingCatalog: false)
        let selection = ModelSelection(instance: instance, model: "gpt-5.6-luna")
        let session = try await server.openThread(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                 workspacePath: "/work/demo", selection: selection, runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next() // sessionReady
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

        #expect(CodexDriver.capabilities.compaction)
        #expect(events.contains(.turnStarted(nativeTurnID: "turn_compact")))
        #expect(events.contains(.contextUpdated(nil)))
        #expect(events.contains(.contextUpdated(ContextUsage(usedTokens: 450, windowTokens: 200_000))))
        #expect(events.last == .turnCompleted(.completed))
    }

    @Test func commandOutputDeltaAndFullOutput() async throws {
        let (toClient, output) = AsyncStream<Data>.makeStream()
        let (inbox, inboxContinuation) = AsyncStream<JSONValue>.makeStream()
        let send: @Sendable (JSONValue) -> Void = { value in
            var line = try! value.serialized()
            line.append(0x0A)
            output.yield(line)
        }
        let responder = Task {
            for await msg in inbox {
                guard let id = msg["id"], let method = msg["method"]?.string else { continue }
                switch method {
                case "initialize":
                    send(["id": id, "result": ["userAgent": "codex-cli"]])
                case "thread/start":
                    send(["id": id, "result": ["thread": ["id": "thr_native"]]])
                case "turn/start":
                    send(["id": id, "result": [:]])
                    send(["method": "turn/started", "params": ["threadId": "thr_native", "turnId": "turn_1"]])
                    send(["method": "item/started", "params": [
                        "threadId": "thr_native", "turnId": "turn_1",
                        "item": ["id": "cmd_1", "type": "commandExecution", "command": "echo hi", "status": "inProgress"],
                    ]])
                    send(["method": "item/commandExecution/outputDelta", "params": [
                        "threadId": "thr_native", "turnId": "turn_1", "itemId": "cmd_1", "delta": "part-1\n",
                    ]])
                    send(["method": "item/commandExecution/outputDelta", "params": [
                        "threadId": "thr_native", "turnId": "turn_1", "itemId": "cmd_1", "delta": "part-2\n",
                    ]])
                    send(["method": "item/completed", "params": [
                        "threadId": "thr_native", "turnId": "turn_1",
                        "item": ["id": "cmd_1", "type": "commandExecution", "command": "echo hi", "status": "completed",
                                 "exitCode": 0, "aggregatedOutput": "part-1\npart-2\n"],
                    ]])
                    send(["method": "turn/completed", "params": ["threadId": "thr_native", "turnId": "turn_1", "turn": ["status": "completed"]]])
                default:
                    send(["id": id, "result": [:]])
                }
            }
        }
        let instance = InstanceID("pin_codex")
        let server = CodexAppServer(rpc: JSONRPCConnection(input: toClient, writer: { line in
            if let parsed = try? JSONValue.parse(line.dropLast()) { inboxContinuation.yield(parsed) }
            return true
        }), process: nil, instanceID: instance, observer: nil)
        try await server.initialize(readingCatalog: false)
        let selection = ModelSelection(instance: instance, model: "gpt-5.6-luna")
        let session = try await server.openThread(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                 workspacePath: "/work/demo", selection: selection, runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next() // sessionReady
        try await session.startTurn(TurnStart(turnID: TurnID("trn_1"), input: [TurnInput(itemID: ItemID("itm_1"), text: "run")],
                                              selection: selection, runtimeMode: .supervised))
        var events: [AgentEvent] = []
        while let event = await iterator.next() {
            events.append(event.event)
            if case .turnCompleted = event.event { break }
        }
        responder.cancel()
        inboxContinuation.finish()
        output.finish()
        await session.close()

        let deltas = events.compactMap { event -> String? in
            if case let .commandOutputDelta(itemID, chunk) = event, itemID == "cmd_1" { return chunk }
            return nil
        }
        #expect(deltas == ["part-1\n", "part-2\n"])
        let completed = events.compactMap { event -> AgentItem? in
            if case let .itemCompleted(item) = event, item.nativeID == "cmd_1" { return item }
            return nil
        }.first
        #expect(completed?.commandFullOutput == "part-1\npart-2\n")
    }
}
