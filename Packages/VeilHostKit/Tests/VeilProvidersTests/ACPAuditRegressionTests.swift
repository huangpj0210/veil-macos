import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct ACPAuditRegressionTests {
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
