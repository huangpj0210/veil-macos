import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

@Suite struct NativeSubagentTests {
    @Test func interleavedKiroWorkStaysWithItsOwnLaunch() async throws {
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": [:]],
            "session/new": ["sessionId": "s"],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let instance = InstanceID.make()
        let selection = ModelSelection(instance: instance)
        let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                     selection: selection, runtimeMode: .supervised, environment: [:])
        let session = try await ACPSession.open(rpc: rpc, process: nil, profile: .kiro, request: request)
        try await session.startTurn(TurnStart(turnID: .make(), input: [], selection: selection, runtimeMode: .supervised))
        let sent = await server.waitForRequests(3)
        #expect(sent.last?["method"] == "session/prompt")
        for id: JSONValue in ["a", "b"] {
            server.update(["sessionUpdate": "tool_call", "toolCallId": id, "title": "Sub-agent execution", "kind": "other",
                           "status": "in_progress", "_meta": ["kiro": ["kind": "agent-subtask", "agentSubtaskId": id]],
                           "rawInput": ["name": "reviewer", "prompt": id]], session: "s")
        }
        func chunk(_ kind: String, _ text: String, _ task: JSONValue? = nil) {
            var fields: [String: JSONValue] = ["sessionUpdate": .string(kind), "content": ["type": "text", "text": .string(text)]]
            if let task { fields["_meta"] = ["kiro": ["agentSubtaskId": task]] }
            server.update(.object(fields), session: "s")
        }
        chunk("agent_message_chunk", "par")
        chunk("agent_thought_chunk", "nested", "b")
        chunk("agent_message_chunk", "child text", "a")
        server.update(["sessionUpdate": "tool_call", "toolCallId": "read", "title": "Read File", "kind": "read",
                       "_meta": ["kiro": ["agentSubtaskId": "b"]]], session: "s")
        chunk("agent_message_chunk", "ent")
        server.update(["sessionUpdate": "tool_call_update", "toolCallId": "b", "status": "failed", "rawOutput": "failure"], session: "s")
        chunk("agent_message_chunk", "late", "b")
        chunk("agent_message_chunk", "orphan", "unknown")
        server.update(["sessionUpdate": "tool_call_update", "toolCallId": "a", "status": "completed", "rawOutput": "done"], session: "s")
        server.update(["sessionUpdate": "plan", "entries": []], session: "s")
        var changes: [String: [AgentItem]] = [:]
        var messages: [String: String] = [:]
        for await event in session.events {
            switch event.event {
            case let .textDelta(id, kind, text):
                #expect(kind == .assistantMessage)
                messages[id, default: ""] += text
            case let .itemStarted(item), let .itemUpdated(item), let .itemCompleted(item):
                #expect(event.nativeTurnID == "turn-1")
                if item.kind != .assistantMessage {
                    changes[item.nativeID, default: []].append(item)
                }
            case .turnCompleted: Issue.record("Child ended the parent")
            default: break
            }
            if case .planUpdated = event.event { break }
        }
        #expect(Array(messages.values) == ["parent"])
        #expect(Set(changes.keys) == ["a", "b"])
        #expect(changes["a"]?.map(\.status) == [.inProgress, .inProgress, .completed])
        #expect(changes["b"]?.map(\.status) == [.inProgress, .inProgress, .failed])
        let a = try #require(changes["a"]?.last?.toolCall)
        let b = try #require(changes["b"]?.last?.toolCall)
        #expect(a.subagent?.driver == "kiro" && a.subagent?.name == "reviewer")
        #expect(a.argumentsSummary == "a" && a.resultSummary == "done" && a.subagent?.progress == "child text")
        #expect(b.subagent?.toolCount == 1 && b.subagent?.progress == "Read File" && b.resultSummary == "failure")
        #expect(changes["a"]?.flatMap(\.subagentContext) == [
            .init(.task, "a"), .init(.message, "child text", ordinal: 1), .init(.result, "done")
        ])
        #expect(changes["b"]?.flatMap(\.subagentContext) == [
            .init(.task, "b"), .init(.action, "Read File", ordinal: 1), .init(.result, "failure")
        ])
        await session.close()
        server.finish()
    }

    @Test func fullContextIsSeparateFromPreviewsAndStreamingWritesAreNotReplayed() throws {
        var children = AgentTools()
        let task = String(repeating: "review", count: 1000)
        let start = children.start(id: "a", tool: "Agent", input: ["description": "short", "prompt": .string(task)], driver: "claude")
        #expect(start.subagentContext == [.init(.task, task)])
        #expect(start.toolCall?.argumentsSummary?.utf8.count == 512)
        for (index, text) in ["hel", "lo"].enumerated() {
            let frame: JSONValue = ["parent_tool_use_id": "a", "event": ["delta": ["text": .string(text)]]]
            let update = children.claude(frame)
            let item = try #require(update)
            #expect(item.subagentContext == [.init(.message, text, ordinal: 1, append: index == 1)])
        }
        let confirmed = children.claude(["parent_tool_use_id": "a", "message": ["content": [["type": "text", "text": "hello"]]]])
        #expect(confirmed?.subagentContext == [.init(.message, "hello", ordinal: 1)])
        let result = children.result(id: "a", text: task, failed: false, background: false)
        #expect(result?.subagentContext == [.init(.result, task)])
        #expect(result?.toolCall?.subagent?.stepCount == 1)
    }

    @Test func acpLaunchMetadataSurvivesPartialUpdates() throws {
        for (format, driver, name) in [(ACPSubagentFormat.kimi, "kimi", "Agent"), (.antigravity, "antigravity", "Run invoke_subagent")] {
            var children = ACPChildren()
            let input: JSONValue = format == .kimi ? ["description": "check", "subagent_type": "Explore"] : ["Role": "Explore", "Prompt": "check"]
            let start: JSONValue = ["toolCallId": "1", "title": .string(name), "rawInput": input, "kind": "other"]
            let first = children.launch(start, update: start, format: format, driver: driver, turn: "t")
            #expect(first?.status == .inProgress)
            let end: JSONValue = ["toolCallId": "1", "title": "finished", "status": "completed", "rawOutput": "ok"]
            let finished = children.launch(end, update: end, format: format, driver: driver, turn: "t")
            let last = try #require(finished)
            #expect(last.status == .completed && last.toolCall?.resultSummary == "ok")
            #expect(last.toolCall?.argumentsSummary == "check" && last.toolCall?.subagent?.name == "Explore")
            #expect(!format.isLaunch(["title": .string(name), "_meta": ["is_mcp_tool_call": true]]))
            #expect(!format.isLaunch(["title": "Read File"]))
        }
    }

    @Test func grokSpawnAcknowledgementIsNotAResult() throws {
        var children = ACPChildren()
        let call: JSONValue = ["toolCallId": "call", "title": "spawn_subagent", "kind": "other", "status": "completed",
                               "rawInput": ["prompt": "check", "subagent_type": "explore"],
                               "rawOutput": ["type": "Text", "text": "Subagent started in background.\nsubagent_id: child\n"]]
        #expect(children.launch(call, update: call, format: .grok, driver: "grok", turn: "first")?.status == .inProgress)
        children.endPrompt()
        let result: JSONValue = ["sessionUpdate": "tool_call_update", "toolCallId": "call", "status": "completed", "rawOutput": ["content": "done"]]
        #expect(children.receive(result, session: "unrelated") == nil)
        let report = children.receive(result, session: "child")
        let (last, turn) = try #require(report)
        #expect(turn == "first" && last.status == .completed && last.toolCall?.resultSummary == "done")
        #expect(children.receive(result, session: "child") == nil)
    }

    @Test func codexWaitUpdatesTheOriginalReceivers() throws {
        var children = CodexChildren()
        for id: JSONValue in ["a", "b"] {
            let spawn: JSONValue = ["tool": "spawnAgent", "id": id, "receiverThreadIds": [id], "status": "completed", "prompt": "inspect"]
            #expect(children.collaboration(spawn, turn: "parent", completed: true).first?.child.status == .inProgress)
        }
        let nested = children.notification("item/agentMessage/delta", params: ["delta": "working"], receiver: "b")
        #expect(nested?.child.info.progress == "working")
        let stats: JSONValue = ["tokenUsage": ["total": ["totalTokens": 91]]]
        let usage = children.notification("thread/tokenUsage/updated", params: stats, receiver: "b")
        #expect(usage?.child.info.reportedTokens == 91)
        #expect(children.notification("thread/tokenUsage/updated", params: stats, receiver: "b") == nil)
        let wait: JSONValue = ["id": "wait", "tool": "wait", "receiverThreadIds": ["a", "b"],
                               "agentsStates": ["a": ["status": "completed", "message": "ok"], "b": ["status": "errored", "message": "oops"]]]
        let result = children.collaboration(wait, turn: "later", completed: true)
        #expect(result.map(\.child.id) == ["a", "b"])
        #expect(result.map(\.child.status) == [.completed, .failed])
        #expect(result.map(\.child.result) == ["ok", "oops"])
        #expect(result.allSatisfy { $0.turn == "parent" })
        #expect(result.first?.child.info.reportedTokens == nil)
        #expect(result.last?.child.info.reportedTokens == 91)
        #expect(children.notification("turn/completed", params: [:], receiver: "unrelated") == nil)
    }

    @Test func claudeTasksKeepTheLaunchingToolAndDoNotTreatBashAsAnAgent() {
        var tools = AgentTools()
        let start = tools.start(id: "a", tool: "Agent", input: ["description": "check", "subagent_type": "Explore"], driver: "claude")
        #expect(start.toolCall?.argumentsSummary == "check")
        #expect(tools.claude(["type": "system", "subtype": "task_started", "tool_use_id": "bash", "task_id": "shell"]) == nil)
        let progress = tools.claude(["type": "system", "subtype": "task_progress", "tool_use_id": "a", "task_id": "t",
                                     "description": "checking", "usage": ["tool_uses": 4, "total_tokens": 37]])
        #expect(progress?.toolCall?.subagent?.reportedTokens == 37)
        #expect(progress?.toolCall?.subagent?.toolCount == 4)
        let launched = tools.result(id: "a", text: nil, failed: false, background: true)
        #expect(launched?.status == .inProgress)
        let final = tools.claude(["type": "system", "subtype": "task_notification", "task_id": "t", "status": "completed", "summary": "verified"])
        #expect(final?.status == .completed && final?.toolCall?.resultSummary == "verified")
        #expect(final?.toolCall?.subagent?.reportedTokens == 37)
    }

    @Test func zcodeMirroredToolsAreProgressOnTheParentAgent() {
        let events = ZCodeEvents()
        var items: [AgentItem] = []
        for payload: JSONValue in [
            ["kind": "scheduled", "toolName": "Agent", "toolCallId": "a", "input": ["description": "test"]],
            ["kind": "started", "source": "subagent", "parentToolCallId": "a", "toolCallId": "b", "toolName": "Read"],
            ["kind": "result", "toolCallId": "a", "result": ["content": [["type": "text", "text": "ok"]]]],
        ] {
            events.handle(["turnId": "t", "type": "tool.updated", "payload": payload], instance: .make(), model: nil) { envelope in
                switch envelope.event {
                case let .itemStarted(item), let .itemUpdated(item), let .itemCompleted(item): items.append(item)
                default: break
                }
            }
        }
        #expect(items.map(\.nativeID) == ["a", "a", "a"])
        #expect(items.last?.status == .completed && items.last?.toolCall?.resultSummary == "ok")
        #expect(items.last?.toolCall?.subagent?.progress == "Read")
    }
}
