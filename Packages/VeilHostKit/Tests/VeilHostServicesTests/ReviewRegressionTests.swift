import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTestSupport
@testable import VeilHostServices

extension TeamEndToEndTests {
    @Test func reviewDuplicateSchedule() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let a = try await fixture.client(), b = try await fixture.client()
        defer { a.close(); b.close() }
        let cmd = TypeID.make("cmd")
        let request = VPScheduleCreateRequest.with {
            $0.name = "Daily"; $0.instructions = "Report"
            $0.rule = .with { $0.frequency = .daily; $0.hour = 9; $0.timezone = "UTC" }
        }
        async let first = a.call(.scheduleCreate, request, commandID: cmd)
        async let second = b.call(.scheduleCreate, request, commandID: cmd)
        let (x, y) = try await (first, second)
        #expect(x.task.id == y.task.id)
        let found = try await host.context.scheduledTasks.list()
        #expect(found.count == 1)
        await host.shutdown()
    }

    @Test func reviewEvents() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let t0 = Date()
        let now = OSAllocatedUnfairLock(initialState: t0)
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))) {
            $0.scheduleClock = { now.withLock { $0 } }
        }
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Watch")
        _ = try await settle(client, chat.threadID, chat.turnID)
        let w = rig.host.context.eventRules
        let answers = OSAllocatedUnfairLock(initialState: "[]")
        await w.standInGH { _, _ in answers.withLock { $0 } }
        let rule = try await client.call(.rulePut, VPRulePutRequest.with {
            $0.rule = .with {
                $0.chatID = chat.threadID; $0.memberID = tester.id
                $0.name = "Review"; $0.instruction = "Review CI"; $0.kind = .ciFailed
            }
        }).rule
        let iso = ISO8601DateFormatter()
        let old = iso.string(from: t0.addingTimeInterval(-60))
        let start = iso.string(from: t0.addingTimeInterval(10))
        let oldEvent = #"[{"databaseId":1,"createdAt":"\#(old)","status":"completed","conclusion":"failure"}]"#
        answers.withLock { $0 = oldEvent }
        await w.pollOnce()
        let running = #",{"databaseId":2,"createdAt":"\#(start)","status":"in_progress","conclusion":""}]"#
        answers.withLock { $0 = String(oldEvent.dropLast()) + running }
        now.withLock { $0 = t0.addingTimeInterval(300) }
        await w.pollOnce()
        let before = try #require(try await rig.host.context.team.eventRule(id: rule.id))
        #expect(before.runCount == 0, "must not run for failures before creation")

        let run = #"[{"databaseId":2,"createdAt":"\#(start)","status":"completed","conclusion":"failure"}]"#
        answers.withLock { $0 = run }
        now.withLock { $0 = t0.addingTimeInterval(600) }
        await w.pollOnce()
        let after = try #require(try await rig.host.context.team.eventRule(id: rule.id))
        #expect(after.runCount == before.runCount + 1, "a job started at +10s and failed after +300s")

        // A job started before rule creation that completes and fails after creation must still fire once.
        let startedBefore = iso.string(from: t0.addingTimeInterval(-90))
        let finishedAfter = iso.string(from: t0.addingTimeInterval(610))
        answers.withLock {
            $0 = #"[{"databaseId":2,"createdAt":"\#(start)","status":"completed","conclusion":"failure"},{"databaseId":3,"createdAt":"\#(startedBefore)","updatedAt":"\#(finishedAfter)","status":"completed","conclusion":"failure"}]"#
        }
        now.withLock { $0 = t0.addingTimeInterval(620) }
        await w.pollOnce()
        let final = try #require(try await rig.host.context.team.eventRule(id: rule.id))
        #expect(final.runCount == after.runCount + 1)
        await rig.host.shutdown()
    }

    @Test func reviewResubscribe() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "a", text: "reply")]]))
        defer { Task { await host.shutdown() } }
        let c = try await fixture.client()
        defer { c.close() }
        let replay = try #require(try await c.call(.providerList).providers.first { $0.driver == "replay" })
        let created = try await c.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch; $0.selection.instanceID = replay.id
            $0.initialMessage.text = "hello"
        })
        let snapshot = try await settle(c, created.threadID, created.turnID)
        var lastTurnID = created.turnID
        for _ in 0..<3 {
            lastTurnID = try await say(c, created.threadID, String(repeating: "a", count: 3 * 1024 * 1024)).turnID
        }
        _ = try await settle(c, created.threadID, lastTurnID)
        let query = VPThreadSubscribeRequest.with { $0.threadID = created.threadID; $0.window = 40 }
        let fresh = c.subscribe(.threadSubscribe, query)
        var a = fresh.items.makeAsyncIterator()
        let first = try #require(try await a.next())
        #expect(first.payload.count < 1024 * 1024)
        var freshModel = ThreadModel()
        freshModel.apply(try VPThreadUpdate(serializedBytes: first.payload), seq: first.seq)

        let resume = c.subscribe(.threadSubscribe, query, resume: snapshot.cursor)
        var b = resume.items.makeAsyncIterator()
        let resumedFirst = try #require(try await b.next())
        #expect(resumedFirst.payload.count <= ThreadSubscription.maxSnapshotWireBytes)
        var resumedModel = ThreadModel()
        resumedModel.apply(try VPThreadUpdate(serializedBytes: resumedFirst.payload), seq: resumedFirst.seq)
        #expect(resumedModel.order == freshModel.order)

        // Live online subscription also falls back to a bounded snapshot when one huge commit exceeds frame budget.
        let huge = try await say(c, created.threadID, String(repeating: "z", count: 7_500_000))
        while resumedModel.turns[huge.turnID]?.status != .completed, let item = try await b.next() {
            #expect(item.payload.count <= ThreadSubscription.maxFrameWireBytes)
            resumedModel.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        #expect(resumedModel.turns[huge.turnID]?.status == .completed)
        await host.shutdown()
    }

    @Test func reviewInvalidMemberDelete() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let c = try await fixture.client()
        defer { c.close() }
        let normal = try await c.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.name = "Daily"; $0.instructions = "Report"
            $0.rule = .with { $0.frequency = .daily; $0.hour = 9; $0.timezone = "UTC" }
        }).task
        let emptyMemberError = await failure {
            _ = try await c.call(.memberDelete, VPMemberDeleteRequest())
        }
        #expect(emptyMemberError == VPErrorCode.invalidArgument)
        #expect(try await host.context.scheduledTasks.get(id: normal.id) != nil)

        let unknownMemberError = await failure {
            _ = try await c.call(.memberDelete, VPMemberDeleteRequest.with { $0.memberID = "mem_missing" })
        }
        #expect(unknownMemberError == VPErrorCode.teamMemberNotFound)
        #expect(try await host.context.scheduledTasks.get(id: normal.id) != nil)

        let emptyChatError = await failure {
            _ = try await c.call(.chatDelete, VPChatDeleteRequest())
        }
        #expect(emptyChatError == VPErrorCode.invalidArgument)
        #expect(try await host.context.scheduledTasks.get(id: normal.id) != nil)
        await host.shutdown()
    }

    @Test func reviewRuleProposal() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second")))
        defer { Task { await rig.host.shutdown() } }
        let a = rig.client, b = try await fixture.client()
        defer { a.close(); b.close() }
        let repo = try await fixture.repository()
        let project = try await a.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(a, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(a, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(a, project: project.projectID, fox: fox, tester: tester, opening: "Watch")
        _ = try await settle(a, chat.threadID, chat.turnID)
        let id = try #require(ThreadID(validating: chat.threadID))
        let turn = try #require(TurnID(validating: chat.turnID))
        let processor = rig.host.context.processor
        for name in ["one", "two"] {
            try await processor.submit(.chat(.proposal(chat: id, source: turn, fields: [
                "name": name, "member": tester.id, "instructions": "Review", "every": "day", "at": "09:00"
            ])))
        }
        try await processor.submit(.chat(.proposal(chat: id, source: turn, fields: [
            "name": "ci", "member": tester.id, "instructions": "Check CI", "every": "ci_failed", "branch": "main"
        ])))
        let snapshot = try await settle(a, chat.threadID, chat.turnID)
        let cards = snapshot.timeline.filter { $0.notice.code == "rule.proposed" }
        try #require(cards.count == 3)
        let req = VPProposalAnswerRequest.with { $0.chatID = chat.threadID; $0.itemID = cards[0].id; $0.accept = true }
        async let first = a.call(.proposalAnswer, req)
        async let second = b.call(.proposalAnswer, req)
        let (x, y) = try await (first, second)
        #expect(x.task.id == y.task.id)
        #expect(!x.task.id.isEmpty)
        #expect(try await rig.host.context.scheduledTasks.list().count == 1)

        let eventReq = VPProposalAnswerRequest.with { $0.chatID = chat.threadID; $0.itemID = cards[2].id; $0.accept = true }
        async let e1 = a.call(.proposalAnswer, eventReq)
        async let e2 = b.call(.proposalAnswer, eventReq)
        let (er1, er2) = try await (e1, e2)
        #expect(er1.eventRule.id == er2.eventRule.id)
        #expect(!er1.eventRule.id.isEmpty)
        #expect(try await rig.host.context.team.eventRules().count == 1)

        let next = try await say(a, chat.threadID, "OK")
        _ = try await settle(a, chat.threadID, next.turnID)
        for _ in 0..<256 { try await processor.submit(.checkDelegationBudgets) }
        let visible = try await settle(a, chat.threadID, next.turnID)
        #expect(visible.timeline.contains { $0.id == cards[1].id })
        let late = VPProposalAnswerRequest.with { $0.chatID = chat.threadID; $0.itemID = cards[1].id; $0.accept = true }
        let confirmedLate = try await b.call(.proposalAnswer, late)
        #expect(!confirmedLate.task.id.isEmpty)
        #expect(try await rig.host.context.scheduledTasks.list().count == 2)

        let missingError = await failure {
            _ = try await b.call(.proposalAnswer, VPProposalAnswerRequest.with {
                $0.chatID = chat.threadID; $0.itemID = ItemID.make().rawValue; $0.accept = true
            })
        }
        #expect(missingError == VPErrorCode.itemNotFound)
        await rig.host.shutdown()
    }
}
