import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

extension TeamEndToEndTests {
    /// Exercise the exact loopback endpoints given to providers, including
    /// their initialize instructions and the schemas a model sees before a call.
    @Test func eachSessionDiscoversOnlyItsOwnToolsAndArguments() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second")))
        defer { rig.client.close(); Task { await rig.host.shutdown() } }
        let server = try #require(rig.host.context.mcp)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let network = URLSession(configuration: configuration)
        defer { network.invalidateAndCancel() }

        func discover(_ scope: SessionToolScope, disabled: Set<VPBuiltinMcpGroup> = []) async throws -> [String: JSONValue] {
            let endpoint = server.issue(for: .make(), sessionID: .make(), disabledGroups: disabled, scope: scope)
            defer { server.revoke(endpoint.token) }
            func send(_ method: String, _ params: JSONValue = [:]) async throws -> JSONValue {
                var request = URLRequest(url: try #require(URL(string: endpoint.url)))
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
                let message: JSONValue = ["jsonrpc": "2.0", "method": .string(method), "id": 1, "params": params]
                request.httpBody = try message.serialized()
                let (data, _) = try await network.data(for: request)
                return try JSONValue.parse(data)
            }
            let hello = try await send("initialize")
            let guide = try #require(hello["result"]?["instructions"]?.string)
            let list = try await send("tools/list")
            let tools = try #require(list["result"]?["tools"]?.array)
            var schemas: [String: JSONValue] = [:]
            for tool in tools {
                let name = try #require(tool["name"]?.string)
                schemas[name] = tool["inputSchema"]
            }
            #expect(Set(schemas.keys) == endpoint.builtinTools)
            #expect(schemas.count == tools.count)
            for tool in HostToolCatalog.tools {
                #expect(guide.contains(tool.name) == endpoint.builtinTools.contains(tool.name))
            }
            #expect(endpoint.collaborationTools.isSubset(of: endpoint.builtinTools))
            #expect(!endpoint.collaborationTools.contains("veil_secret_exec"))
            if scope.isMember {
                #expect(endpoint.collaborationTools.contains("veil_delegate_task") == (schemas["veil_delegate_task"] != nil))
                // An old credential is not sufficient to act in another speaker's turn.
                let stale = try await send("tools/call", ["name": "veil_thread_read"])
                #expect(stale["error"]?["code"]?.int == -32602)
            } else {
                #expect(endpoint.collaborationTools.isEmpty)
            }
            return schemas
        }

        let group = try await discover(.init(.chat(.group), canDelegate: true))
        let delegation = try #require(group["veil_delegate_task"]?["properties"]?.object)
        #expect(Set(delegation.keys) == ["member", "task", "title"])
        #expect(group["veil_delegate_task"]?["required"] == ["task"])
        #expect(group["veil_member_ask"] != nil)
        #expect(group["veil_rule_propose"]?["properties"]?["branch"] != nil)
        #expect(group["veil_rule_propose"]?["required"]?.array?.contains("at") == false)
        #expect(!group.keys.contains { $0.hasPrefix("veil_schedule_") })

        let direct = try await discover(.init(.chat(.direct)))
        #expect(direct["veil_rule_propose"]?["properties"]?["every"]?["enum"] == ["day", "week"])
        #expect(direct["veil_rule_propose"]?["properties"]?["branch"] == nil)
        #expect(direct["veil_memory_write"] != nil)
        #expect(direct["veil_member_ask"] == nil)
        #expect(direct["veil_delegate_task"] == nil)

        let disabled = try await discover(.init(.chat(.group), canDelegate: true), disabled: [.team, .tasks, .devices])
        #expect(disabled["veil_thread_read"] != nil)
        #expect(disabled["veil_member_ask"] == nil)
        #expect(disabled["veil_delegate_task"] == nil)
        #expect(disabled["veil_memory_write"] == nil)
        #expect(disabled["veil_rule_propose"] == nil)
        #expect(disabled["veil_device_list"] == nil)

        let answer = try await discover(.init(.answer))
        #expect(Set(answer.keys) == ["veil_thread_read"])
        let task = try await discover(.init(.memberTask, canDelegate: true))
        #expect(task["veil_delegate_task"]?["properties"]?["member"] != nil)
        #expect(task["veil_delegate_task"]?["properties"]?["role"] == nil)
        #expect(task["veil_memory_write"] == nil)
        #expect(task["veil_delegate_task"] == group["veil_delegate_task"])
        let ordinary = try await discover(.init(.ordinary))
        #expect(ordinary["veil_delegate_task"] == nil)
        #expect(ordinary["veil_member_ask"] == nil)
        #expect(ordinary["veil_schedule_create"] != nil)
        let orchestrated = try await discover(.init(.ordinary, canDelegate: true))
        #expect(orchestrated["veil_delegate_task"]?["properties"]?["role"] != nil)
        #expect(orchestrated["veil_delegate_task"]?["properties"]?["member"] == nil)
    }

    @Test func aGroupAcceptsOnlyItsCurrentDelegationSchema() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let script = ReplayScript(turns: [
            [.tool(id: "shared", name: "veil_delegate_task", arguments: #"{"member":"Bee","task":"Check","workspace":"shared"}"#),
             .tool(id: "override", name: "veil_delegate_task", arguments: #"{"member":"Bee","task":"Check","role":"review"}"#),
             .tool(id: "own", name: "veil_delegate_task", arguments: #"{"member":"Bee","task":"Check","workspace":"worktree"}"#),
             .tool(id: "valid", name: "veil_delegate_task", arguments: #"{"member":"Bee","task":"Check"}"#)],
            [.message(id: "done", text: "Checked.")],
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: script), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { rig.client.close(); Task { await rig.host.shutdown() } }
        let client = rig.client
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let lead = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let worker = try await member(client, name: "Bee", duty: "", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: lead, tester: worker, opening: "Check")
        let model = try await settle(client, chat.threadID, chat.turnID)
        let calls = model.order.compactMap { model.items[$0]?.toolCall }.filter { $0.tool == "veil_delegate_task" }
        try #require(calls.count == 4)
        for call in calls.prefix(3) {
            let response = try JSONValue.parse(Data(call.resultSummary.utf8))
            #expect(response["error"] == "invalid_delegation")
            #expect(response["inputSchema"]?["properties"]?["member"] != nil)
            #expect(response["inputSchema"]?["properties"]?["workspace"] == nil)
        }
        let accepted = try JSONValue.parse(Data(calls[3].resultSummary.utf8))
        #expect(accepted["ok"] == true)
        let children: VPDelegationList = try await client.call(.delegationList, VPDelegationListRequest.with { $0.threadID = chat.threadID })
        #expect(children.children.count == 1)
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        _ = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns.values.contains { $0.cause.kind == .delegationReturn && $0.status == .completed } })
    }
}
