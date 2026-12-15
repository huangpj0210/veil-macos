import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

/// MA-50 … MA-57 over the socket: how messages reach members. A member left
/// out of a group leaves nothing behind that fails, an answer that takes long
/// still reaches the member who asked, a change to the team reaches a member
/// after a restart, and the conversation list is told each chat's last word.
extension TeamEndToEndTests {
    private func thread(_ client: VPClient, _ threadID: String, until done: @escaping @Sendable (ThreadModel) -> Bool) async throws -> ThreadModel {
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadID })
        return try await follow(stream.items, into: ThreadModel(), timeout: .seconds(30), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: done)
    }

    private func team(_ client: VPClient, until done: @escaping @Sendable (TeamModel) -> Bool) async throws -> TeamModel {
        let stream = client.subscribe(.teamSubscribe)
        return try await follow(stream.items, into: TeamModel(), timeout: .seconds(30), apply: { model, item in
            model.apply(try VPTeamUpdate(serializedBytes: item.payload))
        }, until: done)
    }

    @Test func aMemberLeftOutOfAGroupHandsItsWorkToTheLead() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let handing = ReplayScript(turns: [
            [.tool(id: "t1", name: "veil_delegate_task", arguments: #"{"task":"Check the plan","title":"Plan check","member":"Bee"}"#),
             .message(id: "m1", text: "Bee is on it.")],
            [.message(id: "m2", text: "Read the result.")],
        ])
        let worker = ReplayScript(turns: [[.command(id: "wait", command: "ls", approval: true, exitCode: 0, output: ""),
                                          .message(id: "done", text: "Checked.")]])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: handing), TeamRecordingDriver(kind: "other", script: worker))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        await rig.host.context.eventRules.standInGH { _, _ in "[]" }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "leads", handbook: "", instance: rig.instances[0])
        let owl = try await member(client, name: "Owl", duty: "plans", handbook: "", instance: rig.instances[0])
        let bee = try await member(client, name: "Bee", duty: "checks", handbook: "", instance: rig.instances[1], ceiling: .supervised)
        let chat: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .group
            $0.projectID = project.projectID
            $0.memberIds = [fox.id, owl.id, bee.id]
            $0.leadMemberID = fox.id
            $0.initialMemberID = owl.id
            $0.initialMessage = .with { $0.text = "@Owl get the plan checked" }
        })
        _ = try await settle(client, chat.threadID, chat.turnID)
        // Owl keeps a rule of each kind in this chat.
        let _: VPRuleResponse = try await client.call(.rulePut, VPRulePutRequest.with {
            $0.rule = .with {
                $0.chatID = chat.threadID
                $0.memberID = owl.id
                $0.name = "Merged work"
                $0.instruction = "Look at what was merged."
                $0.kind = .prMerged
            }
        })
        let _: VPScheduledTaskResponse = try await client.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.threadID = chat.threadID
            $0.memberID = owl.id
            $0.name = "Morning status"
            $0.instructions = "Report what changed overnight."
            $0.rule = .with { $0.frequency = .daily; $0.hour = 9 }
        })
        // Bee's task waits for an approval.
        let tasks: VPDelegationList = try await client.call(.delegationList, VPDelegationListRequest.with { $0.threadID = chat.threadID })
        let child = try #require(tasks.children.first)
        let waiting = try await thread(client, child.id, until: { !$0.openRequests.isEmpty })
        let approval = try #require(waiting.openRequests.first)

        // The user leaves Owl out of the group: its rules there go with it.
        let _: VPChatResponse = try await client.call(.chatUpdate, VPChatUpdateRequest.with {
            $0.chatID = chat.threadID
            $0.title = chat.chat.title
            $0.memberIds = [fox.id, bee.id]
            $0.leadMemberID = fox.id
        })
        #expect(try await snapshot(client).eventRules.isEmpty)
        let rules: VPScheduleListResponse = try await client.call(.scheduleList, VPScheduleListRequest.with { $0.threadID = chat.threadID })
        #expect(rules.tasks.isEmpty)

        // The task ends: what Owl handed out comes back to the lead.
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = approval.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        let model = try await thread(client, chat.threadID, until: {
            $0.turns.values.contains { $0.cause.kind == .delegationReturn && $0.status == .completed }
        })
        let returned = try #require(model.turns.values.first { $0.cause.kind == .delegationReturn })
        #expect(returned.memberID == fox.id)
        let notice = try #require(model.order.compactMap { model.items[$0]?.notice }.first { $0.code == "role.returned" })
        #expect(notice.args["member"] == "Fox")
        #expect(agents.fox.spoken.last?.message.contains("Delegated task") == true)
    }

    @Test func anAnswerThatTakesLongStillReachesTheMemberWhoAsked() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let asking = ReplayScript(turns: [
            [.tool(id: "q1", name: "veil_member_ask", arguments: #"{"member":"Tester","question":"Is the login page covered?"}"#),
             .message(id: "m1", text: "Waiting for Tester.")],
            [.message(id: "m2", text: "Tester answered.")],
        ])
        let answering = ReplayScript(turns: [[.command(id: "look", command: "ls Tests", approval: true, exitCode: 0, output: "LoginTests.swift"),
                                             .message(id: "a1", text: "Yes, LoginTests covers it.")]])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: asking), TeamRecordingDriver(kind: "second", script: answering))
        // The call holds out only briefly for the answer here.
        let rig = try await start(fixture, agents, tune: { $0.memberAnswerWait = 0.3 })
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1], ceiling: .supervised)
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Check the login tests")

        // The answer is not in when the call stops holding out: the asker carries on.
        let first = try await settle(client, chat.threadID, chat.turnID)
        let call = try #require(first.items.values.first { $0.toolCall.tool == "veil_member_ask" })
        #expect(call.status == .completed)
        #expect(call.toolCall.resultSummary.contains("has not answered yet"))
        let exchange = try #require(first.order.compactMap { first.items[$0]?.notice }.first { $0.code == "member.exchange" })
        let questionID = try #require(exchange.args["thread"])
        // The member asked reads the conversation as where it was asked, not as something the user pointed at.
        let asked = try #require(agents.tester.spoken.first?.message)
        #expect(asked.contains("This message refers to the conversation \"repo\" that this thread was handed out from."))
        #expect(!asked.contains("The user referenced"))

        // The answer comes in later, and wakes the member who asked with it.
        let waiting = try await thread(client, questionID, until: { !$0.openRequests.isEmpty })
        let approval = try #require(waiting.openRequests.first)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = approval.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        let model = try await thread(client, chat.threadID, until: {
            $0.turns.values.contains { $0.cause.kind == .delegationReturn && $0.status == .completed }
        })
        let back = try #require(model.turns.values.first { $0.cause.kind == .delegationReturn })
        #expect(back.memberID == fox.id)
        #expect(back.cause.source == questionID)
        let notice = try #require(model.order.compactMap { model.items[$0]?.notice }.first { $0.code == "member.answered" })
        #expect(notice.args["from"] == "Tester")
        let woken = try #require(agents.fox.spoken.last?.message)
        #expect(woken.contains("An answer from team member \"Tester\""))
        #expect(woken.contains("<veil_member_answer>\nYes, LoginTests covers it.\n</veil_member_answer>"))
        #expect(agents.fox.opened.count == 1)
    }

    @Test func aChangeToTheTeamReachesAMemberAfterARestart() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        var rig = try await start(fixture, agents)
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await rig.client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(rig.client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(rig.client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let owl = try await member(rig.client, name: "Owl", duty: "reviews", handbook: "", instance: rig.instances[1])
        let chat = try await group(rig.client, project: project.projectID, fox: fox, tester: tester, opening: "Plan the release")
        let first = try await settle(rig.client, chat.threadID, chat.turnID)
        // What the lead's session was told is on record.
        let turnID = try #require(TurnID(validating: chat.turnID))
        let told = await rig.host.context.processor.read { state in state.turns[turnID]?.sessionID.flatMap { state.sessions[$0]?.briefDigest } }
        #expect(told != nil)
        #expect(first.turns[chat.turnID]?.memberID == fox.id)

        // Owl joins while nobody speaks, and the host restarts before the lead speaks again.
        let _: VPChatResponse = try await rig.client.call(.chatUpdate, VPChatUpdateRequest.with {
            $0.chatID = chat.threadID
            $0.title = chat.chat.title
            $0.memberIds = [fox.id, tester.id, owl.id]
            $0.leadMemberID = fox.id
        })
        rig.client.close()
        await rig.host.shutdown()
        rig = try await start(fixture, agents)
        let host = rig.host
        let client = rig.client
        defer { client.close() }
        defer { Task { await host.shutdown() } }

        let next = try await say(client, chat.threadID, "Go on")
        _ = try await settle(client, chat.threadID, next.turnID)
        #expect(agents.fox.opened.last?.resumed == true)
        let update = try #require(agents.fox.spoken.last?.message)
        #expect(update.hasPrefix("<veil_team_update>"))
        #expect(update.contains("Owl — reviews"))
        #expect(update.contains("assign concrete tasks to named teammates"))
        #expect(update.hasSuffix("Go on"))
        // Told once is enough.
        let again = try await say(client, chat.threadID, "And then?")
        _ = try await settle(client, chat.threadID, again.turnID)
        #expect(agents.fox.spoken.last?.message == "And then?")
    }

    @Test func theConversationListIsToldEachChatsLastWord() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Plan the release")
        _ = try await settle(client, chat.threadID, chat.turnID)
        let id = chat.threadID

        // The lead's reply is the chat's last word, under the lead's name.
        var listed = try await team(client, until: { $0.chat(id: id)?.lastMessage.memberID == fox.id })
        #expect(listed.chat(id: id)?.lastMessage.text == "Noted.")

        // A rule's instruction is not anyone's word: its member's reply is.
        let rule: VPScheduledTaskResponse = try await client.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.threadID = id
            $0.memberID = tester.id
            $0.name = "Morning status"
            $0.instructions = "Report what changed overnight."
            $0.rule = .with { $0.frequency = .daily; $0.hour = 9 }
        })
        let run: VPScheduleRunResponse = try await client.call(.scheduleRun, VPScheduleRunRequest.with { $0.taskID = rule.task.id })
        _ = try await settle(client, id, run.turnID)
        listed = try await team(client, until: { $0.chat(id: id)?.lastMessage.memberID == tester.id })
        #expect(listed.chat(id: id)?.lastMessage.text == "Noted.")

        // "Start fresh" leaves nothing to show.
        let _: VPEmpty = try await client.call(.chatReset, VPChatResetRequest.with { $0.chatID = id })
        listed = try await team(client, until: { $0.chat(id: id)?.hasLastMessage == false })
        #expect(TeamPlan.preview(of: try #require(listed.chat(id: id))) == nil)
    }
}
