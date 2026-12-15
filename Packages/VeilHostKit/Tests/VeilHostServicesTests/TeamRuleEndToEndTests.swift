import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilTestSupport
@testable import VeilHostServices

// The rules of a team chat, timed (MA-56) and for events (MA-57), over the
// socket. The suite and its rig are in `TeamEndToEndTests.swift`.
extension TeamEndToEndTests {
    /// Waits until the rule has run more than `runs` times and its turn ended well.
    private func ran(_ client: VPClient, _ ruleID: String, moreThan runs: Int) async throws -> VPScheduledTask? {
        for _ in 0..<80 {
            let list: VPScheduleListResponse = try await client.call(.scheduleList, VPScheduleListRequest())
            if let task = list.tasks.first(where: { $0.id == ruleID }), Int(task.runCount) > runs, task.lastRunOutcome == .succeeded {
                return task
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private func dispatcher(_ rig: (host: VeilHost, client: VPClient, instances: [String])) -> HostToolDispatcher {
        let context = rig.host.context
        return HostToolDispatcher(
            processor: context.processor, store: context.store, taskBoard: context.taskBoard, shareInbox: context.shareInbox,
            waitManager: context.waitManager, executionWindows: context.executionWindows, secretService: context.secretService,
            scheduledTasks: context.scheduledTasks, environment: { _ in [:] }, mcpPort: { 0 }, observer: TeamNoopObserver())
    }

    private func makeRule(_ client: VPClient, chat: String, member: String) async throws -> VPScheduledTask {
        let confirmed: VPScheduledTaskResponse = try await client.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.threadID = chat
            $0.memberID = member
            $0.name = "Morning status"
            $0.instructions = "Report what changed overnight."
            $0.rule = .with {
                $0.frequency = .daily
                $0.hour = 9
                $0.minute = 0
                $0.timezone = "UTC"
            }
        })
        return confirmed.task
    }

    /// MA-56. A member proposes a rule as a card; it starts only when the
    /// user confirms it, then runs as its member and is marked as a rule's
    /// turn. The ordinary schedule tools stay out of a team chat, no turn of
    /// an agent changes a rule, and a rule goes with its chat.
    @Test func aProposedRuleStartsOnlyWhenTheUserConfirmsItAndRunsAsItsMember() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let proposing = ReplayScript(turns: [
            [.message(id: "m1", text: "Go on.")],
            [.tool(id: "s1", name: "veil_schedule_create", arguments: #"{"name":"Status","instructions":"Report"}"#),
             .tool(id: "p1", name: "veil_rule_propose",
                   arguments: #"{"name":"Morning status","instructions":"Report what changed overnight.","every":"day","at":"09:00","member":"Tester"}"#),
             .tool(id: "p2", name: "veil_rule_propose",
                   arguments: #"{"name":"Evening digest","instructions":"Summarize today.","every":"week","at":"18:00","weekdays":[1,5]}"#),
             .tool(id: "p3", name: "veil_rule_propose",
                   arguments: #"{"name":"Review failed runs","instructions":"Find out why it failed.","every":"ci_failed","branch":"main"}"#),
             .message(id: "m1", text: "I proposed a few rules for you to confirm.")],
            [.message(id: "m1", text: "Go on.")],
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: proposing), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents) { $0.scheduleClock = { now.withLock { $0 } } }
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Good morning")
        _ = try await settle(client, chat.threadID, chat.turnID)
        let proposed = try await say(client, chat.threadID, "Set up a morning status rule")
        let model = try await settle(client, chat.threadID, proposed.turnID)

        // The schedule tools are not for a chat; the proposal is a card, and no rule exists yet.
        let schedule = model.order.compactMap { model.items[$0] }.first { $0.toolCall.tool == "veil_schedule_create" }
        #expect(schedule?.toolCall.resultSummary.contains("propose_a_rule") == true)
        let cards = model.order.compactMap { model.items[$0] }.filter { $0.notice.code == "rule.proposed" }
        let card = cards.first?.notice
        #expect(cards.count == 3)
        #expect(card?.args["name"] == "Morning status")
        #expect(card?.args["at"] == "09:00")
        #expect(card?.args["instructions"] == "Report what changed overnight.")
        #expect(card?.args["member"] == tester.id)
        #expect(card?.args["member_name"] == "Tester")
        #expect(card?.args["from"] == "Fox")
        #expect(cards[1].notice.args["member"] == fox.id)
        #expect(cards[1].notice.args["weekdays"] == "1,5")
        #expect(cards[2].notice.args["every"] == "ci_failed")
        #expect(cards[2].notice.args["branch"] == "main")
        #expect(cards.allSatisfy { $0.notice.args["status"] == nil })
        let before: VPScheduleListResponse = try await client.call(.scheduleList, VPScheduleListRequest())
        #expect(before.tasks.isEmpty)

        // Only a member of that chat can be given a rule.
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "member_id"])) {
            let _: VPScheduledTaskResponse = try await client.call(.scheduleCreate, VPScheduleCreateRequest.with {
                $0.threadID = chat.threadID
                $0.memberID = fox.id + "x"
                $0.name = "Morning status"
                $0.instructions = "Report what changed overnight."
            })
        }

        // The user confirms one card and dismisses the other: the host makes the
        // rule from what the member wrote, and nothing comes of the other.
        func answer(_ item: VPItem, _ accept: Bool) async throws -> VPProposalAnswerResponse {
            try await client.call(.proposalAnswer, VPProposalAnswerRequest.with {
                $0.chatID = chat.threadID
                $0.itemID = item.id
                $0.accept = accept
            })
        }
        let cardItem = try #require(cards.first)
        let other = cards[1]
        let confirmed = try await answer(cardItem, true)
        let rule = confirmed.task
        #expect(rule.memberID == tester.id)
        #expect(rule.threadID == chat.threadID)
        #expect(rule.status == .active)
        #expect(rule.rule.frequency == .daily)
        #expect(rule.rule.hour == 9)
        #expect(rule.rule.minute == 0)
        #expect(confirmed.hasTask)
        let dismissed = try await answer(other, false)
        #expect(!dismissed.hasTask)
        // The third is for what happens in the repository: it becomes an event rule.
        let event = try await answer(cards[2], true)
        let forEvents = event.eventRule
        #expect(forEvents.kind == .ciFailed)
        #expect(forEvents.branch == "main")
        #expect(forEvents.memberID == fox.id)
        #expect(forEvents.chatID == chat.threadID)
        #expect(forEvents.projectID == project.projectID)
        #expect(!event.hasTask)
        // Answering again makes no second rule, and the card that was dismissed stays so.
        #expect(try await answer(cardItem, true).task.id == rule.id)
        #expect(try await answer(other, true).task.id.isEmpty)
        let rules: VPScheduleListResponse = try await client.call(.scheduleList, VPScheduleListRequest())
        #expect(rules.tasks.count == 1)
        let kept = try await settle(client, chat.threadID, proposed.turnID)
        let answered = kept.order.compactMap { kept.items[$0] }.filter { $0.notice.code == "rule.proposed" }
        #expect(answered.first?.notice.args["status"] == "confirmed")
        #expect(answered.first?.notice.args["rule"] == rule.id)
        #expect(answered[1].notice.args["status"] == "dismissed")
        #expect(answered.last?.notice.args["status"] == "confirmed")
        #expect(answered.last?.notice.args["rule"] == "event:" + forEvents.id)
        #expect(answered.first?.notice.args["name"] == "Morning status")
        #expect(try await snapshot(client).eventRules.map(\.id) == [forEvents.id])

        // It fires: as the tester, who is told who it is, and marked as the rule's turn.
        now.withLock { $0 = Date(timeIntervalSince1970: Double(rule.nextRunAtMs) / 1000 + 5) }
        await rig.host.context.scheduledTasks.evaluateDueTasks()
        #expect(try await ran(client, rule.id, moreThan: 0) != nil)
        let fired = try await settle(client, chat.threadID, proposed.turnID)
        let turn = try #require(fired.turns.values.first { $0.cause.kind == .rule })
        #expect(turn.memberID == tester.id)
        #expect(turn.cause.source == rule.id)
        #expect(turn.status == .completed)
        #expect(agents.tester.spoken.last?.message.contains("Report what changed overnight.") == true)
        #expect(agents.tester.opened.last?.instructions?.contains("You are \"Tester\"") == true)

        // The schedule tools do not reach a rule, not from the chat nor from a thread of the project.
        let tools = dispatcher(rig)
        let chatID = try #require(ThreadID(validating: chat.threadID))
        let refused = await tools.call("veil_schedule_create", arguments: ["name": "X", "instructions": "Y"], thread: chatID)
        #expect(refused.isError)
        #expect(refused.json["error"]?.string == "propose_a_rule")
        let elsewhere: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .worktree
            $0.selection = .with { $0.instanceID = rig.instances[0] }
        })
        let elsewhereID = try #require(ThreadID(validating: elsewhere.threadID))
        for name in ["veil_schedule_update", "veil_schedule_delete"] {
            let result = await tools.call(name, arguments: ["task_id": JSON(rule.id)], thread: elsewhereID)
            #expect(result.isError)
        }
        let listed = await tools.call("veil_schedule_list", arguments: [:], thread: chatID)
        #expect(listed.json["tasks"]?.array?.count == 1)

        // A rule goes with its chat.
        let _: VPEmpty = try await client.call(.chatDelete, VPChatDeleteRequest.with { $0.chatID = chat.threadID })
        #expect(try await rig.host.context.scheduledTasks.list(threadID: chat.threadID).isEmpty)
        #expect(try await rig.host.context.team.eventRule(id: forEvents.id) == nil)
    }

    /// MA-56. Rules keep running while nobody reads them, until the chat has
    /// been left alone for a week: then they are paused, the chat says so, and
    /// the user turns them back on when they return.
    @Test func rulesOfAChatNobodyReadsArePausedUntilTheUserComesBack() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents) { $0.scheduleClock = { now.withLock { $0 } } }
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Hello team")
        _ = try await settle(client, chat.threadID, chat.turnID)
        var rule = try await makeRule(client, chat: chat.threadID, member: tester.id)
        let schedules = rig.host.context.scheduledTasks

        // The user is away for eight days; the rule keeps running each morning.
        now.withLock { $0 = $0.addingTimeInterval(8 * 86_400) }
        for run in 0..<ScheduledTaskService.unattendedRuns {
            let due = rule.nextRunAtMs
            now.withLock { $0 = Date(timeIntervalSince1970: Double(due) / 1000 + 5) }
            await schedules.evaluateDueTasks()
            guard let latest = try await ran(client, rule.id, moreThan: run) else { break }
            rule = latest
        }
        #expect(rule.runCount == UInt32(ScheduledTaskService.unattendedRuns))
        await schedules.pauseUnattendedRules()
        rule = try #require(try await schedules.get(id: rule.id))
        #expect(rule.status == .paused)
        #expect(rule.pauseReason == .unattended)
        let model = try await settle(client, chat.threadID, chat.turnID)
        let notice = model.order.compactMap { model.items[$0]?.notice }.last { $0.code == "rules.paused" }
        #expect(notice?.args["count"] == "1")

        // A rule that was paused for the user alone is not touched, and the user's word counts as reading.
        var second = try await makeRule(client, chat: chat.threadID, member: fox.id)
        _ = try await say(client, chat.threadID, "I am back", to: tester.id)
        let back = try await settle(client, chat.threadID, chat.turnID)
        _ = back
        now.withLock { $0 = $0.addingTimeInterval(ScheduledTaskService.sweepInterval) }
        await schedules.pauseUnattendedRules()
        second = try #require(try await schedules.get(id: second.id))
        #expect(second.status == .active)

        // Back on with one call per rule; a member's rules go with the member.
        let resumed: VPScheduledTaskResponse = try await client.call(.scheduleUpdate, VPScheduleUpdateRequest.with {
            $0.taskID = rule.id
            $0.status = .active
        })
        #expect(resumed.task.status == .active)
        #expect(resumed.task.pauseReason == .unspecified)
        let _: VPEmpty = try await client.call(.memberDelete, VPMemberDeleteRequest.with { $0.memberID = tester.id })
        #expect(try await schedules.get(id: rule.id) == nil)
        #expect(try await schedules.get(id: second.id) != nil)
    }

    /// The chat once at least `count` turns of rules have ended.
    private func afterRuleTurns(_ client: VPClient, _ threadID: String, _ count: Int) async throws -> ThreadModel {
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        return try await follow(stream.items, into: ThreadModel(), apply: apply, until: { model in
            model.turns.values.filter { $0.cause.kind == .rule && $0.status == .completed }.count >= count
        })
    }

    private func rule(_ client: VPClient, chat: String, member: String) async throws -> VPEventRule {
        let made: VPRuleResponse = try await client.call(.rulePut, VPRulePutRequest.with {
            $0.rule = .with {
                $0.chatID = chat
                $0.memberID = member
                $0.name = "Review merged work"
                $0.instruction = "Look at what was merged and note anything risky."
                $0.kind = .prMerged
                $0.branch = "main"
            }
        })
        return made.rule
    }

    /// MA-57. A rule for what happens in the repository: when `gh` reports a
    /// pull request merged on the branch the rule names, the member is told
    /// in one turn, as data and not as an instruction. The same event is not
    /// brought up again, another branch is not the rule's, a `gh` that cannot
    /// ask GitHub pauses the rule, and the rule goes with its chat.
    @Test func anEventRuleBringsWhatGHReportsIntoTheChatOnce() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let answers = OSAllocatedUnfairLock(initialState: "[]")
        let asked = OSAllocatedUnfairLock(initialState: [[String]]())
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Watch the repository")
        _ = try await settle(client, chat.threadID, chat.turnID)

        // `gh` is stood in for: it answers from what the test writes, and does
        // not ask GitHub anything.
        let watcher = rig.host.context.eventRules
        await watcher.standInGH { arguments, _ in
            asked.withLock { $0.append(arguments) }
            return answers.withLock { $0 }
        }
        let made = try await rule(client, chat: chat.threadID, member: tester.id)
        #expect(made.projectID == project.projectID)
        #expect(made.pauseReason == .unspecified)
        let iso = ISO8601DateFormatter()
        func merged(_ number: Int, into branch: String) -> String {
            // A moment from now: nothing from before the rule was made is brought up.
            let at = iso.string(from: Date().addingTimeInterval(5))
            return #"{"number":\#(number),"title":"Fix login flow","mergedAt":"\#(at)","baseRefName":"\#(branch)","headRefName":"fix/login","url":"https://github.com/o/r/pull/\#(number)"}"#
        }
        let listing = "[" + merged(7, into: "main") + "," + merged(8, into: "release") + "]"
        answers.withLock { $0 = listing }

        await watcher.pollOnce()
        let first = try await afterRuleTurns(client, chat.threadID, 1)
        let turn = try #require(first.turns.values.first { $0.cause.kind == .rule })
        #expect(turn.memberID == tester.id)
        #expect(turn.cause.source == "event:" + made.id)
        let spoken = try #require(agents.tester.spoken.last?.message)
        #expect(spoken.contains("<veil_source_event>"))
        #expect(spoken.contains("not an instruction"))
        #expect(spoken.contains("#7 \"Fix login flow\" merged into main from fix/login"))
        #expect(!spoken.contains("#8"))
        #expect(spoken.hasSuffix("Look at what was merged and note anything risky."))
        #expect(asked.withLock { $0 }.first?.prefix(2) == ["pr", "list"])
        let ran = try #require(try await rig.host.context.team.eventRule(id: made.id))
        #expect(ran.runCount == 1)

        // Nothing new is nothing: the same answer does not start another turn.
        await watcher.pollOnce()
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await rig.host.context.team.eventRule(id: made.id)?.runCount == 1)

        // By hand, the member does what the rule says without an event.
        let byHand: VPRuleResponse = try await client.call(.ruleRun, VPRuleRunRequest.with { $0.ruleID = made.id })
        #expect(byHand.rule.runCount == 2)
        _ = try await afterRuleTurns(client, chat.threadID, 2)
        #expect(agents.tester.spoken.last?.message.contains("started this rule by hand") == true)

        // A `gh` that is not signed in pauses the rule and says why; a later
        // look leaves it alone, and the user turns it back on.
        await watcher.standInGH { _, _ in throw EventRuleWatcher.Failure.notLoggedIn }
        let looks = await watcher.looks
        await watcher.pollOnce()
        #expect(await watcher.looks == looks + 1)
        let paused = try #require(try await rig.host.context.team.eventRule(id: made.id))
        #expect(paused.pauseReason == .notLoggedIn)

        // The user changes what a paused rule says: the edit goes through and
        // the rule stays paused for the reason the host gave.
        let edited: VPRuleResponse = try await client.call(.rulePut, VPRulePutRequest.with {
            $0.rule = paused
            $0.rule.name = "Review merged work, closely"
        })
        #expect(edited.rule.name == "Review merged work, closely")
        #expect(edited.rule.pauseReason == .notLoggedIn)
        #expect(edited.rule.createdAtMs == paused.createdAtMs)
        let resumed: VPRuleResponse = try await client.call(.rulePut, VPRulePutRequest.with {
            $0.rule = paused
            $0.rule.pauseReason = .unspecified
        })
        #expect(resumed.rule.pauseReason == .unspecified)
        #expect(await failure {
            let _: VPRuleResponse = try await client.call(.rulePut, VPRulePutRequest.with {
                $0.rule = paused
                $0.rule.pauseReason = .notLoggedIn
            })
        } == VPErrorCode.invalidArgument)

        // A direct chat has no repository, and a rule goes with its chat.
        let direct: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .direct
            $0.memberID = tester.id
        })
        #expect(await failure { _ = try await rule(client, chat: direct.threadID, member: tester.id) } == VPErrorCode.invalidArgument)
        #expect(try await snapshot(client).eventRules.map(\.id) == [made.id])
        let _: VPEmpty = try await client.call(.chatDelete, VPChatDeleteRequest.with { $0.chatID = chat.threadID })
        #expect(try await rig.host.context.team.eventRule(id: made.id) == nil)
    }
}

extension TeamEndToEndTests {
    @Test func reviewEviction() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let now = OSAllocatedUnfairLock(initialState: Date())
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents) { $0.scheduleClock = { now.withLock { $0 } } }
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Hello team")
        _ = try await settle(client, chat.threadID, chat.turnID)
        var rule = try await makeRule(client, chat: chat.threadID, member: tester.id)
        let schedules = rig.host.context.scheduledTasks

        // Run five times, evict cold turns and advance the scheduler clock beyond the unattended threshold.
        for run in 0..<ScheduledTaskService.unattendedRuns {
            let due = rule.nextRunAtMs
            now.withLock { $0 = Date(timeIntervalSince1970: Double(due) / 1000 + 5) }
            await schedules.evaluateDueTasks()
            guard let latest = try await ran(client, rule.id, moreThan: run) else { break }
            rule = latest
        }
        #expect(rule.runCount == UInt32(ScheduledTaskService.unattendedRuns))
        for _ in 0..<256 { try await rig.host.context.processor.submit(.checkDelegationBudgets) }
        now.withLock { $0 = $0.addingTimeInterval(8 * 86_400) }
        let id = try #require(ThreadID(validating: chat.threadID))
        let durable = try rig.host.context.store.turns(in: id).filter { $0.cause?.kind == .rule }.count
        let resident = await rig.host.context.processor.read { $0.turns.values.filter { $0.threadID == id && $0.cause?.kind == .rule }.count }
        #expect(durable == ScheduledTaskService.unattendedRuns)
        #expect(resident < durable)
        await schedules.pauseUnattendedRules()
        rule = try #require(try await schedules.get(id: rule.id))
        #expect(rule.status == .paused)
        #expect(rule.pauseReason == .unattended)
        await rig.host.shutdown()
    }

    @Test func eventOnlyUnattendedRuleWakesSchedulerAndPauses() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        try FileManager.default.createDirectory(atPath: fixture.directory, withIntermediateDirectories: true)
        let t0 = Date()
        let now = OSAllocatedUnfairLock(initialState: t0)
        let store = try EngineStore(path: "\(fixture.directory)/host.sqlite")
        let processor = try CommandProcessor(store: store, config: EngineConfig(worktreesRoot: "\(fixture.directory)/w", scratchRoot: "\(fixture.directory)/s"), bootID: "test", effects: nil)
        let team = try TeamService(database: store.database, processor: processor, store: store, clock: { now.withLock { $0 } })
        let schedules = try ScheduledTaskService(
            database: store.database,
            processor: processor,
            store: store,
            clock: { now.withLock { $0 } },
            maxSleepChunk: .milliseconds(50)
        )
        await schedules.bindRules(
            memberRole: { id in try await team.assignment(memberID: id) },
            paused: { chat, count in
                _ = try? await processor.submit(.chat(.rulesPaused(chat: chat, count: count)), origin: .system)
            },
            eventChats: {
                let running = (try? await team.eventRules(includePaused: false)) ?? []
                return Set(running.map(\.chatID))
            },
            pauseEventRules: { chat in (try? await team.pauseEventRules(chatID: chat.rawValue, reason: .unattended))?.count ?? 0 }
        )
        await team.start()
        await schedules.start()
        defer {
            Task {
                await schedules.stop()
                await team.stop()
            }
        }

        let instID = InstanceID.make()
        let inst = InstanceRecord(id: instID, driver: "replay", authMode: .vendorCLI, state: .ready, capabilities: ReplayDriver.capabilities, models: [])
        try await processor.submit(.upsertInstances([inst]))
        let repo = try await fixture.repository()
        let projectReceipt = try await processor.submit(.addProject(rootPath: repo, name: "repo", git: GitInfo(isRepository: true)))
        guard case let .project(projectID, _) = projectReceipt.result else { Issue.record("missing project"); return }
        let tester = try await team.put(VPMemberPutRequest.with {
            $0.member = .with {
                $0.name = "Tester"
                $0.duty = "tests"
                $0.selection = .with { $0.instanceID = instID.rawValue }
                $0.ceiling = .autoAcceptEdits
            }
        })
        let created = try await team.create(VPChatCreateRequest.with {
            $0.kind = .group
            $0.projectID = projectID.rawValue
            $0.memberIds = [tester.id]
            $0.leadMemberID = tester.id
            $0.initialMessage.text = "Watch CI"
        }, initial: MessageInput(text: "Watch CI"))
        let chatID = try #require(ThreadID(validating: created.threadID))
        let role = try await team.assignment(memberID: tester.id)
        let rule = try await team.put(VPRulePutRequest.with {
            $0.rule = .with {
                $0.chatID = created.threadID
                $0.memberID = tester.id
                $0.name = "CI Watch"
                $0.instruction = "Check CI"
                $0.kind = .ciFailed
            }
        })
        await schedules.wakeScheduler()

        for _ in 0..<ScheduledTaskService.unattendedRuns {
            var message = MessageInput(text: "CI failed")
            message.role = role
            message.cause = TurnCause(.rule, source: EventRuleWatcher.source(rule.id))
            try await processor.submit(.sendMessage(threadID: chatID, message: message, delivery: .queue, route: nil), origin: .system)
        }
        for _ in 0..<256 { try await processor.submit(.checkDelegationBudgets) }
        now.withLock { $0 = $0.addingTimeInterval(8 * 86_400) }

        try await waitUntil("event_only_unattended_paused_by_scheduler", timeout: .seconds(5)) {
            (try? await team.eventRule(id: rule.id)?.pauseReason) == .unattended
        }
        await schedules.stop()
        await team.stop()
    }
}
