import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct DevinTeamApprovalTests {
    // Devin 3000.17.16. Session and item IDs are synthetic.
    private func menu(_ tool: String, server: String = "veil") -> [JSONValue] {
        [
            ["optionId": "allow_once", "kind": "allow_once", "name": "Allow"],
            ["optionId": "allow_session", "kind": "allow_always",
             "name": .string("Yes, allow calling \(tool) on the \(server) MCP server (this session)")],
            ["optionId": "allow_always", "kind": "allow_always",
             "name": .string("Yes, always allow calling \(tool) on the \(server) MCP server")],
            ["optionId": "allow_server_session", "kind": "allow_always",
             "name": .string("Yes, allow calling all tools on the \(server) MCP server (this session)")],
            ["optionId": "allow_server_always", "kind": "allow_always",
             "name": .string("Yes, always allow calling tools on the \(server) MCP server")],
            ["optionId": "switch_bypass", "kind": "allow_always", "name": "Yes, switch to bypass mode"],
            ["optionId": "reject_once", "kind": "reject_once", "name": "Reject"],
        ]
    }

    private func call(_ tool: String, ordinal: Int = 1) -> JSONValue {
        ["toolCallId": .string("mcp_call_tool:\(ordinal)#abbacdef0123456789abcdef01234567"),
         "kind": "other", "title": .string("Calling \(tool) from veil")]
    }

    @Test func aTitleAloneCannotGrantPermissionOrOverrideConflictingScopes() {
        let tool = "veil_delegate_task"
        let options = menu(tool)
        let original = call(tool)
        func approve(_ value: JSONValue, _ choices: [JSONValue]) -> JSONValue? {
            ACPDevinSupport.teamToolApproval(call: value, options: choices, tools: [tool])
        }
        #expect(approve(original, options) == "allow_once")
        #expect(approve(["title": original["title"]!], options) == nil)
        #expect(approve(original, menu(tool, server: "external")) == nil)
        #expect(approve(original, menu("veil_thread_read")) == nil)
        #expect(approve(original, Array(options.dropFirst())) == nil)
        #expect(approve(original, options + [options[1]]) == nil)
        #expect(ACPDevinSupport.teamToolApproval(call: original, options: options, tools: []) == nil)
        let other = "veil_secret_exec"
        #expect(ACPDevinSupport.teamToolApproval(call: call(other), options: menu(other), tools: [tool]) == nil)
        let conflicts: [JSONValue] = [
            ["kind": "execute"], ["kind": "edit"], ["rawInput": ["command": "ls"]],
            ["args": ["cmd": "ls"]], ["rawInput": ["ServerName": "elsewhere"]],
            ["server": "external"], ["args": ["toolName": "another_tool"]],
            ["_meta": ["kiro": ["serverName": "other"]]], ["toolCallId": "shell:1"],
        ]
        for conflict in conflicts {
            let changed = original.object!.merging(conflict.object!) { _, incoming in incoming }
            #expect(approve(.object(changed), options) == nil)
        }
    }

    @Test(arguments: [RuntimeMode.autoAcceptEdits, .auto])
    func repeatedTeamCallsGetOneShotRepliesButOrdinaryCommandsStillAsk(mode: RuntimeMode) async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["mcpCapabilities": ["http": true]]],
            "session/new": ["sessionId": "team"], "session/set_mode": [:],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance)
        let tools = Array(repeating: "veil_delegate_task", count: 8) + ["veil_thread_read", "veil_task_status", "veil_memory_write"]
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: mode, environment: [:],
                                     mcp: McpEndpoint(url: "http://localhost", token: "test", builtinTools: Set(tools + ["veil_secret_exec"])))
        request.mcp?.collaborationTools = Set(tools)
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .devin, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: mode))
        for (index, tool) in tools.enumerated() {
            server.request("session/request_permission", id: .string("ask-\(index)"), params: [
                "sessionId": "team", "toolCall": call(tool, ordinal: index), "options": .array(menu(tool)),
            ])
        }
        // Listed on the server, outside the host-authorized collaboration set.
        server.request("session/request_permission", id: "secret", params: [
            "sessionId": "team", "toolCall": call("veil_secret_exec", ordinal: 12), "options": .array(menu("veil_secret_exec")),
        ])
        server.request("session/request_permission", id: "shell", params: [
            "sessionId": "team", "toolCall": ["toolCallId": "shell:12", "kind": "execute", "rawInput": ["command": "make build"]],
            "options": .array(menu("veil_task_status")),
        ])
        var opened: [AgentRequest] = []
        for await event in session.events {
            if case let .requestOpened(request) = event.event {
                opened.append(request)
                if request.nativeID == "shell" { break }
            }
        }
        #expect(opened.map(\.nativeID) == ["secret", "shell"])
        #expect(opened.last?.kind == .commandApproval)
        let replies = server.requests.withLock { $0.filter { $0["result"] != nil } }
        #expect(replies.compactMap { $0["id"]?.string } == tools.indices.map { "ask-\($0)" })
        #expect(replies.allSatisfy { $0["result"] == ["outcome": ["outcome": "selected", "optionId": "allow_once"]] })
        await session.close()
        server.finish()
    }
}
