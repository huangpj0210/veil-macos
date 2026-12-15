import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct ACPAuditRegressionTests {
    /// The complete assistant text seen on agy 1.5.28, including the surrounding
    /// newlines. The ACP frames below are synthetic so we can vary the chunking.
    private static let licenseWarning = "\n⚠ You do not have a valid license of this product. "
        + "Please contact your administrator to request a license. If you are not an enterprise user "
        + "and believe you are receiving this message as an error, please try using the latest version "
        + "and logging in again. (#3501)\n"

    private func replayReply(_ chunks: [String], profile: ACPProfile = .antigravity,
                             result: JSONValue = ["stopReason": "end_turn"]) async throws -> [AgentEvent] {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s"],
            "session/prompt": result,
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { data in
            if let request = try? JSONValue.parse(Data(data.dropLast())), request["method"] == "session/prompt" {
                for text in chunks {
                    server.update(["sessionUpdate": "agent_message_chunk",
                                   "content": ["type": "text", "text": .string(text)]], session: "s")
                }
            }
            return server.receive(data)
        }, includeVersion: true)
        let selection = ModelSelection(instance: .make())
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: selection.instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .supervised, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: profile, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "hi")],
                                              selection: selection, runtimeMode: .supervised))
        var events: [AgentEvent] = []
        for await event in session.events {
            events.append(event.event)
            if case .turnCompleted = event.event { break }
        }
        await session.close()
        server.finish()
        return events
    }

    @Test func antigravityStandaloneLicenseWarningFailsTheTurnWithoutAnAssistantReply() async throws {
        let text = Self.licenseWarning
        let failure = DomainError(VPErrorCode.providerTurnFailed,
                                  ["driver": "antigravity", "message": text.trimmingCharacters(in: .whitespacesAndNewlines)])
        for chunks in [[text], [String(text.prefix(10)), String(text.dropFirst(10))]] {
            let events = try await replayReply(chunks)
            #expect(events.last == .turnCompleted(.failed(failure)))
            #expect(!events.contains { if case .textDelta = $0 { true } else { false } })
            let errors = events.compactMap { if case let .itemCompleted(item) = $0, item.kind == .error { item } else { nil } }
            #expect(errors.count == 1)
            #expect(errors.first?.error == failure)
            #expect(errors.first?.status == .failed)
        }
    }

    @Test func antigravityDiagnosticDoesNotReclassifyNormalTextOrOverrideCancellation() async throws {
        let text = Self.licenseWarning
        let cases: [([String], ACPProfile, JSONValue, TurnOutcome)] = [
            (["Example:", text], .antigravity, ["stopReason": "end_turn"], .completed),
            ([text, "More context"], .antigravity, ["stopReason": "end_turn"], .completed),
            (["\n⚠ You do not"], .antigravity, ["stopReason": "end_turn"], .completed),
            ([text], .antigravity, ["stopReason": "end_turn", "usage": ["outputTokens": 64]], .completed),
            ([text], .antigravity, ["stopReason": "cancelled"], .interrupted),
            ([text], .kimi, ["stopReason": "end_turn"], .completed),
        ]
        for (chunks, profile, result, expected) in cases {
            let events = try await replayReply(chunks, profile: profile, result: result)
            let reply = events.compactMap { if case let .textDelta(_, .assistantMessage, part) = $0 { part } else { nil } }.joined()
            #expect(reply == chunks.joined())
            #expect(events.last == .turnCompleted(expected))
        }
    }

    @Test(arguments: [false, true])
    func kimiRequiresConfirmedSupervisedModeAfterModelSwitch(confirmed: Bool) async throws {
        @Sendable func options(_ model: String, _ mode: String) -> JSONValue {
            [
                ["id": "model", "type": "select", "currentValue": .string(model), "options": [["value": "old"], ["value": "new"]]],
                ["id": "mode", "type": "select", "currentValue": .string(mode), "options": [["value": "default"], ["value": "yolo"]]],
            ]
        }
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s-kimi", "configOptions": options("old", "default")],
            "session/prompt": ["stopReason": "end_turn"],
        ]) { change in
            let supervised = change["configId"] == "mode" && confirmed
            return ["configOptions": options("new", supervised ? "default" : "yolo")]
        }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_kimi")
        let selection = ModelSelection(instance: instance, model: "new")
        let session = try await ACPSession.open(
            rpc: rpc, process: nil, profile: .kimi,
            request: SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                    selection: selection, runtimeMode: .supervised, environment: [:])
        )
        let turn = TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: "hi")],
                             selection: selection, runtimeMode: .supervised)
        if confirmed {
            try await session.startTurn(turn)
        } else {
            await #expect(throws: ProviderFailure(VPErrorCode.providerUnsupportedMode, ["driver": "kimi", "mode": "default"])) {
                try await session.startTurn(turn)
            }
        }
        let calls = server.requests.withLock { $0 }
        #expect(calls.compactMap { $0["params"]?["configId"]?.string } == ["model", "mode"])
        #expect(calls.compactMap { $0["params"]?["value"]?.string } == ["new", "default"])
        #expect(calls.contains { $0["method"] == "session/prompt" } == confirmed)
        await session.close()
        server.finish()
    }

    @Test func postPromptSpontaneousUpdatesAreDroppedWhileTrailingUsageStillLands() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s-kimi"],
            "session/prompt": ["stopReason": "end_turn"],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_kimi")
        let selection = ModelSelection(instance: instance)
        let session = try await ACPSession.open(
            rpc: rpc,
            process: nil,
            profile: .kimi,
            request: SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                    selection: selection, runtimeMode: .supervised, environment: [:])
        )
        var iter = session.events.makeAsyncIterator()
        _ = await iter.next() // sessionReady

        try await session.startTurn(TurnStart(turnID: TurnID("trn_1"), input: [TurnInput(itemID: .make(), text: "hi")],
                                              selection: selection, runtimeMode: .supervised))
        var firstTurnEvents: [SessionEvent] = []
        while let ev = await iter.next() {
            firstTurnEvents.append(ev)
            if case .turnCompleted = ev.event { break }
        }
        #expect(firstTurnEvents.last?.event == .turnCompleted(.completed))

        // Post-turn spontaneous content/tool/permission traffic must be dropped/cancelled,
        // while trailing usage_update still emits contextUpdated tagged with turn-1.
        server.update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "background wakeup"]], session: "s-kimi")
        server.update(["sessionUpdate": "tool_call", "toolCallId": "late-1", "kind": "execute", "title": "sleep 1",
                       "rawInput": ["command": "sleep 1"]], session: "s-kimi")
        server.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "late reply"]], session: "s-kimi")
        server.request("session/request_permission", id: "late-perm", params: [
            "sessionId": "s-kimi",
            "toolCall": ["toolCallId": "late-2", "kind": "execute", "title": "rm -rf x"],
            "options": [["optionId": "allow", "kind": "allow_once", "name": "Allow"]],
        ])
        server.update(["sessionUpdate": "usage_update", "used": 2048, "size": 131_072], session: "s-kimi")

        let trailing = try #require(await iter.next())
        #expect(trailing.event == .contextUpdated(ContextUsage(usedTokens: 2048, windowTokens: 131_072)))
        #expect(trailing.nativeTurnID == "turn-1")

        let allSent = await server.waitForRequests(4)
        let cancelledPerm = try #require(allSent.first { $0["id"] == "late-perm" })
        #expect(cancelledPerm["result"] == ["outcome": ["outcome": "cancelled"]])

        await session.close()
        server.finish()
    }

    @Test func acpMappingClassifiesMCPExecuteToolsFiltersKimiRawJSONAndMapsWebSearch() throws {
        // 1. Antigravity MCP tool reported under kind="execute" becomes ItemKind.toolCall (not .command).
        let agyMCP: JSONValue = [
            "toolCallId": "agy-1",
            "kind": "execute",
            "title": "MCP Tool veil_browser_open",
            "status": "completed",
            "rawInput": ["url": "https://example.com"],
            "content": [["type": "text", "text": #"{"ok":true,"page":"p1"}"#]],
        ]
        let agyItem = try #require(ACPMapping.item(agyMCP, workspace: "/w", driver: "antigravity"))
        #expect(agyItem.kind == .toolCall)
        #expect(agyItem.toolCall?.server == "veil")
        #expect(agyItem.toolCall?.tool == "veil_browser_open")
        let agyReq = ACPMapping.request(
            native: "req-agy",
            call: agyMCP,
            options: [["optionId": "allow", "kind": "allow_once", "name": "Allow"]],
            workspace: "/w"
        )
        #expect(agyReq.kind == .permissionApproval)

        // 2. Kiro @veil/veil_window_run prefix is recognized as builtin Veil MCP tool.
        let kiroVeil: JSONValue = [
            "toolCallId": "kiro-1",
            "kind": "other",
            "title": "@veil/veil_window_run",
            "status": "completed",
            "rawInput": ["seconds": 5],
        ]
        #expect(ACPMapping.builtinMCPToolName(kiroVeil) == "veil_window_run")
        let kiroItem = try #require(ACPMapping.item(kiroVeil, workspace: "/w", driver: "kiro"))
        #expect(kiroItem.kind == .toolCall)
        #expect(kiroItem.toolCall?.server == "veil")
        #expect(kiroItem.toolCall?.tool == "veil_window_run")

        // 3. Kimi in-progress command streaming raw input JSON in `content` never leaks into outputSummary.
        let kimiRunningCmd: JSONValue = [
            "toolCallId": "kimi-cmd-1",
            "kind": "execute",
            "title": "Shell",
            "status": "in_progress",
            "rawInput": ["command": "make test", "timeout": 300],
            "content": [["type": "text", "text": #"{"command":"make test","timeout":300}"#]],
        ]
        let runningCmdItem = try #require(ACPMapping.item(kimiRunningCmd, workspace: "/w", driver: "kimi"))
        #expect(runningCmdItem.kind == .command)
        #expect(runningCmdItem.command?.command == "make test")
        #expect(runningCmdItem.command?.outputSummary == nil)

        var kimiDoneCmd = kimiRunningCmd.object!
        kimiDoneCmd["status"] = "completed"
        kimiDoneCmd["content"] = [["type": "text", "text": "All tests passed"]]
        let doneCmdItem = try #require(ACPMapping.item(.object(kimiDoneCmd), workspace: "/w", driver: "kimi"))
        #expect(doneCmdItem.command?.outputSummary == "All tests passed")

        // 4. web_search maps to .webSearch with query text, and uppercase "Path" maps in file changes.
        let searchItem = try #require(ACPMapping.item([
            "toolCallId": "ws-1", "kind": "other", "title": "web_search", "status": "completed",
            "rawInput": ["query": "swift 6 actors"],
        ], workspace: "/w", driver: "kiro"))
        #expect(searchItem.kind == .webSearch)
        #expect(searchItem.text == "swift 6 actors")

        let agyEdit = try #require(ACPMapping.item([
            "toolCallId": "ed-1", "kind": "edit", "title": "Edit", "status": "completed",
            "rawInput": ["Path": "/w/Sources/App.swift"],
        ], workspace: "/w", driver: "antigravity"))
        #expect(agyEdit.fileChanges == [FileChangeRecord(path: "Sources/App.swift", kind: .modify)])
    }
}

extension ACPAuditRegressionTests {
    @Test func readApprovalOnlyCarriesTypedScope() throws {
        let id = ThreadID.make().rawValue
        let call: JSONValue = ["title":"MCP Tool veil_thread_read", "rawInput":[
            "ServerName":"veil", "ToolName":"veil_thread_read",
            "Arguments":["thread_id":.string(id), "limit":3, "query":"PRIVATE_FILTER"]]]
        let request = ACPMapping.request(native: "r", call: call, options: [], workspace: "/w")
        let scope = try #require(request.threadReadScope)
        #expect(scope.target?.rawValue == id && scope.limit == 3 && scope.queryHidden && !scope.incomplete)
        #expect(!String(decoding: try JSONEncoder().encode(scope), as: UTF8.self).contains("PRIVATE_FILTER"))
        let missing = ACPMapping.request(native: "r", call: ["title":"MCP Tool veil_thread_read"], options: [], workspace: "/w")
        let unknown = try #require(missing.threadReadScope)
        #expect(unknown.incomplete && unknown.target == nil)
        #expect(ACPMapping.readScope(["args":["thread_id":.string(id), "limit":99]]).incomplete)
        #expect(ACPMapping.readScope(["args":["thread_id":.string(id)], "rawInput":["thread_id":"unknown"]]).target == nil)
    }
}
