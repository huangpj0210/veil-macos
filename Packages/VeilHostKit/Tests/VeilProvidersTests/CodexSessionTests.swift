import Foundation
import os
import Testing
import VeilEngine
@testable import VeilProviders

/// A scripted stand-in for `codex app-server`, speaking newline-delimited
/// JSON-RPC exactly like the real CLI. Frames follow the 0.147.0 schema.
final class FakeCodexServer: Sendable {
    let toClient: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    let received = OSAllocatedUnfairLock(initialState: [JSONValue]())
    private let approval = OSAllocatedUnfairLock<CheckedContinuation<JSONValue, Never>?>(initialState: nil)

    /// Answers `model/list` with these models when set.
    let catalog: JSONValue?

    init(catalog: JSONValue? = nil) {
        self.catalog = catalog
        (toClient, continuation) = AsyncStream<Data>.makeStream()
    }

    func send(_ value: JSONValue) {
        var line = try! value.serialized()
        line.append(0x0A)
        // Split across writes to exercise line reassembly.
        let middle = line.count / 2
        continuation.yield(line.prefix(middle))
        continuation.yield(line.suffix(from: middle))
    }

    func finish() { continuation.finish() }

    /// Handles one client line; returns false if the pipe is "closed".
    func receive(_ line: Data) -> Bool {
        guard let message = try? JSONValue.parse(line.dropLast()) else { return false }
        received.withLock { $0.append(message) }
        if let method = message["method"]?.string, let id = message["id"] {
            Task { await answer(id: id, method: method, params: message["params"] ?? .null) }
        } else if message["method"] == nil, let id = message["id"], id == "approval-1" {
            approval.withLock { $0 }?.resume(returning: message["result"] ?? .null)
        }
        return true
    }

    private func notify(_ method: String, _ params: JSONValue) { send(["method": .string(method), "params": params]) }

    private func answer(id: JSONValue, method: String, params: JSONValue) async {
        switch method {
        case "initialize":
            send(["id": id, "result": ["userAgent": "fake", "codexHome": "/tmp/codex", "platformFamily": "unix", "platformOs": "macos"]])
        case "thread/start", "thread/resume":
            send(["id": id, "result": ["thread": ["id": .string(params["threadId"]?.string ?? "th-1")], "model": "gpt-5", "cwd": params["cwd"] ?? .null]])
        case "turn/start":
            send(["id": id, "result": ["turn": ["id": "tu-1", "status": "inProgress", "items": []]]])
            notify("turn/started", ["threadId": "th-1", "turn": ["id": "tu-1", "status": "inProgress", "items": []]])
            notify("error", ["threadId": "th-1", "turnId": "tu-1", "willRetry": true,
                             "error": ["message": "request timed out", "retryAfterMs": 5000]])
            notify("item/started", ["threadId": "th-1", "turnId": "tu-1", "startedAtMs": 1, "item": ["id": "m1", "type": "agentMessage", "text": ""]])
            notify("item/agentMessage/delta", ["threadId": "th-1", "turnId": "tu-1", "itemId": "m1", "delta": "Running "])
            notify("item/agentMessage/delta", ["threadId": "th-1", "turnId": "tu-1", "itemId": "m1", "delta": "tests"])
            notify("item/completed", ["threadId": "th-1", "turnId": "tu-1", "item": ["id": "m1", "type": "agentMessage", "text": "Running tests"]])
            let decision = await withCheckedContinuation { waiter in
                approval.withLock { $0 = waiter }
                send(["id": "approval-1", "method": "item/commandExecution/requestApproval",
                      "params": ["threadId": "th-1", "turnId": "tu-1", "itemId": "c1", "command": "pnpm test", "cwd": "/w", "startedAtMs": 2]])
            }
            notify("serverRequest/resolved", ["threadId": "th-1", "requestId": "approval-1"])
            let accepted = decision["decision"] == "accept"
            notify("item/completed", ["threadId": "th-1", "turnId": "tu-1",
                                      "item": ["id": "c1", "type": "commandExecution", "command": "pnpm test", "cwd": "/w", "commandActions": [],
                                               "status": accepted ? "completed" : "declined", "exitCode": accepted ? 0 : .null]])
            notify("thread/tokenUsage/updated", ["threadId": "th-1", "turnId": "tu-1",
                                                 "tokenUsage": ["last": .object([:]), "total": ["inputTokens": 10, "cachedInputTokens": 2, "outputTokens": 5,
                                                                                               "reasoningOutputTokens": 1, "totalTokens": 18]]])
            notify("turn/completed", ["threadId": "th-1", "turn": ["id": "tu-1", "status": "completed", "items": []]])
        case "model/list" where catalog != nil:
            send(["id": id, "result": ["data": catalog ?? .null, "nextCursor": .null]])
        case "turn/interrupt", "turn/steer":
            send(["id": id, "result": .object([:])])
        default:
            send(["id": id, "error": ["code": -32601, "message": "unknown"]])
        }
    }
}

@Suite struct CodexSessionTests {
    private func request() -> SessionRequest {
        SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: InstanceID("pin_x"), workspacePath: "/w",
                       selection: ModelSelection(instance: InstanceID("pin_x"), model: "gpt-5", options: ["effort": "high"]),
                       runtimeMode: .autoAcceptEdits, systemInstructions: "Reply in English.", environment: [:])
    }

    @Test(arguments: [RuntimeMode.autoAcceptEdits, .fullAccess])
    func fullTurnThroughTheAdapter(mode: RuntimeMode) async throws {
        let fake = FakeCodexServer()
        let rpc = JSONRPCConnection(input: fake.toClient, writer: { fake.receive($0) })
        let server = CodexAppServer(rpc: rpc, process: nil, instanceID: InstanceID("pin_x"), observer: nil)
        try await server.initialize()
        var request = request()
        request.runtimeMode = mode
        let session = try await server.openThread(request)
        var events = session.events.makeAsyncIterator()
        #expect(await events.next() == SessionEvent(.sessionReady(nativeSessionID: "th-1")))

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_1"), text: "run the tests")],
                                              selection: request.selection, runtimeMode: mode))
        var collected: [SessionEvent] = []
        while let event = await events.next() {
            collected.append(event)
            if case let .requestOpened(request) = event.event {
                #expect(request.command == "pnpm test")
                #expect(request.nativeItemID == "c1")
                let delivery = try await session.deliverDecision(requestID: RequestID("req_1"), nativeRequestID: request.nativeID,
                                                                  kind: request.kind, decision: .init(kind: .accept, optionID: "accept"))
                #expect(delivery == .sent)
            }
            if case .turnCompleted = event.event { break }
        }
        let kinds = collected.map(\.event)
        let retries = kinds.compactMap { event -> AgentItem? in
            if case let .itemUpdated(item) = event, item.error?.code == "provider.upstream_retrying" { return item }
            return nil
        }
        let retry = try #require(retries.first)
        #expect(retry.kind == .error && retry.status == .inProgress)
        #expect(retry.error?.args["retryAtMs"] != nil)
        #expect(kinds.contains { event in
            guard case let .itemCompleted(item) = event else { return false }
            return item.nativeID == retry.nativeID && item.kind == .error && item.status == .completed
        })
        #expect(kinds.filter { $0 == .decisionConfirmed(RequestID("req_1")) }.count == 1)
        #expect(kinds.contains(.textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Running ")))
        // The completed message repeats streamed text, so it is not re-sent.
        #expect(kinds.contains(.itemCompleted(AgentItem(nativeID: "m1", kind: .assistantMessage, status: .completed, text: nil))))
        #expect(kinds.contains { if case let .itemCompleted(item) = $0 { item.nativeID == "c1" && item.command?.exitCode == 0 } else { false } })
        #expect(kinds.contains(.usageUpdated(Usage(inputTokens: 10, cachedInputTokens: 2, outputTokens: 5, reasoningTokens: 1))))
        #expect(!kinds.contains { if case .requestWithdrawn = $0 { true } else { false } })
        #expect(collected.last == SessionEvent(.turnCompleted(.completed), nativeTurnID: "tu-1"))
        #expect(collected.allSatisfy { $0.nativeTurnID == "tu-1" })

        let sent = fake.received.withLock { $0 }
        let start = try #require(sent.first { $0["method"] == "thread/start" })
        #expect(start["params"]?["approvalsReviewer"] == "user")
        #expect(start["params"]?["developerInstructions"] == "Reply in English.")
        let turn = try #require(sent.first { $0["method"] == "turn/start" })
        if mode == .fullAccess {
            let handshake = try #require(sent.first { $0["method"] == "initialize" })
            #expect(handshake["params"]?["capabilities"]?["experimentalApi"] == true)
            #expect(start["params"]?["approvalPolicy"]?["granular"]?["mcp_elicitations"] == true)
            #expect(start["params"]?["sandbox"] == "danger-full-access")
            #expect(turn["params"]?["sandboxPolicy"]?["type"] == "dangerFullAccess")
        } else {
            #expect(start["params"]?["approvalPolicy"] == "on-request")
            #expect(start["params"]?["sandbox"] == "workspace-write")
        }
        #expect(turn["params"]?["approvalPolicy"] == start["params"]?["approvalPolicy"])
        #expect(turn["params"]?["effort"] == "high")
        #expect(turn["params"]?["input"] == [["type": "text", "text": "run the tests"]])
        #expect(sent.contains { $0["id"] == "approval-1" && $0["result"] == ["decision": "accept"] })
        #expect(sent.contains { $0["method"] == "initialized" && $0["id"] == nil })

        try await session.interrupt()
        await session.close()
        fake.finish()
    }

    @Test func processExitEndsTheSession() async throws {
        let fake = FakeCodexServer()
        let server = CodexAppServer(rpc: JSONRPCConnection(input: fake.toClient, writer: { fake.receive($0) }), process: nil,
                                    instanceID: InstanceID("pin_x"), observer: nil)
        try await server.initialize()
        let session = try await server.openThread(request())
        fake.finish()
        var last: SessionEvent?
        for await event in session.events { last = event }
        guard case let .sessionExited(error)? = last?.event else { Issue.record("expected exit"); return }
        #expect(error?.code == "provider.process_exited")
    }

    @Test func unsupportedServerRequestsGetAnError() async throws {
        let fake = FakeCodexServer()
        let server = CodexAppServer(rpc: JSONRPCConnection(input: fake.toClient, writer: { fake.receive($0) }), process: nil,
                                    instanceID: InstanceID("pin_x"), observer: nil)
        try await server.initialize()
        _ = try await server.openThread(request())
        fake.send(["id": 99, "method": "account/chatgptAuthTokens/refresh", "params": ["reason": "unauthorized"]])
        for _ in 0..<100 where !fake.received.withLock({ $0.contains { $0["id"] == 99 } }) { try await Task.sleep(for: .milliseconds(10)) }
        let reply = try #require(fake.received.withLock { $0.first { $0["id"] == 99 } })
        #expect(reply["error"]?["code"] == -32601)
        fake.finish()
    }
}

@Suite struct ReplayDriverTests {
    private func open(_ driver: ReplayDriver, mode: RuntimeMode = .autoAcceptEdits) async throws -> any ProviderSession {
        try await driver.openSession(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: InstanceID("pin_x"),
                                                    workspacePath: "/w", selection: ModelSelection(instance: InstanceID("pin_x")), runtimeMode: mode,
                                                    environment: [:]))
    }

    private func turn(_ text: String, mode: RuntimeMode = .autoAcceptEdits) -> TurnStart {
        TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: text)], selection: ModelSelection(instance: InstanceID("pin_x")),
                  runtimeMode: mode)
    }

    @Test func standardScriptStreamsAsksAndCompletes() async throws {
        let session = try await open(ReplayDriver(pace: .milliseconds(1)))
        try await session.startTurn(turn("Fix the bug"))
        var text = ""
        var sawRequest = false
        for await event in session.events {
            switch event.event {
            case let .textDelta(_, kind, delta) where kind == .assistantMessage: text += delta
            case let .requestOpened(request):
                sawRequest = true
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept))
            case .turnCompleted(let outcome):
                #expect(outcome == .completed)
                #expect(sawRequest)
                #expect(text.hasPrefix("Looking into: Fix the bug"))
                await session.close()
            default: break
            }
        }
    }

    @Test func interruptDuringAnApprovalEndsTheTurn() async throws {
        let session = try await open(ReplayDriver(pace: .milliseconds(1)))
        try await session.startTurn(turn("x"))
        for await event in session.events {
            if case .requestOpened = event.event { try await session.interrupt() }
            if case let .turnCompleted(outcome) = event.event {
                #expect(outcome == .interrupted)
                await session.close()
            }
        }
    }

    @Test func fullAccessNeverAsks() async throws {
        let session = try await open(ReplayDriver(pace: .milliseconds(1)), mode: .supervised)
        try await session.startTurn(turn("x", mode: .fullAccess))
        for await event in session.events {
            if case .requestOpened = event.event {
                Issue.record("full access should not ask")
                try await session.interrupt()
            }
            if case .turnCompleted = event.event { await session.close() }
        }
    }
}

@Suite struct CodexProbeTests {
    /// Passive probe against the locally installed CLI, when there is one.
    @Test func probesTheInstalledCLIWithoutSideEffects() async throws {
        let environment = ProcessInfo.processInfo.environment
        let driver = CodexDriver()
        let result = await driver.probe(ProbeContext(instanceID: InstanceID("pin_x"), environment: environment))
        if result.state == .notInstalled { return }
        #expect(result.version != nil)
        #expect([.ready, .notLoggedIn, .versionTooLow].contains(result.state))
    }

    @Test func jsonRPCPreservingNullsKeepsExplicitNullFields() async throws {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let captured = OSAllocatedUnfairLock(initialState: [Data]())
        let rpc = JSONRPCConnection(input: stream, writer: { data in
            captured.withLock { $0.append(data) }
            return true
        })
        let task = Task {
            try await rpc.request("turn/start", ["model": "gpt-5", "serviceTier": .null], timeout: .seconds(5), preservingNulls: true)
        }
        try await Task.sleep(for: .milliseconds(30))
        rpc.respond(id: .int(1), result: ["language": .null], preservingNulls: true)
        let lines = captured.withLock { $0.map { String(decoding: $0, as: UTF8.self) } }
        #expect(lines.first?.contains(#""serviceTier":null"#) == true)
        #expect(lines.last?.contains(#""language":null"#) == true)
        continuation.finish()
        _ = try? await task.value
    }

    @Test func cancelOnMcpElicitationInterruptsTurnAndMidTurnAutoApprovesBuiltinVeilMCP() async throws {
        let urlParams: JSONValue = ["serverName": "ext", "mode": "url", "elicitationId": "e1", "url": "https://example.com", "message": "Sign in"]
        #expect(CodexMcpElicitation.options(urlParams).map(\.kind) == [.decline, .cancel])
        #expect(CodexMapping.response(method: "mcpServer/elicitation/request", params: urlParams, decision: RequestDecision(kind: .decline)) == ["action": "cancel"])

        let fake = FakeCodexServer()
        let rpc = JSONRPCConnection(input: fake.toClient, writer: { fake.receive($0) })
        let server = CodexAppServer(rpc: rpc, process: nil, instanceID: InstanceID("pin_x"), observer: nil)
        try await server.initialize()
        var req = SessionRequest(threadID: ThreadID("thr_c"), sessionID: SessionID("ses_c"), instanceID: InstanceID("pin_x"),
                                 workspacePath: "/w", selection: ModelSelection(instance: InstanceID("pin_x"), model: "gpt-5"),
                                 runtimeMode: .supervised, environment: [:])
        req.runtimeMode = .supervised
        let session = try await server.openThread(req)
        var events = session.events.makeAsyncIterator()
        _ = await events.next() // sessionReady

        try await session.startTurn(TurnStart(turnID: TurnID("trn_c"), input: [TurnInput(itemID: ItemID("itm_c"), text: "check")],
                                              selection: req.selection, runtimeMode: .supervised))
        // Keep Turn 1 active while FakeCodexServer waits on approval-1.
        var approvalReq: AgentRequest?
        while let ev = await events.next() {
            if case let .requestOpened(r) = ev.event {
                approvalReq = r
                break
            }
        }
        let pendingApproval = try #require(approvalReq)

        // Send a Codex MCP elicitation in .supervised and cancel it ("拒绝并停止").
        let veilElicitation: JSONValue = [
            "threadId": "th-1",
            "turnId": "tu-1",
            "serverName": "veil",
            "mode": "form",
            "message": "Allow veil_browser_open?",
            "requestedSchema": ["type": "object", "properties": [:]],
            "_meta": ["codex_approval_kind": "mcp_tool_call", "tool_name": "veil_browser_open"],
        ]
        fake.send(["id": "elicit-1", "method": "mcpServer/elicitation/request", "params": veilElicitation])
        var openedReq: AgentRequest?
        while let ev = await events.next() {
            if case let .requestOpened(r) = ev.event {
                openedReq = r
                break
            }
        }
        let first = try #require(openedReq)
        #expect(first.builtinVeilMCP)
        try await session.respond(nativeRequestID: first.nativeID, kind: first.kind, decision: RequestDecision(kind: .cancel))
        try await Task.sleep(for: .milliseconds(30))

        let sent = fake.received.withLock { $0 }
        #expect(sent.contains { $0["id"] == "elicit-1" && $0["result"] == ["action": "cancel"] })
        #expect(sent.contains { $0["method"] == "turn/interrupt" && $0["params"]?["threadId"] == "th-1" })

        // Switch session to .auto mid-turn -> second built-in veil MCP elicitation auto-accepts without emitting requestOpened.
        try await session.setRuntimeMode(.auto)
        fake.send(["id": "elicit-2", "method": "mcpServer/elicitation/request", "params": veilElicitation])
        try await Task.sleep(for: .milliseconds(30))
        let sentAfter = fake.received.withLock { $0 }
        #expect(sentAfter.contains { $0["id"] == "elicit-2" && $0["result"]?["action"] == "accept" })

        // Finish FakeCodexServer's Turn 1 cleanly.
        try await session.respond(nativeRequestID: pendingApproval.nativeID, kind: pendingApproval.kind,
                                  decision: RequestDecision(kind: .accept))
        while let ev = await events.next() {
            if case .turnCompleted = ev.event { break }
        }

        await session.close()
        fake.finish()
    }
}
