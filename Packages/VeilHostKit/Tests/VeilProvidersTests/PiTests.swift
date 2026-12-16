import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

private final class FakePiRPCServer: Sendable {
    let toClient: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var received: [JSONValue] = []
        var waiters: [CheckedContinuation<JSONValue, Never>] = []
    }

    init() {
        (toClient, output) = AsyncStream<Data>.makeStream()
    }

    func receive(_ line: Data) -> Bool {
        let stripped = line.last == 0x0A ? Data(line.dropLast()) : line
        guard let message = try? JSONValue.parse(stripped) else { return false }
        let waiter = state.withLock { state -> CheckedContinuation<JSONValue, Never>? in
            if !state.waiters.isEmpty {
                return state.waiters.removeFirst()
            }
            state.received.append(message)
            return nil
        }
        waiter?.resume(returning: message)
        return true
    }

    func nextCommand() async -> JSONValue {
        await withCheckedContinuation { continuation in
            let buffered = state.withLock { state -> JSONValue? in
                if !state.received.isEmpty {
                    return state.received.removeFirst()
                }
                state.waiters.append(continuation)
                return nil
            }
            if let buffered { continuation.resume(returning: buffered) }
        }
    }

    func send(_ frame: JSONValue) {
        var line = try! frame.serialized()
        line.append(0x0A)
        output.yield(line)
    }

    func sendRaw(_ data: Data) {
        output.yield(data)
    }

    func respond(to command: JSONValue, data: JSONValue? = nil) {
        var frame: [String: JSONValue] = [
            "type": "response",
            "command": command["type"] ?? "",
            "success": true,
        ]
        if let id = command["id"] { frame["id"] = id }
        if let data { frame["data"] = data }
        send(.object(frame))
    }

    func fail(command: JSONValue, error: String) {
        var frame: [String: JSONValue] = [
            "type": "response",
            "command": command["type"] ?? "",
            "success": false,
            "error": .string(error),
        ]
        if let id = command["id"] { frame["id"] = id }
        send(.object(frame))
    }

    func finish() {
        output.finish()
    }
}

@Suite struct PiTests {
    // MARK: - PiMapping Unit Tests

    @Test func thinkingLevelsMirrorPiRules() {
        let nonReasoning: JSONValue = ["id": "gpt-4o", "reasoning": false]
        #expect(PiMapping.thinkingLevels(for: nonReasoning).isEmpty)

        let full: JSONValue = [
            "id": "gpt-6.2-sol",
            "reasoning": true,
            "thinkingLevelMap": ["off": .null, "minimal": .null, "low": "low", "medium": "medium", "high": "high", "xhigh": "xhigh", "max": "max"],
        ]
        #expect(PiMapping.thinkingLevels(for: full) == ["low", "medium", "high", "xhigh", "max"])

        let basicReasoning: JSONValue = ["id": "sonnet", "reasoning": true]
        #expect(PiMapping.thinkingLevels(for: basicReasoning) == ["off", "minimal", "low", "medium", "high"])

        #expect(PiMapping.clampThinkingLevel("off", available: ["low", "medium", "high"]) == "low")
        #expect(PiMapping.clampThinkingLevel("max", available: ["low", "medium", "high"]) == "high")
        #expect(PiMapping.clampThinkingLevel("medium", available: []) == nil)
    }

    @Test func modelCatalogFiltersNonChatAndUnknownAndSetsMetadata() {
        let state: JSONValue = [
            "model": ["provider": "openai", "id": "gpt-6.2-sol"],
            "thinkingLevel": "high",
        ]
        let response: JSONValue = [
            "models": [
                ["id": "unknown", "provider": "unknown", "name": "unknown", "reasoning": false, "type": "chat"],
                ["id": "gpt-image-1", "provider": "openai", "name": "GPT Image", "reasoning": false, "type": "image"],
                ["id": "gpt-6.2-sol", "provider": "openai", "name": "GPT-6.2 Sol", "reasoning": true, "contextWindow": 272000,
                 "thinkingLevelMap": ["off": .null, "minimal": .null, "low": "low", "medium": "medium", "high": "high", "xhigh": "xhigh", "max": .null]],
                ["id": "gpt-4o", "provider": "openai", "name": "GPT-4o", "reasoning": false, "contextWindow": 128000, "type": "chat"],
            ],
        ]
        let models = PiMapping.models(from: response, state: state)
        #expect(models.map(\.id) == ["openai/gpt-6.2-sol", "openai/gpt-4o"])
        #expect(models[0].isDefault)
        #expect(models[0].displayName == "GPT-6.2 Sol · openai")
        #expect(models[0].providerID == "openai" && models[0].providerName == "openai")
        #expect(models[0].efforts == ["low", "medium", "high", "xhigh"])
        #expect(models[0].defaultEffort == "high")
        #expect(models[0].effortOptionsKnown)

        #expect(!models[1].isDefault)
        #expect(models[1].efforts.isEmpty)
        #expect(models[1].defaultEffort == nil)
        #expect(models[1].effortOptionsKnown)

        let windows = PiMapping.contextWindows(from: response)
        #expect(windows["openai/gpt-6.2-sol"] == 272000)
        #expect(windows["openai/gpt-4o"] == 128000)
    }

    @Test func toolItemsMapBuiltinsAndMCP() {
        let bash = PiMapping.toolItem(toolCallID: "t1", toolName: "bash", args: ["command": "ls -la"],
                                      result: ["content": [["type": "text", "text": "file.swift"]]],
                                      isError: false, completed: true, durationMs: 42, cwd: "/repo")
        #expect(bash.kind == .command)
        #expect(bash.status == .completed)
        #expect(bash.command?.command == "ls -la")
        #expect(bash.command?.exitCode == 0)
        #expect(bash.command?.durationMillis == 42)
        #expect(bash.command?.outputSummary == "file.swift")

        let write = PiMapping.toolItem(toolCallID: "t2", toolName: "write", args: ["path": "a.txt"],
                                       result: nil, isError: false, completed: true, durationMs: 5)
        #expect(write.kind == .fileChange)
        #expect(write.fileChanges == [FileChangeRecord(path: "a.txt", kind: .add)])

        let edit = PiMapping.toolItem(toolCallID: "t3", toolName: "edit", args: ["path": "b.swift"],
                                      result: ["details": ["patch": "--- a/b.swift\n+++ b/b.swift\n@@ -1 +1,2 @@\n-old\n+new\n+more"]],
                                      isError: false, completed: true, durationMs: 9)
        #expect(edit.kind == .fileChange)
        #expect(edit.fileChanges == [FileChangeRecord(path: "b.swift", kind: .modify, additions: 2, deletions: 1)])

        let mcp = PiMapping.toolItem(toolCallID: "t4", toolName: "mcp__veil__veil_browser_open",
                                     args: ["url": "https://example.com"],
                                     result: ["content": [["type": "text", "text": "ok"]]],
                                     isError: false, completed: true, durationMs: 12)
        #expect(mcp.kind == .toolCall)
        #expect(mcp.toolCall?.server == "veil")
        #expect(mcp.toolCall?.tool == "veil_browser_open")
    }

    @Test func usageContextFailureAndListModelsHelpers() {
        let usageJSON: JSONValue = ["input": 100, "cacheRead": 50, "cacheWrite": 10, "output": 25, "reasoning": 5, "totalTokens": 185]
        #expect(PiMapping.usage(usageJSON) == Usage(inputTokens: 160, cachedInputTokens: 50, outputTokens: 25, reasoningTokens: 5))
        #expect(PiMapping.contextUsage(usageJSON, window: 200000) == ContextUsage(usedTokens: 185, windowTokens: 200000))

        let instance = InstanceID("pin_pi")
        #expect(PiMapping.outcome(errorMessage: nil, aborted: true, instance: instance, model: nil) == .interrupted)
        #expect(PiMapping.outcome(errorMessage: "No API key for openai", aborted: false, instance: instance, model: nil) ==
            .failed(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "pi", "need": "model_provider"], recovery: [.runSetup(instance: instance, driver: "pi")])))
        #expect(PiMapping.outcome(errorMessage: "HTTP 429 rate limit exceeded", aborted: false, instance: instance, model: nil) == .limited(resetAt: nil))
        #expect(PiMapping.outcome(errorMessage: "Model not found: x/y", aborted: false, instance: instance, model: "x/y") ==
            .failed(DomainError(VPErrorCode.providerModelUnavailable, ["driver": "pi", "model": "x/y"])))

        #expect(!PiMapping.listModelsHasCatalog("No models available. Use /login"))
        #expect(!PiMapping.listModelsHasCatalog("provider  model  context  max-out  thinking  images\n"))
        #expect(PiMapping.listModelsHasCatalog("provider  model  context  max-out  thinking  images\nopenai    gpt-4o 128K     16.4K    no        yes\n"))
    }

    @Test func extensionUIRequestAndResponseMapping() {
        let confirm = PiMapping.extensionUIRequest(id: "u1", frame: ["method": "confirm", "title": "Confirm", "message": "Run?"])
        #expect(confirm?.kind == .permissionApproval)
        #expect(PiMapping.extensionUIResponse(id: "u1", method: "confirm", decision: .init(kind: .accept))["confirmed"] == true)
        #expect(PiMapping.extensionUIResponse(id: "u1", method: "confirm", decision: .init(kind: .decline))["confirmed"] == false)

        let select = PiMapping.extensionUIRequest(id: "u2", frame: ["method": "select", "title": "Pick", "options": ["A", "B"]])
        #expect(select?.kind == .question)
        #expect(select?.questions.first?.options.map(\.label) == ["A", "B"])
        let answer = RequestDecision(kind: .answer, answers: [.init(questionID: "selection", values: ["B"])])
        #expect(PiMapping.extensionUIResponse(id: "u2", method: "select", decision: answer)["value"] == "B")

        let editor = PiMapping.extensionUIRequest(id: "u3", frame: ["method": "editor", "title": "Changelog", "prefill": "Line 1\nLine 2", "placeholder": "Write notes"])
        #expect(editor?.kind == .question)
        #expect(editor?.questions.first?.multiline == true)
        #expect(editor?.questions.first?.prefill == "Line 1\nLine 2")
        #expect(editor?.questions.first?.placeholder == "Write notes")
    }

    // MARK: - Wire-Level PiSession Tests

    private func openTestSession(server: FakePiRPCServer) async throws -> PiSession {
        let instance = InstanceID("pin_pi")
        let request = SessionRequest(threadID: ThreadID("thr_pi"), sessionID: SessionID("ses_pi"), instanceID: instance,
                                     workspacePath: "/tmp", selection: ModelSelection(instance: instance),
                                     runtimeMode: .fullAccess, environment: [:])
        let connection = PiConnection(input: server.toClient, writer: { server.receive($0) })
        let session = PiSession(connection: connection, process: nil, overlay: nil,
                                nativeID: "native-1", workspace: "/tmp", request: request)
        let handshake = Task {
            let stateCmd = await server.nextCommand()
            #expect(stateCmd["type"] == "get_state")
            server.respond(to: stateCmd, data: [
                "sessionId": "pi-session-42",
                "model": ["provider": "openai", "id": "gpt-6.2-sol"],
                "thinkingLevel": "medium",
            ])
            let modelsCmd = await server.nextCommand()
            #expect(modelsCmd["type"] == "get_available_models")
            server.respond(to: modelsCmd, data: [
                "models": [
                    ["id": "gpt-6.2-sol", "provider": "openai", "name": "GPT-6.2 Sol", "reasoning": true, "contextWindow": 272000,
                     "thinkingLevelMap": ["off": .null, "minimal": .null, "low": "low", "medium": "medium", "high": "high", "xhigh": "xhigh", "max": "max"]],
                    ["id": "claude-sonnet-5", "provider": "anthropic", "name": "Claude Sonnet 5", "reasoning": true, "contextWindow": 200000],
                ],
            ])
        }
        try await session.initialize()
        await handshake.value
        return session
    }

    @Test func fullTurnWithStreamingToolsAndStrictLFFraming() async throws {
        let server = FakePiRPCServer()
        let session = try await openTestSession(server: server)
        var iterator = session.events.makeAsyncIterator()

        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "pi-session-42"))
        guard case let .modelsPublished(models)? = await iterator.next()?.event else {
            Issue.record("expected modelsPublished")
            await session.close()
            server.finish()
            return
        }
        #expect(models.map(\.id) == ["openai/gpt-6.2-sol", "anthropic/claude-sonnet-5"])

        let turnID = TurnID("trn_1")
        let selection = ModelSelection(instance: InstanceID("pin_pi"), model: "anthropic/claude-sonnet-5",
                                       options: [VPSelectionOption.effort: "high"])
        let turnTask = Task {
            try await session.startTurn(TurnStart(turnID: turnID, input: [TurnInput(itemID: .make(), text: "Hello")],
                                                  selection: selection, runtimeMode: .fullAccess))
        }

        let setModel = await server.nextCommand()
        #expect(setModel["type"] == "set_model" && setModel["provider"] == "anthropic" && setModel["modelId"] == "claude-sonnet-5")
        server.respond(to: setModel, data: ["id": "claude-sonnet-5", "provider": "anthropic"])

        let setThinking = await server.nextCommand()
        #expect(setThinking["type"] == "set_thinking_level" && setThinking["level"] == "high")
        server.respond(to: setThinking)

        let promptCmd = await server.nextCommand()
        #expect(promptCmd["type"] == "prompt" && promptCmd["message"] == "Hello")
        server.respond(to: promptCmd, data: ["disposition": "started"])
        try await turnTask.value

        #expect(await iterator.next()?.event == .turnStarted(nativeTurnID: "pi-turn-1"))

        // Include U+2028 / U+2029 inside JSON string and CRLF line ending: must stay one frame!
        let textWithSep = "Line\u{2028}Sep\u{2029}Done"
        server.send(["type": "message_start", "message": ["role": "assistant"]])
        server.send(["type": "message_update", "assistantMessageEvent": ["type": "thinking_start", "contentIndex": 0]])
        server.send(["type": "message_update", "assistantMessageEvent": ["type": "thinking_delta", "contentIndex": 0, "delta": "Plan"]])
        server.send(["type": "message_update", "assistantMessageEvent": ["type": "thinking_end", "contentIndex": 0, "content": "Plan"]])
        let rawDelta = try JSONValue.object([
            "type": "message_update",
            "assistantMessageEvent": ["type": "text_delta", "contentIndex": 1, "delta": .string(textWithSep)],
        ]).serialized() + Data([0x0D, 0x0A])
        server.sendRaw(rawDelta)
        server.send(["type": "message_update", "assistantMessageEvent": ["type": "text_end", "contentIndex": 1, "content": .string(textWithSep)]])
        server.send(["type": "message_end", "message": [
            "role": "assistant",
            "stopReason": "toolUse",
            "usage": ["input": 100, "cacheRead": 20, "cacheWrite": 0, "output": 30, "reasoning": 10, "totalTokens": 150],
        ]])
        server.send(["type": "tool_execution_start", "toolCallId": "call-1", "toolName": "bash", "args": ["command": "echo hi"]])
        server.send(["type": "tool_execution_update", "toolCallId": "call-1", "toolName": "bash",
                     "partialResult": ["content": [["type": "text", "text": "part"]]]])
        server.send(["type": "tool_execution_end", "toolCallId": "call-1", "toolName": "bash",
                     "result": ["content": [["type": "text", "text": "hi"]]], "isError": false, "durationMs": 15])
        server.send(["type": "agent_settled", "aborted": false])

        var collected: [AgentEvent] = []
        while let ev = await iterator.next() {
            collected.append(ev.event)
            if case .turnCompleted = ev.event { break }
        }

        #expect(collected.contains(.textDelta(nativeItemID: "pi-thought-pi-turn-1-1-0", kind: .reasoning, text: "Plan")))
        #expect(collected.contains(.textDelta(nativeItemID: "pi-msg-pi-turn-1-1-1", kind: .assistantMessage, text: textWithSep)))
        #expect(collected.contains(.usageUpdated(Usage(inputTokens: 120, cachedInputTokens: 20, outputTokens: 30, reasoningTokens: 10))))
        #expect(collected.contains(.contextUpdated(ContextUsage(usedTokens: 150, windowTokens: 200000))))
        #expect(collected.contains { if case let .itemStarted(item) = $0 { return item.nativeID == "call-1" && item.kind == .command } else { return false } })
        #expect(collected.contains { if case let .itemUpdated(item) = $0 { return item.nativeID == "call-1" && item.command?.outputSummary == "part" } else { return false } })
        #expect(collected.contains { if case let .itemCompleted(item) = $0 { return item.nativeID == "call-1" && item.command?.exitCode == 0 } else { return false } })
        #expect(collected.last == .turnCompleted(.completed))

        await session.close()
        server.finish()
    }

    @Test func retryDeadlineUsesEventTime() {
        let now = Date(timeIntervalSince1970: 100)
        #expect(DomainError.upstreamRetry(delayMs: 4500, now: now).args["retryAtMs"] == "104500")
        #expect(DomainError.upstreamRetry(delayMs: 0, now: now).args["retryAtMs"] == nil)
        #expect(DomainError.upstreamRetry(delayMs: .max, now: now).args["retryAtMs"] == nil)
    }

    @Test func steerInterruptCompactRetryHandledAndExtensionUI() async throws {
        let server = FakePiRPCServer()
        let session = try await openTestSession(server: server)
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next() // sessionReady
        _ = await iterator.next() // modelsPublished

        // 1) Prompt returns handled -> completes immediately without agent_settled.
        let handledTask = Task {
            try await session.startTurn(TurnStart(turnID: TurnID("trn_h"), input: [TurnInput(itemID: .make(), text: "/myext")],
                                                  selection: ModelSelection(instance: InstanceID("pin_pi")), runtimeMode: .fullAccess))
        }
        let cmd1 = await server.nextCommand()
        server.respond(to: cmd1, data: ["disposition": "handled"])
        try await handledTask.value
        #expect(await iterator.next()?.event == .turnStarted(nativeTurnID: "pi-turn-1"))
        #expect(await iterator.next()?.event == .turnCompleted(.completed))

        // 2) Model not found maps to providerModelUnavailable.
        let badModelTask = Task {
            try await session.startTurn(TurnStart(turnID: TurnID("trn_m"), input: [TurnInput(itemID: .make(), text: "hi")],
                                                  selection: ModelSelection(instance: InstanceID("pin_pi"), model: "openai/missing"),
                                                  runtimeMode: .fullAccess))
        }
        let setBad = await server.nextCommand()
        server.fail(command: setBad, error: "Model not found: openai/missing")
        await #expect(throws: ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "pi", "model": "openai/missing"])) {
            try await badModelTask.value
        }

        // 3) Active turn with retry, extension UI confirm, steer, and interrupt.
        let runTask = Task {
            try await session.startTurn(TurnStart(turnID: TurnID("trn_2"), input: [TurnInput(itemID: .make(), text: "work")],
                                                  selection: ModelSelection(instance: InstanceID("pin_pi")), runtimeMode: .fullAccess))
        }
        let cmd2 = await server.nextCommand()
        server.respond(to: cmd2, data: ["disposition": "started"])
        try await runTask.value
        #expect(await iterator.next()?.event == .turnStarted(nativeTurnID: "pi-turn-2"))

        server.send(["type": "auto_retry_start", "attempt": 1, "maxAttempts": 3, "delayMs": 5000, "errorMessage": "529 overloaded"])
        guard case let .itemStarted(retryItem)? = await iterator.next()?.event else {
            Issue.record("expected retry itemStarted")
            return
        }
        #expect(retryItem.error?.args["retryAtMs"] != nil)
        #expect(retryItem.kind == .error && retryItem.error?.code == "provider.upstream_retrying")

        server.send(["type": "auto_retry_end", "success": true, "attempt": 2])
        guard case let .itemCompleted(retryDone)? = await iterator.next()?.event else {
            Issue.record("expected retry itemCompleted")
            return
        }
        #expect(retryDone.status == .completed)

        server.send(["type": "extension_ui_request", "id": "ui-1", "method": "confirm", "title": "Proceed?"])
        guard case let .requestOpened(req)? = await iterator.next()?.event else {
            Issue.record("expected requestOpened")
            return
        }
        #expect(req.nativeID == "ui-1" && req.kind == .permissionApproval)
        try await session.respond(nativeRequestID: "ui-1", kind: .permissionApproval, decision: .init(kind: .accept))
        let uiReply = await server.nextCommand()
        #expect(uiReply["type"] == "extension_ui_response" && uiReply["id"] == "ui-1" && uiReply["confirmed"] == true)

        let steerTask = Task { try await session.steer(TurnInput(itemID: .make(), text: "change course")) }
        let steerCmd = await server.nextCommand()
        #expect(steerCmd["type"] == "prompt" && steerCmd["streamingBehavior"] == "steer" && steerCmd["message"] == "change course")
        server.respond(to: steerCmd, data: ["disposition": "queued"])
        try await steerTask.value

        let interruptTask = Task { try await session.interrupt() }
        let clearCmd = await server.nextCommand()
        #expect(clearCmd["type"] == "clear_queue")
        server.respond(to: clearCmd, data: ["steering": [], "followUp": []])
        let abortCmd = await server.nextCommand()
        #expect(abortCmd["type"] == "abort")
        server.respond(to: abortCmd)
        try await interruptTask.value
        server.send(["type": "agent_settled", "aborted": true])
        #expect(await iterator.next()?.event == .turnCompleted(.interrupted))

        // 4) Compaction turn emits turnStarted, contextUpdated(nil), and turnCompleted(.completed).
        try await session.compact()
        #expect(await iterator.next()?.event == .turnStarted(nativeTurnID: "pi-compact-3"))
        let compactCmd = await server.nextCommand()
        #expect(compactCmd["type"] == "compact")
        server.respond(to: compactCmd, data: ["summary": "compacted", "tokensBefore": 1000])
        #expect(await iterator.next()?.event == .contextUpdated(nil))
        #expect(await iterator.next()?.event == .turnCompleted(.completed))

        await session.close()
        server.finish()
    }

    // MARK: - PiOverlay Isolation Tests

    @Test func overlayIsolatesConcurrentMCPWithoutTouchingRealAgentDir() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("veil-pi-overlay-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let agentDir = root.appendingPathComponent("home/.pi/agent")
        let skillsDir = agentDir.appendingPathComponent("skills/demo")
        let tmpDir = root.appendingPathComponent("tmp")
        try fm.createDirectory(at: skillsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        try Data("{\"openai\":{\"type\":\"api_key\",\"key\":\"test\"}}".utf8).write(to: agentDir.appendingPathComponent("auth.json"))
        try Data("skill".utf8).write(to: skillsDir.appendingPathComponent("SKILL.md"))
        try Data("{\"autoEnableCodemode\":false,\"mcpServers\":{\"Veil\":{\"url\":\"https://bad\"},\"userTool\":{\"command\":\"uvx\",\"args\":[\"tool\"]}}}".utf8)
            .write(to: agentDir.appendingPathComponent("mcp.json"))

        let env: [String: String] = [
            "HOME": root.appendingPathComponent("home").path,
            "TMPDIR": tmpDir.path,
            "PI_CODING_AGENT_DIR": agentDir.path,
            "VEIL_AGENT_INSTANCE": "pin_test",
        ]
        let s1 = [SessionMCPServer(name: "veil", transport: .http(url: "http://127.0.0.1:1001/mcp", headers: ["Authorization": "Bearer tok-1"]))]
        let s2 = [SessionMCPServer(name: "veil", transport: .http(url: "http://127.0.0.1:1002/mcp", headers: ["Authorization": "Bearer tok-2"]))]

        let o1 = try PiOverlay(environment: env, servers: s1)
        let o2 = try PiOverlay(environment: env, servers: s2)
        #expect(o1.directory != o2.directory)

        let attrs1 = try fm.attributesOfItem(atPath: o1.directory.path)
        #expect(attrs1[.posixPermissions] as? Int == 0o700)

        for (overlay, expectedTok) in [(o1, "Bearer tok-1"), (o2, "Bearer tok-2")] {
            #expect(overlay.directory.appendingPathComponent("auth.json").resolvingSymlinksInPath().path == agentDir.appendingPathComponent("auth.json").path)
            #expect(overlay.directory.appendingPathComponent("skills").resolvingSymlinksInPath().path == agentDir.appendingPathComponent("skills").path)
            let mcpFile = overlay.directory.appendingPathComponent("mcp.json")
            #expect(try fm.attributesOfItem(atPath: mcpFile.path)[.posixPermissions] as? Int == 0o600)
            let parsed = try JSONValue.parse(Data(contentsOf: mcpFile))
            #expect(parsed["autoEnableCodemode"] == false)
            #expect(parsed["mcpServers"]?["Veil"] == nil)
            #expect(parsed["mcpServers"]?["userTool"]?["command"] == "uvx")
            #expect(parsed["mcpServers"]?["veil"]?["headers"]?["Authorization"] == .string(expectedTok))
            #expect(parsed["mcpServers"]?["veil"]?["exposure"] == "direct")
            #expect(parsed["mcpServers"]?["veil"]?["timeout"] == 180)
        }

        o1.cleanup()
        o2.cleanup()
        #expect(!fm.fileExists(atPath: o1.directory.path))
        #expect(!fm.fileExists(atPath: o2.directory.path))
        let originalMCP = try JSONValue.parse(Data(contentsOf: agentDir.appendingPathComponent("mcp.json")))
        #expect(originalMCP["mcpServers"]?["Veil"] != nil)
    }

    // MARK: - Local Pi 1.7.0 CLI Integration (strictly isolated temp dir, PI_OFFLINE=1)

    @Test func localPiProbeHarvestAndSessionResumeInIsolatedDirectory() async throws {
        let inheritedPath = ProcessInfo.processInfo.environment["PATH"]
        guard let executable = ExecutableLocator.find("pi", path: inheritedPath, extraDirectories: PiDriver.defaultDirectories),
              let versionOut = try? await CommandRunner.run(executable, ["--version"], environment: PiDriver.offlineEnvironment(["PATH": inheritedPath ?? ""]), timeout: .seconds(15)),
              versionOut.succeeded,
              SemanticVersion(versionOut.stdout)?.description == "1.7.0" else {
            return
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("veil-pi-live-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let home = root.appendingPathComponent("home")
        let agentDir = home.appendingPathComponent(".pi/agent")
        let sessionsDir = agentDir.appendingPathComponent("sessions")
        let scratch = root.appendingPathComponent("scratch")
        try fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        let baseEnv: [String: String] = [
            "PATH": inheritedPath ?? "/usr/bin:/bin",
            "HOME": home.path,
            "TMPDIR": root.path,
            "PI_CODING_AGENT_DIR": agentDir.path,
            "PI_CODING_AGENT_SESSION_DIR": sessionsDir.path,
            "PI_OFFLINE": "1",
            "PI_SKIP_VERSION_CHECK": "1",
            "VEIL_AGENT_INSTANCE": "pin_pi_test",
        ]

        let driver = PiDriver()
        let instance = InstanceID("pin_pi_test")

        // 1) Empty isolated dir -> .notLoggedIn with version 1.7.0
        let emptyProbe = await driver.probe(ProbeContext(instanceID: instance, environment: baseEnv, executablePath: executable))
        #expect(emptyProbe.state == .notLoggedIn)
        #expect(emptyProbe.version == "1.7.0")

        // 2) Dummy API key -> .ready & harvestCatalog yields OpenAI catalog
        var authedEnv = baseEnv
        authedEnv["OPENAI_API_KEY"] = "sk-test-dummy"
        let readyProbe = await driver.probe(ProbeContext(instanceID: instance, environment: authedEnv, executablePath: executable))
        #expect(readyProbe.state == .ready)
        #expect(readyProbe.version == "1.7.0")

        let harvest = await driver.harvestCatalog(HarvestContext(instanceID: instance, environment: authedEnv,
                                                                 executablePath: executable, workspacePath: scratch.path))
        #expect(harvest.error == nil)
        #expect(!harvest.models.isEmpty)
        #expect(harvest.models.contains { $0.providerID == "openai" && !$0.efforts.isEmpty })

        // 3) Symlinked workspace (/tmp/...) opens cleanly and keeps sessionId across resume
        let symlinkName = "veil-pi-ws-\(UUID().uuidString)"
        let symlinkPath = "/tmp/\(symlinkName)"
        try fm.createSymbolicLink(atPath: symlinkPath, withDestinationPath: scratch.path)
        defer { try? fm.removeItem(atPath: symlinkPath) }

        let sessionReq1 = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance,
                                         workspacePath: symlinkPath, selection: ModelSelection(instance: instance),
                                         runtimeMode: .fullAccess, environment: authedEnv, executablePath: executable)
        let live1 = try await driver.openSession(sessionReq1)
        var iter1 = live1.events.makeAsyncIterator()
        guard case let .sessionReady(nativeID)? = await iter1.next()?.event else {
            Issue.record("expected sessionReady from live pi")
            await live1.close()
            return
        }
        await live1.close()

        var sessionReq2 = SessionRequest(threadID: sessionReq1.threadID, sessionID: .make(), instanceID: instance,
                                         workspacePath: symlinkPath, selection: ModelSelection(instance: instance),
                                         runtimeMode: .fullAccess, resumeNativeSessionID: nativeID,
                                         environment: authedEnv, executablePath: executable)
        sessionReq2.mcp = McpEndpoint(url: "http://127.0.0.1:9999/mcp", token: "tok-resume")
        let live2 = try await driver.openSession(sessionReq2)
        var iter2 = live2.events.makeAsyncIterator()
        guard case let .sessionReady(resumedID)? = await iter2.next()?.event else {
            Issue.record("expected sessionReady on resumed live pi")
            await live2.close()
            return
        }
        #expect(resumedID == nativeID)
        await live2.close()
    }

    @Test func slashCommandsParsingAndInitializePublication() async throws {
        #expect(PiDriver.capabilities.skillCommandPrefix == "skill:")
        let reply: JSONValue = [
            "commands": [
                ["name": "mcp", "description": "Manage MCP servers", "source": "extension"],
                ["name": "skill:demo-skill", "description": "Demo skill description", "source": "skill"],
            ],
        ]
        #expect(PiMapping.slashCommands(from: reply) == [
            SlashCommandInfo(name: "mcp", description: "Manage MCP servers", kind: .command),
            SlashCommandInfo(name: "skill:demo-skill", description: "Demo skill description", kind: .skill),
        ])

        let server = FakePiRPCServer()
        let connection = PiConnection(input: server.toClient, writer: { server.receive($0) })
        let req = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: InstanceID("pin_pi"),
                                 workspacePath: "/tmp", selection: ModelSelection(instance: InstanceID("pin_pi")),
                                 runtimeMode: .fullAccess, environment: [:])
        let session = PiSession(connection: connection, process: nil, overlay: nil,
                                nativeID: "pi-session-cmd", workspace: "/tmp", request: req)
        let handshake = Task {
            let stateCmd = await server.nextCommand()
            server.respond(to: stateCmd, data: ["sessionId": "pi-session-cmd"])
            let modelsCmd = await server.nextCommand()
            server.respond(to: modelsCmd, data: ["models": [["id": "gpt-6.2-sol", "provider": "openai", "name": "GPT-6.2 Sol"]]])
            let commandsCmd = await server.nextCommand()
            #expect(commandsCmd["type"] == "get_commands")
            server.respond(to: commandsCmd, data: reply)
        }
        try await session.initialize(readingCommands: true)
        await handshake.value
        var iterator = session.events.makeAsyncIterator()
        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "pi-session-cmd"))
        guard case .modelsPublished? = await iterator.next()?.event else {
            Issue.record("expected modelsPublished")
            await session.close()
            server.finish()
            return
        }
        guard case let .slashCommandsPublished(commands)? = await iterator.next()?.event else {
            Issue.record("expected slashCommandsPublished")
            await session.close()
            server.finish()
            return
        }
        #expect(commands.map(\.name) == ["mcp", "skill:demo-skill"])
        await session.close()
        server.finish()
    }

    @Test func bashToolExecutionUpdateEmitsIncrementalCommandOutputDeltas() async throws {
        let server = FakePiRPCServer()
        let connection = PiConnection(input: server.toClient, writer: { server.receive($0) })
        let req = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: InstanceID("pin_pi"),
                                 workspacePath: "/tmp", selection: ModelSelection(instance: InstanceID("pin_pi")),
                                 runtimeMode: .fullAccess, environment: [:])
        let session = PiSession(connection: connection, process: nil, overlay: nil,
                                nativeID: "pi-session-out", workspace: "/tmp", request: req)
        let handshake = Task {
            server.respond(to: await server.nextCommand(), data: ["sessionId": "pi-session-out"])
            server.respond(to: await server.nextCommand(), data: ["models": [["id": "gpt-6.2-sol", "provider": "openai", "name": "GPT-6.2 Sol"]]])
        }
        try await session.initialize()
        await handshake.value
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next() // sessionReady
        _ = await iterator.next() // modelsPublished

        let promptTask = Task {
            let cmd = await server.nextCommand()
            server.respond(to: cmd)
            server.send(["type": "tool_execution_start", "toolCallId": "call_1", "toolName": "bash", "args": ["command": "ls"]])
            server.send(["type": "tool_execution_update", "toolCallId": "call_1", "toolName": "bash",
                         "partialResult": ["content": [["type": "text", "text": "alpha\n"]]]])
            server.send(["type": "tool_execution_update", "toolCallId": "call_1", "toolName": "bash",
                         "partialResult": ["content": [["type": "text", "text": "alpha\nbeta\n"]]]])
            server.send(["type": "tool_execution_end", "toolCallId": "call_1", "toolName": "bash",
                         "isError": false, "durationMs": 12,
                         "result": ["content": [["type": "text", "text": "alpha\nbeta\n"]]]])
            server.send(["type": "agent_settled"])
        }
        try await session.startTurn(TurnStart(turnID: TurnID("trn_pi"), input: [TurnInput(itemID: ItemID("itm_pi"), text: "ls")],
                                              selection: ModelSelection(instance: InstanceID("pin_pi")), runtimeMode: .fullAccess))
        await promptTask.value

        var events: [AgentEvent] = []
        while let event = await iterator.next() {
            events.append(event.event)
            if case .turnCompleted = event.event { break }
        }
        await session.close()
        server.finish()

        let deltas = events.compactMap { event -> String? in
            if case let .commandOutputDelta(itemID, chunk) = event, itemID == "call_1" { return chunk }
            return nil
        }
        #expect(deltas == ["alpha\n", "beta\n"])
        let completed = events.compactMap { event -> AgentItem? in
            if case let .itemCompleted(item) = event, item.nativeID == "call_1" { return item }
            return nil
        }.first
        #expect(completed?.commandFullOutput == "alpha\nbeta\n")
    }

    @Test func piAuditRegressionsRetryClearUsageTruncationSlashSplitBaselineRestoreAndNotifications() async throws {
        // 1. splitModelID with "/" in provider name, clampThinkingLevel unknown -> nil, contextUsage(0) -> nil.
        let catalog = PiMapping.models(from: [
            "models": [
                ["id": "claude-sonnet", "provider": "acme/gateway", "name": "Sonnet", "reasoning": true],
                ["id": "gpt-4o", "provider": "openai", "name": "GPT-4o", "reasoning": false],
            ],
        ], state: ["model": ["provider": "openai", "id": "gpt-4o"]])
        #expect(catalog.first { $0.id == "acme/gateway/claude-sonnet" }?.defaultEffort == nil)
        let split = PiMapping.splitModelID("acme/gateway/claude-sonnet", catalog: catalog)
        #expect(split?.provider == "acme/gateway" && split?.modelID == "claude-sonnet")
        #expect(PiMapping.clampThinkingLevel("bogus", available: ["low", "high"]) == nil)
        #expect(PiMapping.contextUsage(["totalTokens": 0], window: 200000) == nil)
        #expect(PiMapping.parseCompactCommand("/compact focus on tests") == (true, "focus on tests"))

        // 2. Session behaviors: cumulative multi-message usage, auto_retry_end clearing error,
        // compaction_end estimatedTokensAfter, rolling-tail totalBytes, notify, extension_error,
        // baseline restore, and extension_ui_request timeout.
        let server = FakePiRPCServer()
        let session = try await openTestSession(server: server)
        var iter = session.events.makeAsyncIterator()
        _ = await iter.next() // sessionReady
        _ = await iter.next() // modelsPublished

        // Explicit model turn -> then nil model turn restores baselineModel ("openai/gpt-6.2-sol").
        let t1 = Task {
            try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "work")],
                                                  selection: ModelSelection(instance: InstanceID("pin_pi"), model: "anthropic/claude-sonnet-5"),
                                                  runtimeMode: .fullAccess))
        }
        let set1 = await server.nextCommand()
        #expect(set1["type"] == "set_model" && set1["modelId"] == "claude-sonnet-5")
        server.respond(to: set1, data: ["id": "claude-sonnet-5", "provider": "anthropic"])
        let prompt1 = await server.nextCommand()
        server.respond(to: prompt1, data: ["disposition": "started"])
        try await t1.value

        server.send(["type": "message_start", "message": ["role": "assistant"]])
        server.send(["type": "message_end", "message": [
            "role": "assistant", "stopReason": "error", "errorMessage": "transient blip",
            "usage": ["input": 100, "cacheRead": 20, "cacheWrite": 0, "output": 10, "reasoning": 2],
        ]])
        server.send(["type": "auto_retry_start", "attempt": 1, "maxAttempts": 3, "errorMessage": "blip"])
        server.send(["type": "auto_retry_end", "success": true])
        server.send(["type": "extension_ui_request", "method": "notify", "notifyType": "info", "message": "Heads up"])
        server.send(["type": "extension_error", "error": "hook failed"])
        server.send(["type": "compaction_end", "result": ["estimatedTokensAfter": 1234]])
        server.send(["type": "tool_execution_start", "toolCallId": "b1", "toolName": "bash", "args": ["command": "seq 10"]])
        server.send(["type": "tool_execution_update", "toolCallId": "b1", "toolName": "bash",
                     "partialResult": ["content": [["type": "text", "text": "ab"]], "details": ["truncation": ["totalBytes": 2]]]])
        server.send(["type": "tool_execution_update", "toolCallId": "b1", "toolName": "bash",
                     "partialResult": ["content": [["type": "text", "text": "bcde"]], "details": ["truncation": ["totalBytes": 5]]]])
        server.send(["type": "message_start", "message": ["role": "assistant"]])
        server.send(["type": "message_end", "message": [
            "role": "assistant", "stopReason": "stop",
            "usage": ["input": 50, "cacheRead": 0, "cacheWrite": 10, "output": 20, "reasoning": 3],
        ]])
        server.send(["type": "agent_settled", "aborted": false])

        var ev1: [AgentEvent] = []
        while let ev = await iter.next() {
            ev1.append(ev.event)
            if case .turnCompleted = ev.event { break }
        }
        #expect(ev1.last == .turnCompleted(.completed))
        #expect(ev1.contains(.usageUpdated(Usage(inputTokens: 180, cachedInputTokens: 20, outputTokens: 30, reasoningTokens: 5))))
        #expect(ev1.contains(.contextUpdated(ContextUsage(usedTokens: 1234, windowTokens: 200000))))
        #expect(ev1.contains { if case let .itemCompleted(i) = $0 { i.kind == .notice && i.text == "Heads up" } else { false } })
        #expect(ev1.contains { if case let .itemCompleted(i) = $0 { i.kind == .error && i.text == "hook failed" } else { false } })
        let bashDeltas = ev1.compactMap { if case let .commandOutputDelta(id, c) = $0, id == "b1" { c } else { nil } }
        #expect(bashDeltas == ["ab", "cde"])

        // Returning to nil model restores baselineModel ("openai/gpt-6.2-sol"), and /compact routes to compact RPC.
        let t2 = Task {
            try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "back")],
                                                  selection: ModelSelection(instance: InstanceID("pin_pi")), runtimeMode: .fullAccess))
        }
        let restoreModel = await server.nextCommand()
        #expect(restoreModel["type"] == "set_model" && restoreModel["provider"] == "openai" && restoreModel["modelId"] == "gpt-6.2-sol")
        server.respond(to: restoreModel, data: ["id": "gpt-6.2-sol", "provider": "openai", "thinkingLevel": "medium"])
        let prompt2 = await server.nextCommand()
        server.respond(to: prompt2, data: ["disposition": "started"])
        try await t2.value
        server.send(["type": "agent_settled", "aborted": false])
        while let ev = await iter.next() { if case .turnCompleted = ev.event { break } }

        let tCompact = Task {
            try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "/compact focus on tests")],
                                                  selection: ModelSelection(instance: InstanceID("pin_pi")), runtimeMode: .fullAccess))
        }
        let compactCmd = await server.nextCommand()
        #expect(compactCmd["type"] == "compact" && compactCmd["customInstructions"] == "focus on tests")
        server.respond(to: compactCmd, data: ["estimatedTokensAfter": 500])
        try await tCompact.value
        while let ev = await iter.next() { if case .turnCompleted = ev.event { break } }

        await session.close()
        server.finish()
    }
}
