import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

/// Replays a session recorded from the real `agy acp` (§7.11) through the
/// generic ACP adapter with the Antigravity profile. The replay harness is the
/// same one as the Codex recording: frame order and decisions must match.
@Suite struct RecordedACPTests {
    @Test func editAndVerifyTurnRecordedOn1_5_3() async throws {
        let recorded = try RecordedCodexServer(fixture: "antigravity-1.5.3-edit-and-verify.ndjson")
        let replay = Task { await recorded.run() }
        let instance = InstanceID("pin_x")
        let rpc = JSONRPCConnection(input: recorded.toClient, writer: { recorded.receive($0) }, includeVersion: true)
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity,
                                                request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                        workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                                                        runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "205fba9d-c989-4300-8d72-d14a25db21fc"))

        // Live choices describe this model alone. The scratch probe learns
        // the other families and their defaults independently (§7.6).
        guard case let .modelOptionsObserved(models) = await iterator.next()?.event else {
            Issue.record("expected the session's model catalog")
            return
        }
        #expect(models.map(\.id) == ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "claude-opus-5-5", "claude-sonnet-5-5"])
        #expect(models[0] == ModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", isDefault: true,
                                       efforts: ["low", "medium", "high", "xhigh"]))
        #expect(models[1].efforts.isEmpty && !models[1].effortOptionsKnown)
        #expect(models[3].displayName == "Claude Opus 5.5")
        #expect(models.filter(\.isDefault).count == 1)

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "fix greeting")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .supervised))
        var events: [SessionEvent] = []
        while let event = await iterator.next() {
            events.append(event)
            if case let .requestOpened(request) = event.event {
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept, optionID: "allow"))
            }
            if case .turnCompleted = event.event { break }
        }
        await replay.value
        #expect(recorded.mismatches.withLock { $0 } == [])

        let kinds = events.map(\.event)
        #expect(kinds.contains(.turnStarted(nativeTurnID: "turn-1")))
        #expect(kinds.last == .turnCompleted(.completed))
        #expect(events.allSatisfy { $0.nativeTurnID == "turn-1" })

        // Streamed text: reasoning and the final answer arrive as increments.
        var streamed: [String: String] = [:]
        for case let .textDelta(item, kind, text) in kinds where kind == .assistantMessage { streamed[item, default: ""] += text }
        #expect(streamed.count == 1)
        #expect(streamed.values.first?.contains("hello, veil") == true)
        #expect(kinds.contains { if case let .textDelta(_, kind, text) = $0 { kind == .reasoning && text.contains("trailing period") } else { false } })

        // Two permission requests, native options passed through: allow and deny.
        let requests = kinds.compactMap { if case let .requestOpened(request) = $0 { request } else { nil } }
        #expect(requests.map(\.kind) == [.fileChangeApproval, .commandApproval])
        #expect(requests[0].options.map(\.id) == ["allow", "deny"])
        #expect(requests[0].paths == ["greeting.txt"])
        #expect(requests[1].command == "cat greeting.txt")

        // The edit and the verification command complete with their details.
        let edit = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .fileChange { item } else { nil } }.first
        #expect(edit?.fileChanges?.first?.path == "greeting.txt")
        #expect(edit?.fileChanges?.first?.additions == 1)
        #expect(edit?.fileChanges?.first?.deletions == 1)
        let command = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .command { item } else { nil } }.first
        #expect(command?.command?.command == "cat greeting.txt")
        #expect(command?.command?.exitCode == 0)
        #expect(command?.command?.outputSummary?.contains("hello, veil") == true)
        #expect(kinds.contains(.usageUpdated(Usage(inputTokens: 82232, cachedInputTokens: 55147, outputTokens: 540, reasoningTokens: 384))))
        let publishedCommands = kinds.compactMap { if case let .slashCommandsPublished(commands) = $0 { commands } else { nil } }.first
        #expect(publishedCommands?.contains { $0.name == "goal" } == true)

        // The supervised mode needs no configuration call: the session already
        // is in "default", so the client frames are exactly the recording's.
        let sent = recorded.clientFrames.withLock { $0 }
        let configCalls = sent.filter { $0["method"]?.string == "session/set_config_option" }
        #expect(configCalls.isEmpty)
        #expect(sent.compactMap { $0["method"]?.string } == ["initialize", "session/new", "session/prompt"])
        await session.close()
    }

    @Test func exactReplyTurnRecordedOnGrok1_0_92() async throws {
        // Recorded 2026-12-09 against the real `grok --no-auto-update agent stdio`
        // (1.0.92) on the official endpoint: a one-shot exact-reply turn.
        let recorded = try RecordedCodexServer(fixture: "grok-1.0.92-exact-reply.ndjson")
        let replay = Task { await recorded.run() }
        let instance = InstanceID("pin_x")
        let rpc = JSONRPCConnection(input: recorded.toClient, writer: { recorded.receive($0) }, includeVersion: true)
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .grok,
                                                request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                        workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                                                        runtimeMode: .fullAccess, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "01a25980-ab2c-7561-863b-155a8e69bcd7"))
        guard case let .modelsPublished(models) = await iterator.next()?.event else {
            Issue.record("expected Grok's model catalog")
            return
        }
        #expect(models.map(\.id) == ["grok-4.7", "grok-4.7-build-fast", "grok-4.6", "grok-4.5"])
        #expect(models.filter(\.isDefault).map(\.id) == ["grok-4.7"])
        #expect(models.prefix(3).allSatisfy { $0.efforts == ["xhigh", "high", "medium", "low"] })
        #expect(models.last?.efforts == ["high", "medium", "low"])
        #expect(models.allSatisfy { $0.defaultEffort == "high" })

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "Reply with exactly: veil-grok-test-ok")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .fullAccess))
        var kinds: [AgentEvent] = []
        while let event = await iterator.next() {
            kinds.append(event.event)
            if case .turnCompleted = event.event { break }
        }
        await replay.value
        #expect(recorded.mismatches.withLock { $0 } == [])

        #expect(kinds.last == .turnCompleted(.completed))
        var streamed = ""
        for case let .textDelta(_, kind, text) in kinds where kind == .assistantMessage { streamed += text }
        #expect(streamed.contains("veil-grok-test-ok"))
        #expect(kinds.contains(.contextUpdated(ContextUsage(usedTokens: 18776, windowTokens: 256000))))
        await session.close()
    }

    @Test func upstreamRetryingSurfacesAnErrorItemRecordedOnGrok1_0_92() async throws {
        // Recorded 2026-12-09 from a real session whose upstream endpoint was
        // unreachable: xAI retried silently (50 attempts) while the turn looked
        // stuck. The adapter must surface each retry as a visible error item.
        // The fixture is the genuine frame prefix, ending after the third retry.
        let recorded = try RecordedCodexServer(fixture: "grok-1.0.92-upstream-retrying.ndjson")
        let replay = Task { await recorded.run() }
        let instance = InstanceID("pin_x")
        let rpc = JSONRPCConnection(input: recorded.toClient, writer: { recorded.receive($0) }, includeVersion: true)
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .grok,
                                                request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                        workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                                                        runtimeMode: .fullAccess, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "01a2596e-e42a-78e3-a56f-b89115278f92"))
        guard case let .modelsPublished(models) = await iterator.next()?.event else {
            Issue.record("expected the custom endpoint's model catalog")
            return
        }
        #expect(models.allSatisfy { $0.efforts.isEmpty && $0.defaultEffort == nil })

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "Reply with exactly: veil-grok-test-ok")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .fullAccess))
        var retries: [(started: Bool, attempt: String, detail: String)] = []
        while let event = await iterator.next() {
            switch event.event {
            case let .itemStarted(item) where item.nativeID == "upstream-retry":
                retries.append((true, item.error?.args["attempt"] ?? "", item.error?.args["detail"] ?? ""))
            case let .itemUpdated(item) where item.nativeID == "upstream-retry":
                retries.append((false, item.error?.args["attempt"] ?? "", item.error?.args["detail"] ?? ""))
            default:
                break
            }
            if retries.count >= 3 { break }
        }
        await replay.value
        #expect(recorded.mismatches.withLock { $0 } == [])
        #expect(retries.count == 3)
        #expect(retries[0].started && retries[0].attempt == "1")
        #expect(!retries[1].started && retries[1].attempt == "2")
        #expect(!retries[2].started && retries[2].attempt == "3")
        #expect(retries[0].detail.contains("error sending request"))
        await session.close()
    }

    @Test func grokEffortUsesTheAdvertisedConfigIDBeforePrompting() async throws {
        func options(_ current: JSONValue) -> JSONValue {
            [
                ["id": "model", "type": "select", "category": "model", "currentValue": "a",
                 "options": [["value": "a"], ["value": "b"], ["value": "c"]]],
                ["id": "reasoning_effort", "type": "select", "category": "thought_level",
                 "currentValue": current, "options": [["value": "high"], ["value": "low"]]],
            ]
        }
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s", "configOptions": options("high"), "models": ["availableModels": [
                ["modelId": "c", "_meta": ["reasoningEffort": "medium", "reasoningEfforts": [
                    ["value": "medium"], ["value": "medium"], ["value": ""], ["value": "max"],
                ]]],
                ["modelId": "b", "_meta": ["supportsReasoningEffort": false, "reasoningEfforts": [["value": "high"]]]],
                ["modelId": "a"],
            ]]],
            "session/set_config_option": ["configOptions": options("low")],
            "session/prompt": ["stopReason": "end_turn"],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_x")
        let selection = ModelSelection(instance: instance, model: "a", options: ["effort": "low"])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .grok,
            request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                    workspacePath: "/w", selection: selection, runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next()
        guard case let .modelsPublished(models) = await iterator.next()?.event else {
            Issue.record("expected a catalog before the first prompt")
            return
        }
        #expect(models.map(\.efforts) == [["high", "low"], [], ["medium", "max"]])
        #expect(models.map(\.defaultEffort) == ["high", nil, "medium"])
        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "x")],
                                              selection: selection, runtimeMode: .supervised))
        let calls = await server.waitForRequests(4)
        #expect(calls.compactMap { $0["method"]?.string } == ["initialize", "session/new", "session/set_config_option", "session/prompt"])
        let change = try #require(calls.first { $0["method"] == "session/set_config_option" })
        #expect(change["params"] == ["sessionId": "s", "configId": "reasoning_effort", "value": "low"])
        await session.close()
    }

    @Test func capabilitiesReadEitherCasingButNotVendorMeta() {
        // agy 1.5.3's initialize, abridged: camelCase and snake_case duplicates.
        // The system prompt appears only as a vendor extension, which measured
        // behavior (agy 1.5.27 accepts then ignores it) rules out as a channel.
        let initialize: JSONValue = ["agentCapabilities": [
            "loadSession": true, "load_session": true,
            "promptCapabilities": ["image": true, "embeddedContext": true],
            "sessionCapabilities": ["resume": [:], "close": [:]], "session_capabilities": ["resume": [:], "close": [:]],
            "mcp_capabilities": ["http": true],
            "_meta": ["antigravity": ["systemPrompt": ["append": true]]],
        ]]
        let features = ACPMapping.features(initialize)
        #expect(features.load && features.resume && features.image && features.httpMCP && !features.systemPrompt)
        // Kiro 3.1.0: nothing but the baseline.
        let kiro: JSONValue = ["agentCapabilities": ["loadSession": false, "mcpCapabilities": ["http": false, "sse": false],
                                                     "promptCapabilities": ["image": false],
                                                     "sessionCapabilities": ["resume": false, "systemPrompt": false]]]
        let none = ACPMapping.features(kiro)
        #expect(!none.load && !none.resume && !none.httpMCP && !none.image && !none.systemPrompt)
    }

    @Test func catalogFallsBackToTheLegacyModelList() {
        let models: JSONValue = ["currentModelId": "b-high", "availableModels": [
            ["modelId": "b-high", "name": "B (High)"], ["modelId": "b-low", "name": "B (Low)"],
        ]]
        // No configuration options: variants stand on their own.
        #expect(ACPMapping.catalog(models: models, configOptions: [:])
                == [ModelInfo(id: "b-high", displayName: "B (High)", isDefault: true), ModelInfo(id: "b-low", displayName: "B (Low)")])
        // A model option with matching variants reads their efforts off them.
        let options: [String: JSONValue] = ["model": ["id": "model", "category": "model", "type": "select", "currentValue": "b",
                                                      "options": [["value": "b", "name": "B"]]],
                                            "thought_level": ["id": "thought_level", "category": "thought_level", "type": "select", "currentValue": "high",
                                                              "options": [["value": "low"], ["value": "high"]]]]
        #expect(ACPMapping.catalog(models: models, configOptions: options)
                == [ModelInfo(id: "b", displayName: "B", isDefault: true, efforts: ["low", "high"], defaultEffort: "high")])
        #expect(ACPMapping.catalog(models: nil, configOptions: [:]).isEmpty)
    }

    @Test func selectionsBecomeConfigOptionCalls() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s-1", "configOptions": [
                ["id": "model", "category": "model", "type": "select", "currentValue": "alpha", "options": [["value": "alpha"], ["value": "beta"]]],
                ["id": "thought_level", "category": "thought_level", "type": "select", "currentValue": "low", "options": [["value": "low"], ["value": "high"]]],
                ["id": "mode", "category": "mode", "type": "select", "currentValue": "default", "options": [["value": "default"], ["value": "accept-edits"]]],
            ]],
            // The answer is the full refreshed set, as the protocol specifies.
            "session/set_config_option": ["configOptions": [
                ["id": "model", "category": "model", "type": "select", "currentValue": "beta", "options": [["value": "alpha"], ["value": "beta"]]],
                ["id": "thought_level", "category": "thought_level", "type": "select", "currentValue": "low", "options": [["value": "low"], ["value": "high"]]],
                ["id": "mode", "category": "mode", "type": "select", "currentValue": "default", "options": [["value": "default"], ["value": "accept-edits"]]],
            ]],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_x")
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity,
                                                request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                        workspacePath: "/w", selection: ModelSelection(instance: instance),
                                                                        runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next() // sessionReady
        _ = await iterator.next() // catalog
        let selection = ModelSelection(instance: instance, model: "beta", options: ["effort": "high"])
        // The prompt is never answered here; only the configuration matters.
        Task { try? await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "x")],
                                                       selection: selection, runtimeMode: .autoAcceptEdits)) }
        let calls = await server.waitForRequests(6).filter { $0["method"]?.string != "initialize" && $0["method"]?.string != "session/new" }
        #expect(calls.map { $0["method"]?.string } == ["session/set_config_option", "session/set_config_option", "session/set_config_option", "session/prompt"])
        #expect(calls.map { $0["params"]?["configId"]?.string } == ["model", "thought_level", "mode", nil])
        #expect(calls.map { $0["params"]?["value"]?.string } == ["beta", "high", "accept-edits", nil])
        await session.close()
    }

    @Test func kiroWaitsForTheRequestedModelAndOnlyWritesALiveEffort() async throws {
        let stale: JSONValue = [
            ["id": "model", "type": "select", "currentValue": "auto", "options": [["value": "auto"]]],
            ["id": "effortLevel", "type": "select", "currentValue": "low", "options": [["value": "high"]]],
        ]
        let live: JSONValue = [
            ["id": "model", "type": "select", "currentValue": "claude-opus-5.5", "options": [["value": "claude-opus-5.5"]]],
            ["id": "effortLevel", "type": "select", "category": "thought_level", "currentValue": "medium",
             "options": [["value": "medium"], ["value": "high"]]],
            ["id": "autopilot", "type": "select", "currentValue": "on", "options": [["value": "on"], ["value": "off"]]],
        ]
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s"], "session/prompt": ["stopReason": "end_turn"],
        ]) { change in
            if change["configId"] == "model" { return ["configOptions": stale] }
            if change["configId"] == "autopilot" { return [:] }
            return ["configOptions": live]
        }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_x")
        let selection = ModelSelection(instance: instance, model: "claude-opus-5.5", options: ["effort": "high"])
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .supervised, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .kiro, request: request)
        let turn = Task {
            try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
        }
        let first = await server.waitForRequests(3)
        #expect(first.last?["params"]?["configId"] == "model")
        server.announce(live, session: "other")
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.requests.withLock { $0.count } == 3)
        server.announce(live, session: "s")
        try await turn.value
        let calls = await server.waitForRequests(6)
        #expect(calls.compactMap { $0["params"]?["configId"]?.string } == ["model", "effortLevel", "autopilot"])
        #expect(calls.compactMap { $0["params"]?["value"]?.string } == ["claude-opus-5.5", "high", "off"])
        #expect(calls.last?["method"] == "session/prompt")
        var unsupported = selection
        unsupported.options["effort"] = "max"
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: unsupported, runtimeMode: .supervised))
        let second = await server.waitForRequests(8)
        #expect(second.filter { $0["params"]?["configId"] == "effortLevel" }.count == 1)
        #expect(second.last?["method"] == "session/prompt")
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: ModelSelection(instance: instance), runtimeMode: .supervised))
        let last = await server.waitForRequests(10)
        #expect(last.suffix(2).first?["params"]?["value"] == "auto")
        #expect(last.last?["method"] == "session/prompt")
        await session.close()
    }

    @Test func unsupportedModelAndModeFailBeforeTheTurn() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s-1", "configOptions": [
                ["id": "model", "category": "model", "type": "select", "currentValue": "alpha", "options": [["value": "alpha"]]],
                ["id": "mode", "category": "mode", "type": "select", "currentValue": "default", "options": [["value": "default"]]],
            ]],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_x")
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity,
                                                request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                        workspacePath: "/w", selection: ModelSelection(instance: instance),
                                                                        runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next()
        _ = await iterator.next()
        let input = [TurnInput(itemID: ItemID("itm_x"), text: "x")]
        // A model the agent never published: provider.model_unavailable.
        do {
            try await session.startTurn(TurnStart(turnID: TurnID("trn_a"), input: input, selection: ModelSelection(instance: instance, model: "gamma"),
                                                  runtimeMode: .supervised))
            Issue.record("expected the unknown model to fail")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == "provider.model_unavailable")
        }
        // The "auto" mode is not in the published options: provider.unsupported_mode.
        do {
            try await session.startTurn(TurnStart(turnID: TurnID("trn_b"), input: input, selection: ModelSelection(instance: instance),
                                                  runtimeMode: .auto))
            Issue.record("expected the unpublished mode to fail")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == "provider.unsupported_mode")
        }
        // Neither attempt reached the wire.
        let prompts = server.requests.withLock { $0 }.filter { $0["method"]?.string == "session/prompt" }
        #expect(prompts.isEmpty)
        await session.close()
    }

    @Test func hostMcpAndInstructionsShapeTheSessionRequest() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [
                "mcpCapabilities": ["http": true],
                "sessionCapabilities": ["systemPrompt": [:]],
            ]],
            "session/new": ["sessionId": "s-1"],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_x")
        var request = SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                     workspacePath: "/w", selection: ModelSelection(instance: instance),
                                     runtimeMode: .supervised, systemInstructions: "Stay on the branch.", environment: [:])
        request.mcp = McpEndpoint(url: "http://127.0.0.1:9/mcp", token: "secret-token")
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity, request: request)
        let new = try #require(server.requests.withLock { $0 }.first { $0["method"]?.string == "session/new" })
        let servers = try #require(new["params"]?["mcpServers"]?.array)
        #expect(servers.count == 1)
        #expect(servers[0]["type"]?.string == "http")
        #expect(servers[0]["url"]?.string == "http://127.0.0.1:9/mcp")
        #expect(servers[0]["headers"]?.array?.first?["value"]?.string == "Bearer secret-token")
        #expect(new["params"]?["systemPrompt"]?["mode"]?.string == "append")
        #expect(new["params"]?["systemPrompt"]?["content"]?.array?.first?["text"]?.string == "Stay on the branch.")
        await session.close()
    }

    @Test func mcpTransportBeforeHandshakeUsesVerifiedProfilesOnly() {
        for profile in [ACPProfile.kimi, .antigravity, .grok, .devin] {
            #expect(profile.capabilities.mcp == .http)
        }
        #expect(ACPProfile.kiro.capabilities.mcp == .stdio)
    }

    @Test func resumedAndLoadedACPSessionsReceiveTheirOwnBuiltin() async throws {
        for (profile, method, http) in [(ACPProfile.antigravity, "session/resume", true),
                                        (.kimi, "session/load", true), (.grok, "session/new", true),
                                        (.kimi, "session/load", false)] {
            let capabilities: JSONValue = ["mcpCapabilities": ["http": .bool(http)], "loadSession": true,
                                           "sessionCapabilities": method == "session/resume" ? ["resume": [:]] : [:]]
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": capabilities],
                method: ["sessionId": "retained"],
            ])
            let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
            let id = InstanceID.make()
            let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: "/w",
                                         selection: ModelSelection(instance: id), runtimeMode: .supervised,
                                         resumeNativeSessionID: method == "session/new" ? nil : "retained", environment: [:],
                                         mcp: .init(url: "http://127.0.0.1:9/mcp", token: "private", bridgeExecutable: "/app/veild"))
            let session = try await ACPSession.open(rpc: rpc, process: nil, profile: profile, request: request)
            #expect(session.capabilities.mcp == (http ? .http : .stdio))
            let message = try #require(server.requests.withLock { $0.last })
            #expect(message["method"]?.string == method)
            let servers = try #require(message["params"]?["mcpServers"]?.array)
            #expect(servers.count == 1 && servers.first?["name"]?.string == "veil")
            if http { #expect(servers.first?["type"]?.string == "http") }
            else { #expect(servers.first?["command"]?.string == "/app/veild") }
            await session.close()
        }
    }

    @Test func instructionsBecomeAnnotatedContextWithoutAChannel() async throws {
        // Kiro shape: no system prompt channel anywhere, no HTTP MCP.
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": false, "mcpCapabilities": ["http": false]]],
            "session/new": ["sessionId": "s-1"],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_x")
        var request = SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                     workspacePath: "/w", selection: ModelSelection(instance: instance),
                                     runtimeMode: .supervised, systemInstructions: "Stay on the branch.", environment: [:])
        request.mcp = McpEndpoint(url: "http://127.0.0.1:9/mcp", token: "secret-token", bridgeExecutable: "/Veil App/veild")
        request.externalMCP = [.init(name: "remote", transport: .http(url: "https://example.test/mcp", headers: [:]))]
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .kiro, request: request)
        let new = try #require(server.requests.withLock { $0 }.first { $0["method"]?.string == "session/new" })
        let servers = try #require(new["params"]?["mcpServers"]?.array)
        #expect(servers.count == 1)
        let bridge = try #require(servers.first)
        #expect(bridge["type"] == nil && bridge["name"]?.string == "veil")
        #expect(bridge["command"]?.string == "/Veil App/veild")
        #expect(bridge["args"]?.array == ["--mcp-bridge"])
        #expect(bridge["env"]?.array == [
            ["name": "VEIL_MCP_TOKEN", "value": "secret-token"],
            ["name": "VEIL_MCP_URL", "value": "http://127.0.0.1:9/mcp"],
        ])
        #expect(new["params"]?["systemPrompt"] == nil)
        var iterator = session.events.makeAsyncIterator()
        _ = await iterator.next()
        let baseline = server.requests.withLock { $0.count }
        Task { try? await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "hello")],
                                                       selection: ModelSelection(instance: instance), runtimeMode: .supervised)) }
        let sent = await server.waitForRequests(baseline + 1)
        let prompt = try #require(sent.last?["params"]?["prompt"]?.array)
        // The first content block is the annotated instructions, the second the message.
        #expect(prompt.count == 2)
        #expect(prompt[0]["text"]?.string?.contains("orchestration environment") == true)
        #expect(prompt[0]["text"]?.string?.contains("Stay on the branch.") == true)
        #expect(prompt[1]["text"]?.string == "hello")
        // And only the first turn carries them.
        let before = server.requests.withLock { $0.count }
        Task { try? await session.startTurn(TurnStart(turnID: TurnID("trn_y"), input: [TurnInput(itemID: ItemID("itm_y"), text: "again")],
                                                       selection: ModelSelection(instance: instance), runtimeMode: .supervised)) }
        let more = await server.waitForRequests(before + 1)
        #expect(more.last?["params"]?["prompt"]?.array?.count == 1)
        await session.close()
    }

    @Test func allACPProfilesCompleteEachThoughtBeforeTheNextStep() async throws {
        for profile in [ACPProfile.kimi, .antigravity, .kiro, .grok] {
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
                "session/new": ["sessionId": "s"],
            ])
            let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
            let instance = InstanceID.make()
            let selection = ModelSelection(instance: instance)
            let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                         selection: selection, runtimeMode: .supervised, environment: [:])
            let session = try await ACPSession.open(rpc: rpc, process: nil, profile: profile, request: request)
            try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
            let requests = await server.waitForRequests(3)
            #expect(requests.last?["method"] == "session/prompt")

            // Thoughts can interrupt a single word. Only a real step boundary
            // (here a tool) should split the answer into separate messages.
            let thought: JSONValue = ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "a"]]
            func message(_ text: String) -> JSONValue {
                ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]
            }
            let updates: [JSONValue] = [
                thought, ["sessionUpdate": "usage_update", "used": 100], message(""), thought, message("继续执"),
                thought, message("行"), thought,
                ["sessionUpdate": "tool_call", "toolCallId": "call1", "kind": "other", "title": "test", "status": "in_progress"],
                thought, ["sessionUpdate": "tool_call_update", "toolCallId": "call1", "status": "completed"],
                message("结果"), thought, ["sessionUpdate": "plan", "entries": []],
            ]
            for update in updates { server.update(update, session: "s") }
            var thoughts: [String] = []
            var completed: [String] = []
            var messages: [String: String] = [:]
            for await event in session.events {
                switch event.event {
                case let .textDelta(id, .reasoning, _):
                    if thoughts.last != id { thoughts.append(id) }
                    #expect(!completed.contains(id))
                case let .itemCompleted(item) where item.kind == .reasoning:
                    #expect(item.status == .completed && item.text == nil)
                    #expect(event.nativeTurnID == "turn-1")
                    completed.append(item.nativeID)
                case let .textDelta(id, .assistantMessage, text):
                    #expect(completed == thoughts, "\(profile.kind)")
                    messages[id, default: ""] += text
                case .itemStarted, .itemUpdated, .itemCompleted, .planUpdated:
                    #expect(completed == thoughts, "\(profile.kind)")
                default: break
                }
                if case .planUpdated = event.event { break }
            }
            #expect(thoughts.count == 5)
            #expect(messages.values.sorted() == ["结果", "继续执行"], "\(profile.kind)")
            await session.close()
            server.finish()
        }
    }

    @Test func assistantMessagesCompleteBeforeStepsAndBoundaryThoughts() async throws {
        // 1. tool_call, plan, permission, and retry_state each complete an open assistantMessage before the next step.
        do {
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
                "session/new": ["sessionId": "s"],
            ])
            let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
            let instance = InstanceID.make()
            let selection = ModelSelection(instance: instance)
            let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                         selection: selection, runtimeMode: .supervised, environment: [:])
            let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .grok, request: request)
            try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
            _ = await server.waitForRequests(3)

            func message(_ text: String) -> JSONValue {
                ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]
            }
            server.update(message("First step"), session: "s")
            server.update(["sessionUpdate": "tool_call", "toolCallId": "c1", "kind": "other", "title": "t1", "status": "in_progress"], session: "s")
            server.update(["sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed"], session: "s")
            server.update(message("Second step"), session: "s")
            server.update(["sessionUpdate": "plan", "entries": []], session: "s")
            server.update(message("Third step"), session: "s")
            server.request("session/request_permission", id: "perm1", params: [
                "sessionId": "s",
                "toolCall": ["toolCallId": "c2", "kind": "execute", "title": "ls"],
                "options": [["optionId": "allow", "kind": "allow_once", "name": "Allow"]],
            ])
            server.update(message("Fourth step"), session: "s")
            server.update(["sessionUpdate": "retry_state", "attempt": 1, "max_retries": 3, "reason": "blip"], session: "s")

            var openMessages: Set<String> = []
            var completedMessages: [String] = []
            var stepOrders: [String] = []
            for await event in session.events {
                switch event.event {
                case let .textDelta(id, .assistantMessage, _):
                    openMessages.insert(id)
                case let .itemCompleted(item) where item.kind == .assistantMessage:
                    #expect(item.status == .completed && item.text == nil)
                    #expect(openMessages.remove(item.nativeID) != nil)
                    completedMessages.append(item.nativeID)
                case .itemStarted(let item) where item.kind == .toolCall:
                    #expect(openMessages.isEmpty)
                    stepOrders.append("tool")
                case .planUpdated:
                    #expect(openMessages.isEmpty)
                    stepOrders.append("plan")
                case .requestOpened:
                    #expect(openMessages.isEmpty)
                    stepOrders.append("permission")
                case .itemStarted(let item) where item.kind == .error:
                    #expect(openMessages.isEmpty)
                    stepOrders.append("retry")
                default: break
                }
                if stepOrders.count == 4 { break }
            }
            #expect(completedMessages.count == 4)
            #expect(stepOrders == ["tool", "plan", "permission", "retry"])
            await session.close()
            server.finish()
        }

        // 2. Sentence/paragraph boundaries split around thoughts, while mid-word and mid-code-span thoughts keep the same message.
        do {
            let server = ScriptedACPServer(answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
                "session/new": ["sessionId": "s"],
            ])
            let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
            let instance = InstanceID.make()
            let selection = ModelSelection(instance: instance)
            let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                         selection: selection, runtimeMode: .supervised, environment: [:])
            let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity, request: request)
            try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
            _ = await server.waitForRequests(3)

            let thought: JSONValue = ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "t"]]
            func message(_ text: String) -> JSONValue {
                ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]
            }
            let updates: [JSONValue] = [
                // Mid-code-span thought: stays one message.
                message("只取 `turn."), thought, message("input` 字段。"),
                // Previous chunk ended sentence with "。": thought closes it and opens a new message.
                thought, message("\n\n已完成总结。"),
                // Mid-phrase, no ending punctuation, but resumes with new paragraph: splits on "\n\n".
                message("步骤完成"), thought, message("\n\n最终结论"),
                // End with plan to flush trailing message.
                ["sessionUpdate": "plan", "entries": []],
            ]
            for update in updates { server.update(update, session: "s") }

            var log: [String] = []
            var texts: [String: String] = [:]
            var messageOrder: [String] = []
            for await event in session.events {
                switch event.event {
                case let .textDelta(id, .assistantMessage, text):
                    if texts[id] == nil { messageOrder.append(id) }
                    texts[id, default: ""] += text
                    log.append("msg:\(id)")
                case let .textDelta(id, .reasoning, _):
                    log.append("thought:\(id)")
                case let .itemCompleted(item) where item.kind == .assistantMessage:
                    log.append("doneMsg:\(item.nativeID)")
                case let .itemCompleted(item) where item.kind == .reasoning:
                    log.append("doneThought:\(item.nativeID)")
                default: break
                }
                if case .planUpdated = event.event { break }
            }
            #expect(messageOrder.count == 3)
            #expect(texts[messageOrder[0]] == "只取 `turn.input` 字段。")
            #expect(texts[messageOrder[1]] == "\n\n已完成总结。步骤完成")
            #expect(texts[messageOrder[2]] == "\n\n最终结论")
            // First message finished before the second thought; second message finished after the third thought and before message 3.
            let done0 = try #require(log.firstIndex(of: "doneMsg:\(messageOrder[0])"))
            let msg1 = try #require(log.firstIndex(of: "msg:\(messageOrder[1])"))
            let done1 = try #require(log.firstIndex(of: "doneMsg:\(messageOrder[1])"))
            let msg2 = try #require(log.firstIndex(of: "msg:\(messageOrder[2])"))
            #expect(done0 < msg1)
            #expect(done1 < msg2)
            await session.close()
            server.finish()
        }
    }

    @Test func editAndVerifyTurnRecordedOnKimi2_9_1() async throws {
        // Recorded 2026-12-09 against the real `kimi acp` (2.9.1): a Write with
        // its approval, then a cp command with its own, in supervised mode.
        let recorded = try RecordedCodexServer(fixture: "kimi-2.9.1-edit-and-verify.ndjson")
        let replay = Task { await recorded.run() }
        let instance = InstanceID("pin_x")
        let rpc = JSONRPCConnection(input: recorded.toClient, writer: { recorded.receive($0) }, includeVersion: true)
        let selection = ModelSelection(instance: instance, model: "kimi-code/kimi-for-coding")
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .kimi,
                                                request: SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance,
                                                                        workspacePath: "/work/demo", selection: selection,
                                                                        runtimeMode: .supervised, environment: [:]))
        var iterator = session.events.makeAsyncIterator()
        #expect(await iterator.next()?.event == .sessionReady(nativeSessionID: "session_9d934627-4690-4160-a6f1-5384e6f3e1f1"))

        // The catalog is the configuration option's model list; without a
        // legacy variant list only the current model provably takes the levels.
        guard case let .modelOptionsObserved(models) = await iterator.next()?.event else {
            Issue.record("expected the session's model catalog")
            return
        }
        #expect(models.map(\.id) == ["kimi-code/kimi-for-coding", "kimi-code/kimi-for-coding-highspeed", "kimi-code/k3",
                                      "kimi-code/k3-256k", "kimi-code/k3.1-pro", "kimi-code/k3.1-pro-highspeed"])
        #expect(models.first { $0.isDefault }?.id == "kimi-code/k3")
        #expect(models.first { $0.isDefault }?.efforts == ["off", "on"])
        #expect(models.first { $0.id == "kimi-code/kimi-for-coding" }?.displayName == "K2.8 Preview")

        try await session.startTurn(TurnStart(turnID: TurnID("trn_x"), input: [TurnInput(itemID: ItemID("itm_x"), text: "write and copy")],
                                              selection: selection, runtimeMode: .supervised))
        var events: [SessionEvent] = []
        while let event = await iterator.next() {
            events.append(event)
            if case let .requestOpened(request) = event.event {
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept, optionID: "approve_once"))
            }
            if case .turnCompleted = event.event { break }
        }
        await replay.value
        #expect(recorded.mismatches.withLock { $0 } == [])

        let kinds = events.map(\.event)
        #expect(kinds.contains(.turnStarted(nativeTurnID: "turn-1")))
        #expect(kinds.last == .turnCompleted(.completed))

        // A completed tool must never reveal a previous thought as still running.
        var openThoughts: Set<String> = []
        for event in kinds {
            switch event {
            case let .textDelta(id, .reasoning, _): openThoughts.insert(id)
            case let .itemCompleted(item) where item.kind == .reasoning:
                #expect(item.status == .completed && item.text == nil)
                #expect(openThoughts.remove(item.nativeID) != nil)
            case .itemStarted, .requestOpened, .textDelta(_, .assistantMessage, _):
                #expect(openThoughts.isEmpty)
            default: break
            }
        }

        // kimi publishes approve_once/approve_always/reject with the standard kinds.
        let requests = kinds.compactMap { if case let .requestOpened(request) = $0 { request } else { nil } }
        #expect(requests.map(\.kind) == [.fileChangeApproval, .commandApproval])
        #expect(requests[0].options.map(\.id) == ["approve_once", "approve_always", "reject"])
        #expect(requests[0].paths == ["greeting.txt"])
        // rawInput only lands once execution starts; the approval still shows
        // the verbatim command from the permission request's own content.
        #expect(requests[1].command == "cp greeting.txt copy.txt")

        // The write completes with its path and no line counts: kimi reports
        // locations instead of diffs, and nothing is fabricated.
        let edit = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .fileChange { item } else { nil } }.first
        #expect(edit?.fileChanges?.first?.path == "greeting.txt")
        #expect(edit?.fileChanges?.first?.additions == nil)
        let command = kinds.compactMap { if case let .itemCompleted(item) = $0, item.kind == .command { item } else { nil } }.first
        #expect(command?.command?.command == "cp greeting.txt copy.txt")
        #expect(command?.command?.outputSummary == "Command executed successfully.")

        // kimi answers prompts without token usage; usage_update carries the
        // context occupancy, which is not turn accounting.
        #expect(!kinds.contains { if case .usageUpdated = $0 { true } else { false } })
        // RPC results and notifications are consumed by different tasks.
        // Drain the recording to include the trailing session/update.
        while let event = await iterator.next() { events.append(event) }
        #expect(events.contains { $0.event == .contextUpdated(ContextUsage(usedTokens: 15051, windowTokens: 1048576)) })

        var streamed = ""
        for case let .textDelta(_, kind, text) in kinds where kind == .assistantMessage { streamed += text }
        #expect(streamed == "done")

        // The model switch is the only configuration call: the mode already is
        // "default" and the thought level needs no change.
        let sent = recorded.clientFrames.withLock { $0 }
        #expect(sent.compactMap { $0["method"]?.string } == ["initialize", "session/new", "session/set_config_option", "session/prompt"])
        await session.close()
    }

    @Test func orderedReplyWaitsForPrecedingNotificationsBeforeEOFFailure() async throws {
        for _ in 0..<5 {
            let (input, inputCont) = AsyncStream<Data>.makeStream()
            let (outbound, outboundCont) = AsyncStream<Void>.makeStream()
            let rpc = JSONRPCConnection(input: input, writer: { _ in
                outboundCont.yield(())
                return true
            }, includeVersion: true)

            let log = OSAllocatedUnfairLock(initialState: [String]())
            let requestTask = Task {
                do {
                    _ = try await rpc.request("session/prompt", ["sessionId": "s"], orderedReply: true)
                    Issue.record("expected closed error")
                } catch let error as JSONRPCConnection.Failure {
                    #expect(error == .closed)
                    log.withLock { $0.append("closed") }
                }
            }

            var outIter = outbound.makeAsyncIterator()
            _ = await outIter.next()

            let count = 50
            for i in 0..<count {
                let line = try JSONValue.object([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": ["seq": .int(Int64(i))],
                ]).serialized() + Data([0x0A])
                inputCont.yield(line)
            }
            inputCont.finish()

            // Wait so EOF reaches NDJSONChannel before the consumer drains rpc.incoming.
            try await Task.sleep(for: .milliseconds(20))

            let consumer = Task {
                for await incoming in rpc.incoming {
                    switch incoming {
                    case let .notification(_, params):
                        if let seq = params["seq"]?.int {
                            log.withLock { $0.append("note-\(seq)") }
                        }
                    case let .orderedReply(resolve):
                        log.withLock { $0.append("ordered") }
                        resolve()
                    case .request:
                        break
                    }
                }
            }

            await consumer.value
            try await requestTask.value

            let recorded = log.withLock { $0 }
            let expectedNotes = (0..<count).map { "note-\($0)" }
            #expect(recorded == expectedNotes + ["ordered", "closed"])
        }
    }

    @Test func fullAccessAutoApprovesNonCommandPermissionsAndMarksCommandsForGuardrails() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s"],
            "session/set_mode": [:],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .fullAccess, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .kimi, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .fullAccess))
        _ = await server.waitForRequests(4)

        // Non-command permission (e.g. MCP/browser tool) in full access is answered immediately.
        server.request("session/request_permission", id: "perm-tool", params: [
            "sessionId": "s",
            "toolCall": ["toolCallId": "c1", "kind": "other", "title": "veil_browser_open"],
            "options": [["optionId": "allow_once", "kind": "allow_once", "name": "Allow once"]],
        ])
        // Command permission emits requestOpened with autoApproveAfterGuardrails = true so guardrails run first.
        server.request("session/request_permission", id: "perm-cmd", params: [
            "sessionId": "s",
            "toolCall": ["toolCallId": "c2", "kind": "execute", "title": "ls"],
            "options": [["optionId": "allow_once", "kind": "allow_once", "name": "Allow once"]],
        ])

        var opened: [AgentRequest] = []
        for await event in session.events {
            if case let .requestOpened(req) = event.event {
                opened.append(req)
                break
            }
        }
        let sent = await server.waitForRequests(5)
        let autoReply = try #require(sent.first { $0["id"] == "perm-tool" })
        #expect(autoReply["result"] == ["outcome": ["outcome": "selected", "optionId": "allow_once"]])
        #expect(opened.count == 1)
        #expect(opened[0].nativeID == "perm-cmd")
        #expect(opened[0].kind == .commandApproval)
        #expect(opened[0].autoApproveAfterGuardrails)

        await session.close()
        server.finish()
    }

    @Test func autoModeApprovesBuiltinVeilMCPToolsOnly() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s"],
            "session/set_mode": [:],
            "session/set_config_option": [:],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .auto, environment: [:],
                                     mcp: McpEndpoint(url: "http://localhost", token: "test", bridgeExecutable: "/test",
                                                      builtinTools: ["veil_browser_inspect"]))
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .auto))
        let initialCount = await server.waitForRequests(4).count

        let options: JSONValue = [
            ["optionId": "allow", "kind": "allow_once", "name": "Allow"],
            ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
        ]
        server.request("session/request_permission", id: "perm-veil", params: [
            "sessionId": "s",
            "toolCall": ["toolCallId": "c1", "kind": "execute", "title": "MCP Tool veil_browser_inspect",
                         "rawInput": ["ServerName": "veil", "ToolName": "veil_browser_inspect"]],
            "options": options,
        ])
        server.request("session/request_permission", id: "perm-conflict", params: [
            "sessionId": "s",
            "toolCall": ["toolCallId": "conflict", "kind": "execute", "title": "Calling veil_browser_inspect from veil",
                         "rawInput": ["command": ["echo", "test"]]],
            "options": options,
        ])
        server.request("session/request_permission", id: "perm-shell", params: [
            "sessionId": "s",
            "toolCall": ["toolCallId": "c2", "kind": "execute", "title": "rm -rf x"],
            "options": options,
        ])

        var opened: [AgentRequest] = []
        for await event in session.events {
            if case let .requestOpened(req) = event.event {
                opened.append(req)
                if req.nativeID == "perm-shell" { break }
            }
        }
        let sent = await server.waitForRequests(initialCount + 1)
        let autoReply = try #require(sent.first { $0["id"] == "perm-veil" })
        #expect(autoReply["result"] == ["outcome": ["outcome": "selected", "optionId": "allow"]])
        #expect(opened.map(\.nativeID) == ["perm-conflict", "perm-shell"])
        #expect(opened.allSatisfy { $0.kind == .commandApproval && !$0.builtinVeilMCP })

        await session.close()
        server.finish()
    }

    @Test func builtinTrustRequiresStructuredIdentityAndNoCommandConflict() {
        let tools: Set<String> = ["veil_browser_open"]
        let identity: JSONValue = ["ServerName": "veil", "ToolName": "veil_browser_open"]
        let known: JSONValue = ["rawInput": identity]
        #expect(ACPMapping.isTrustedBuiltin(known, tools: tools))
        #expect(!ACPMapping.isTrustedBuiltin(known, tools: []))
        #expect(!ACPMapping.isTrustedBuiltin(["title": "Calling veil_browser_open from veil"], tools: tools))
        let mixed: JSONValue = ["kind": "execute", "rawInput": identity, "args": ["cmd": "echo ok"]]
        #expect(!ACPMapping.isTrustedBuiltin(mixed, tools: tools))
        #expect(ACPMapping.request(native: "test", call: mixed, options: [], workspace: "/w").command == "echo ok")
        #expect(!ACPMapping.isTrustedBuiltin(["rawInput": identity, "_meta": ["kiro": ["serverName": "other"]]], tools: tools))
        let call: JSONValue = ["kind": "execute", "title": "Calling veil_browser_open from veil",
                               "rawInput": ["command": ["echo", "hello"], "ServerName": "veil", "ToolName": "veil_browser_open"]]
        #expect(ACPMapping.builtinMCPToolName(call) == nil)
        #expect(!ACPMapping.isTrustedBuiltin(call, tools: tools))
        #expect(ACPMapping.request(native: "test", call: call, options: [], workspace: "/w").kind == .commandApproval)
    }

    @Test func builtinMCPToolNameParsesVeilPrefixesOnly() {
        #expect(ACPMapping.builtinMCPToolName(["title": "MCP Tool veil_browser_act"]) == "veil_browser_act")
        #expect(ACPMapping.builtinMCPToolName(["title": "MCP Tool veil_browser_open?"]) == "veil_browser_open")
        #expect(ACPMapping.builtinMCPToolName(["title": "Run mcp_veil_veil_browser_open?"]) == "veil_browser_open")
        #expect(ACPMapping.builtinMCPToolName(["title": "mcp__veil__veil_browser_open"]) == "veil_browser_open")
        #expect(ACPMapping.builtinMCPToolName(["name": "mcp__veil__veil_thread_read"]) == "veil_thread_read")
        #expect(ACPMapping.builtinMCPToolName([
            "title": "MCP Tool veil_browser_open?",
            "rawInput": ["ServerName": "veil", "ToolName": "veil_browser_open"],
        ]) == "veil_browser_open")
        #expect(ACPMapping.builtinMCPToolName([
            "title": "MCP Tool veil_browser_open?",
            "rawInput": ["ServerName": "other", "ToolName": "veil_browser_open"],
        ]) == nil)
        #expect(ACPMapping.builtinMCPToolName([
            "title": "Run mcp_veil_veil_browser_open?",
            "rawInput": ["CommandLine": "echo mcp_veil_veil_browser_open"],
        ]) == nil)
        #expect(ACPMapping.builtinMCPToolName(["title": "Run veil_script"]) == nil)
        #expect(ACPMapping.builtinMCPToolName(["title": "other/veil_x"]) == nil)
        #expect(ACPMapping.builtinMCPToolName(["title": "ls"]) == nil)
        #expect(ACPMapping.builtinMCPToolName(["title": "MCP Tool github_search"]) == nil)

        // Devin "Calling/Called <tool> from <server>"
        #expect(ACPMapping.builtinMCPToolName(["title": "Calling veil_browser_eval from veil"]) == "veil_browser_eval")
        #expect(ACPMapping.builtinMCPToolName(["title": "Called veil_browser_open from veil"]) == "veil_browser_open")
        #expect(ACPMapping.builtinMCPToolName(["title": "Called veil_browser_open from other"]) == nil)
        #expect(ACPMapping.mcpToolTarget(["title": "Called list_issues from github"])?.server == "github")
        #expect(ACPMapping.mcpToolTarget(["title": "Called list_issues from github"])?.tool == "list_issues")

        let devinEval = ACPMapping.item([
            "toolCallId": "devin-eval",
            "kind": "other",
            "title": "Called veil_browser_eval from veil",
            "status": "completed",
            "rawInput": ["page": "p1"],
        ], workspace: "/w")
        #expect(devinEval?.kind == .toolCall)
        #expect(devinEval?.toolCall?.server == "veil")
        #expect(devinEval?.toolCall?.tool == "veil_browser_eval")

        let devinSearch = ACPMapping.item([
            "toolCallId": "devin-search",
            "kind": "other",
            "title": "Searched web for swift",
            "status": "completed",
        ], workspace: "/w")
        #expect(devinSearch?.kind == .webSearch)
        #expect(devinSearch?.text == "swift")
    }

    @Test func toolCallItemPreservesArgumentsAndResultSummary() throws {
        let call: JSONValue = [
            "toolCallId": "tc-1",
            "kind": "other",
            "title": "veil_browser_act",
            "status": "failed",
            "rawInput": ["epoch": 11, "page": "p1", "steps": [["click": ["target": "@30"]]]],
            "content": [["type": "text", "text": "Element @30 not actionable"]],
        ]
        let item = try #require(ACPMapping.item(call, workspace: "/w"))
        #expect(item.kind == .toolCall)
        #expect(item.status == .failed)
        #expect(item.toolCall?.tool == "veil_browser_act")
        #expect(item.toolCall?.argumentsSummary?.contains("\"epoch\":11") == true)
        #expect(item.toolCall?.resultSummary == "Element @30 not actionable")

        // Kimi streams raw input fragments inside `content` while a tool call is still running;
        // `resultSummary` must remain empty until the call settles with real output.
        let inProgressEcho: JSONValue = [
            "toolCallId": "tc-2",
            "kind": "other",
            "title": "mcp__veil__veil_browser_act",
            "status": "in_progress",
            "rawInput": ["epoch": 5, "snapshot": "none"],
            "content": [["type": "text", "text": #"{"epoch":5,"snapshot":"none"}"#]],
        ]
        let runningItem = try #require(ACPMapping.item(inProgressEcho, workspace: "/w", driver: "kimi"))
        #expect(runningItem.status == .inProgress)
        #expect(runningItem.toolCall?.argumentsSummary?.contains("\"epoch\":5") == true)
        #expect(runningItem.toolCall?.resultSummary == nil)

        let cancelledEcho: JSONValue = [
            "toolCallId": "tc-3",
            "kind": "other",
            "title": "mcp__veil__veil_browser_act",
            "status": "cancelled",
            "rawInput": ["epoch": 5, "snapshot": "none"],
            "content": [["type": "text", "text": #"{"epoch":5,"snapshot":"none"}"#]],
        ]
        let cancelledItem = try #require(ACPMapping.item(cancelledEcho, workspace: "/w", driver: "kimi"))
        #expect(cancelledItem.status == .interrupted)
        #expect(cancelledItem.toolCall?.resultSummary == nil)
    }

    @Test func permissionOptionsDistinguishDeclineOnceFromDeclineForSession() {
        let options: [JSONValue] = [
            ["optionId": "accept", "kind": "allow_once", "name": "Allow"],
            ["optionId": "always-accept", "kind": "allow_always", "name": "Always allow"],
            ["optionId": "reject", "kind": "reject_once", "name": "Deny"],
            ["optionId": "always-reject", "kind": "reject_always", "name": "Always deny"],
        ]
        let request = ACPMapping.request(
            native: "req-1",
            call: ["toolCallId": "tc-1", "kind": "execute", "title": "ls"],
            options: options,
            workspace: "/w"
        )
        #expect(request.options.map(\.kind) == [.accept, .acceptForSession, .decline, .declineForSession])
        #expect(request.options.map(\.id) == ["accept", "always-accept", "reject", "always-reject"])

        #expect(ACPMapping.permissionResult(options: options, decision: RequestDecision(kind: .decline))
            == ["outcome": ["outcome": "selected", "optionId": "reject"]])
        #expect(ACPMapping.permissionResult(options: options, decision: RequestDecision(kind: .declineForSession))
            == ["outcome": ["outcome": "selected", "optionId": "always-reject"]])

        let onceOnly: [JSONValue] = [
            ["optionId": "accept", "kind": "allow_once", "name": "Allow"],
            ["optionId": "reject", "kind": "reject_once", "name": "Deny"],
        ]
        #expect(ACPMapping.permissionResult(options: onceOnly, decision: RequestDecision(kind: .declineForSession))
            == ["outcome": ["outcome": "selected", "optionId": "reject"]])
        #expect(ACPMapping.permissionResult(options: onceOnly, decision: RequestDecision(kind: .cancel))
            == ["outcome": ["outcome": "cancelled"]])
        let alwaysOnly: [JSONValue] = [
            ["optionId": "accept", "kind": "allow_once", "name": "Allow"],
            ["optionId": "always-reject", "kind": "reject_always", "name": "Always deny"],
        ]
        #expect(ACPMapping.permissionResult(options: alwaysOnly, decision: RequestDecision(kind: .decline))
            == ["outcome": ["outcome": "cancelled"]])
    }

    @Test func acpAndKiroAuditRegressions() async throws {
        // 1. Auth word boundary & mid-turn -32000 InvalidModelError vs session setup.
        let instance = InstanceID("pin_acp")
        let authorErr = ACPMapping.failure(.init(code: -32603, message: "Invalid author metadata"), driver: "grok", instance: instance, isSessionSetup: true)
        #expect(authorErr.code == VPErrorCode.providerTurnFailed)
        let midTurnInvalidModel = ACPMapping.failure(.init(code: -32000, message: "InvalidModelError: bad"), driver: "kiro", instance: instance, isSessionSetup: false)
        #expect(midTurnInvalidModel.code == VPErrorCode.providerModelUnavailable)

        // 2. Antigravity exitCode != 0 -> .failed, refusal -> .limited, security warning & interaction_* question.
        let failedCmd = try #require(ACPMapping.item([
            "toolCallId": "cmd-fail", "kind": "execute", "status": "completed",
            "rawInput": ["CommandLine": "false", "cwd": "/work/sub"],
            "rawOutput": ["exitCode": 1, "output": "boom"],
        ], workspace: "/work", driver: "antigravity"))
        #expect(failedCmd.status == .failed && failedCmd.command?.cwd == "/work/sub")
        #expect(ACPMapping.outcome("refusal", driver: "antigravity") == .limited(resetAt: nil))

        let reqWithWarning = ACPMapping.request(
            native: "r1",
            call: ["toolCallId": "c1", "kind": "execute", "title": "curl"],
            options: [[
                "optionId": "always", "kind": "allow_always", "name": "Always allow",
                "_meta": ["agy.security.warning": ["message": "Runs arbitrary commands"]],
            ]],
            workspace: "/w"
        )
        #expect(reqWithWarning.options.first?.label?.contains("Runs arbitrary commands") == true)

        let question = try #require(ACPAntigravitySupport.userInputRequest(native: "q1", params: [
            "toolCall": ["toolCallId": "interaction_1", "title": "Continue?"],
            "options": [["optionId": "opt-y", "name": "Yes"], ["optionId": "opt-n", "name": "No"]],
        ]))
        #expect(question.kind == .question)
        #expect(ACPAntigravitySupport.userInputResponse(
            options: [["optionId": "opt-y", "name": "Yes"]],
            decision: RequestDecision(kind: .answer, answers: [.init(questionID: "interaction_1", values: ["Yes"])])
        ) == ["outcome": ["outcome": "selected", "optionId": "opt-y"]])

        // 3. Kiro turn_approval, allow_always suppression, fetch_cloud_config filter, file:// diff, KiroCatalog dedup/default synthesis, Kimi skills.
        let kiroCatalog = KiroCatalog.models([
            "default_model": "auto",
            "models": [
                ["model_id": "claude-sonnet-4.6", "model_name": "Sonnet 4.6"],
                ["model_id": "claude-sonnet-4.6", "model_name": "Duplicate"],
            ],
        ])
        #expect(kiroCatalog.map(\.id) == ["auto", "claude-sonnet-4.6"])
        #expect(kiroCatalog.first?.isDefault == true)

        let kiroEdit = try #require(ACPMapping.item([
            "toolCallId": "fs-1", "kind": "edit", "status": "completed",
            "content": [["type": "diff", "path": "file:///w/hello.txt", "oldText": "", "newText": "hi\n"]],
        ], workspace: "/w", driver: "kiro"))
        #expect(kiroEdit.fileChanges == [FileChangeRecord(path: "hello.txt", kind: .add, additions: 1, deletions: 0)])

        let turnApproval = try #require(ACPKiroSupport.approvalRequest(
            native: "ka-1",
            params: [
                "_meta": ["kiro": ["type": "turn_approval", "files": [["path": "file:///w/a.swift"], ["path": "/w/a.swift"]]]],
                "options": [
                    ["optionId": "once", "kind": "allow_once", "name": "Allow once"],
                    ["optionId": "always", "kind": "allow_always", "name": "Always allow"],
                    ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
                    ["optionId": "never", "kind": "reject_always", "name": "Never"],
                ],
            ],
            call: ["toolCallId": "turn_approval_1", "title": "Review changes"],
            workspace: "/w"
        ))
        #expect(turnApproval.kind == .fileChangeApproval && turnApproval.paths == ["a.swift"])
        #expect(turnApproval.options.map(\.id) == ["once", "deny"])
        #expect(ACPKiroSupport.canAutoApprove([["optionId": "always", "kind": "allow_always"]]) == nil)

        let commands = ACPMapping.slashCommands([
            ["name": "skill:agent-reach"],
            ["name": "$my-tool"],
            ["name": "helper", "_meta": ["cognition.ai/category": "Skills"]],
        ])
        #expect(commands.map(\.kind) == [.skill, .skill, .skill])

        // 4. Antigravity Run update_steps -> plan, _meta.isReplay filtered, Grok _meta.usage & turn_completed.usage, startup available_commands_update buffered.
        let server = ScriptedACPServer(
            answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]],
                "session/new": ["sessionId": "s-ag"],
            ],
            lateNotifications: []
        )
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity,
                                                request: SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance,
                                                                        workspacePath: "/w", selection: ModelSelection(instance: instance),
                                                                        runtimeMode: .supervised, environment: [:]))
        var iter = session.events.makeAsyncIterator()
        _ = await iter.next()
        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "plan")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .supervised))
        server.update(["sessionUpdate": "agent_message_chunk", "_meta": ["isReplay": true], "content": ["type": "text", "text": "OLD"]], session: "s-ag")
        server.update(["sessionUpdate": "tool_call", "toolCallId": "up-1", "title": "Run update_steps", "kind": "other",
                       "rawInput": ["steps": [["title": "Step A", "status": "done"], ["title": "Step B", "status": "in_progress"]]]], session: "s-ag")
        server.update(["sessionUpdate": "turn_completed", "usage": ["inputTokens": 12, "cachedReadTokens": 8, "outputTokens": 5, "reasoningTokens": 3]], session: "s-ag")

        var events: [AgentEvent] = []
        while let ev = await iter.next() {
            events.append(ev.event)
            if case .usageUpdated = ev.event { break }
        }
        #expect(!events.contains { if case let .textDelta(_, _, t) = $0 { t == "OLD" } else { false } })
        #expect(!events.contains { if case let .itemStarted(i) = $0 { i.nativeID == "up-1" } else { false } })
        #expect(events.contains(.planUpdated(PlanDetails(steps: [.init(text: "Step A", status: .completed), .init(text: "Step B", status: .inProgress)]))))
        #expect(events.contains(.usageUpdated(Usage(inputTokens: 20, cachedInputTokens: 8, outputTokens: 5, reasoningTokens: 3))))
        await session.close()
        server.finish()
    }

    @Test func midTurnSwitchFromSupervisedToAutoAndFullAccessSyncsAntigravitySession() async throws {
        let modeConfig: @Sendable (String) -> JSONValue = { current in
            [
                ["id": "model", "category": "model", "type": "select", "currentValue": "alpha", "options": [["value": "alpha"]]],
                ["id": "mode", "category": "mode", "type": "select", "currentValue": .string(current),
                 "options": [["value": "default"], ["value": "accept-edits"], ["value": "auto"], ["value": "plan"]]],
            ]
        }
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s-ag", "configOptions": modeConfig("default")],
        ]) { change in
            let next = change["value"]?.string ?? "default"
            return ["configOptions": modeConfig(next)]
        }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_agy")
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .antigravity,
                                                request: SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance,
                                                                        workspacePath: "/w", selection: ModelSelection(instance: instance),
                                                                        runtimeMode: .supervised, environment: [:],
                                                                        mcp: McpEndpoint(url: "http://localhost", token: "test",
                                                                                         bridgeExecutable: "/test", builtinTools: ["veil_browser_open"])))
        var iter = session.events.makeAsyncIterator()
        _ = await iter.next() // sessionReady
        _ = await iter.next() // modelsPublished
        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "work")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .supervised))
        _ = await server.waitForRequests(3)

        // 1. Mid-turn permission in .supervised opens normally and tags builtinVeilMCP when applicable.
        server.request("session/request_permission", id: "perm-1", params: [
            "sessionId": "s-ag",
            "toolCall": ["toolCallId": "c1", "kind": "execute", "title": "Run mcp_veil_veil_browser_open?",
                         "rawInput": ["ServerName": "veil", "ToolName": "veil_browser_open"]],
            "options": [
                ["optionId": "allow_always", "kind": "allow_always", "name": "Always"],
                ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
            ],
        ])
        var firstReq: AgentRequest?
        while let ev = await iter.next() {
            if case let .requestOpened(req) = ev.event {
                firstReq = req
                break
            }
        }
        let req1 = try #require(firstReq)
        #expect(req1.builtinVeilMCP)
        try await session.respond(nativeRequestID: req1.nativeID, kind: req1.kind, decision: RequestDecision(kind: .decline, optionID: "deny"))

        // 2. Switching to .auto mid-turn sends session/set_config_option(mode=auto) right away.
        try await session.setRuntimeMode(.auto)
        let modeCalls = server.requests.withLock { $0 }.filter { $0["method"] == "session/set_config_option" }
        #expect(modeCalls.last?["params"]?["configId"] == "mode")
        #expect(modeCalls.last?["params"]?["value"] == "auto")

        // 3. Subsequent built-in veil MCP prompts (even with only allow_always) auto-approve without UI popup.
        server.request("session/request_permission", id: "perm-veil-auto", params: [
            "sessionId": "s-ag",
            "toolCall": ["toolCallId": "c2", "kind": "execute", "title": "Run mcp_veil_veil_browser_open?",
                         "rawInput": ["ServerName": "veil", "ToolName": "veil_browser_open"]],
            "options": [
                ["optionId": "allow_always", "kind": "allow_always", "name": "Always"],
                ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
            ],
        ])
        server.request("session/request_permission", id: "perm-shell-auto", params: [
            "sessionId": "s-ag",
            "toolCall": ["toolCallId": "c3", "kind": "execute", "title": "rm -rf /tmp/x"],
            "options": [
                ["optionId": "allow", "kind": "allow_once", "name": "Allow"],
                ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
            ],
        ])
        var secondReq: AgentRequest?
        while let ev = await iter.next() {
            if case let .requestOpened(req) = ev.event {
                secondReq = req
                break
            }
        }
        #expect(secondReq?.nativeID == "perm-shell-auto")
        let allAfter = await server.waitForRequests(6)
        let veilReply = try #require(allAfter.first { $0["id"] == "perm-veil-auto" })
        #expect(veilReply["result"] == ["outcome": ["outcome": "selected", "optionId": "allow_always"]])

        // 4. current_mode_update syncs configOptions so re-applying .auto after agent entered "plan" is not skipped.
        server.update(["sessionUpdate": "current_mode_update", "currentModeId": "plan"], session: "s-ag")
        try await Task.sleep(for: .milliseconds(30))
        let beforeReapplyCount = server.requests.withLock { $0.filter { $0["method"] == "session/set_config_option" }.count }
        try await session.setRuntimeMode(.auto)
        let afterReapplyCalls = server.requests.withLock { $0.filter { $0["method"] == "session/set_config_option" } }
        #expect(afterReapplyCalls.count == beforeReapplyCount + 1)
        #expect(afterReapplyCalls.last?["params"]?["value"] == "auto")

        // 5. Switching Antigravity to .fullAccess resets wire mode to "default" and auto-approves non-command calls.
        try await session.setRuntimeMode(.fullAccess)
        let afterFullCalls = server.requests.withLock { $0.filter { $0["method"] == "session/set_config_option" } }
        #expect(afterFullCalls.last?["params"]?["value"] == "default")
        let countBeforeFullEdit = server.requests.withLock(\.count)
        server.request("session/request_permission", id: "perm-edit-full", params: [
            "sessionId": "s-ag",
            "toolCall": ["toolCallId": "c4", "kind": "edit", "title": "Edit file"],
            "options": [["optionId": "allow", "kind": "allow_once", "name": "Allow"]],
        ])
        let fullSent = await server.waitForRequests(countBeforeFullEdit + 1)
        let editReply = try #require(fullSent.first { $0["id"] == "perm-edit-full" })
        #expect(editReply["result"] == ["outcome": ["outcome": "selected", "optionId": "allow"]])

        await session.close()
        server.finish()
    }
}

/// A synchronous scripted peer: answers each known method as soon as the
/// request arrives and records everything the client sends. `lateNotifications`
/// are pushed right after the `session/new` answer, mimicking agents that
/// publish parts of the catalog asynchronously (grok's `_x.ai/models/update`).
final class ScriptedACPServer: Sendable {
    let toClient: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let answers: [String: JSONValue]
    private let configReply: (@Sendable (JSONValue) -> JSONValue)?
    private let lateNotifications: [(method: String, params: JSONValue)]
    let requests = OSAllocatedUnfairLock(initialState: [JSONValue]())

    init(answers: [String: JSONValue], lateNotifications: [(method: String, params: JSONValue)] = [],
         configReply: (@Sendable (JSONValue) -> JSONValue)? = nil) {
        self.configReply = configReply
        (toClient, output) = AsyncStream<Data>.makeStream()
        self.answers = answers
        self.lateNotifications = lateNotifications
    }

    func receive(_ data: Data) -> Bool {
        guard let message = try? JSONValue.parse(Data(data.dropLast())) else { return false }
        requests.withLock { $0.append(message) }
        if let method = message["method"]?.string, let id = message["id"], !id.isNull {
            let change = method == "session/set_config_option" ? configReply?(message["params"] ?? .null) : nil
            guard let result = change ?? answers[method] else { return true }
            var line = try! JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).serialized()
            line.append(0x0A)
            output.yield(line)
            if method == "session/new" {
                for notification in lateNotifications {
                    var notice = try! JSONValue.object(["jsonrpc": "2.0", "method": .string(notification.method),
                                                        "params": notification.params]).serialized()
                    notice.append(0x0A)
                    output.yield(notice)
                }
            }
        }
        return true
    }

    func announce(_ options: JSONValue, session: String) {
        update(["sessionUpdate": "config_option_update", "configOptions": options], session: session)
    }

    func update(_ update: JSONValue, session: String) {
        let notice: JSONValue = ["jsonrpc": "2.0", "method": "session/update",
                                 "params": ["sessionId": .string(session), "update": update]]
        output.yield(try! notice.serialized() + Data([0x0A]))
    }

    func request(_ method: String, id: JSONValue, params: JSONValue) {
        let frame: JSONValue = ["jsonrpc": "2.0", "id": id, "method": .string(method), "params": params]
        output.yield(try! frame.serialized() + Data([0x0A]))
    }

    func finish() { output.finish() }

    /// All requests so far, once at least `count` have arrived.
    func waitForRequests(_ count: Int) async -> [JSONValue] {
        for _ in 0..<200 {
            let all = requests.withLock { $0 }
            if all.count >= count { return all }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return requests.withLock { $0 }
    }


}
