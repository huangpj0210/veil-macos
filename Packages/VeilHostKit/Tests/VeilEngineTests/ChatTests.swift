import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

/// MA-50…MA-56. Team chats in the pure engine: every turn belongs to a
/// member, a member keeps one session per chat, tasks report back to the
/// member who delegated them, and "start fresh" makes members forget.
@Suite struct ChatTests {
    // MARK: Fixtures

    private func role(_ id: String, _ instance: InstanceID, revision: Int = 1, canDelegate: Bool = true,
                      ceiling: RuntimeMode = .autoAcceptEdits, exchangeDepth: Int? = nil) -> RoleAssignment {
        var role = RoleAssignment(id: "member:" + id, selection: .init(instance: instance), ceiling: ceiling, readOnly: false,
                                  isolated: false, instructions: "", concurrent: 1, fallback: false)
        role.member = MemberRef(id: id, name: id, revision: revision, canDelegate: canDelegate, exchangeDepth: exchangeDepth)
        return role
    }

    private func chat(_ h: inout Harness, project: ProjectID?, kind: ChatBinding.Kind = .group) throws -> ThreadID {
        var spec = NewThread(projectID: project, title: "Team", workspaceMode: .main,
                             selection: ModelSelection(instance: h.codex), runtimeMode: .fullAccess)
        spec.chat = ChatBinding(kind: kind)
        guard case let .thread(id, _) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        return id
    }

    /// A message into a chat. Without a role it is a remark on the running
    /// turn, or a message nobody routed that goes to the member who spoke last.
    @discardableResult
    private func say(_ h: inout Harness, _ chat: ThreadID, role: RoleAssignment?, _ text: String, delivery: Delivery = .queue,
                     route: ModelSelection? = nil, cause: TurnCause? = nil) throws -> TurnID {
        var message = MessageInput(text: text)
        message.role = role
        message.cause = cause
        guard case let .sent(turn, _, _) = try h.run(.sendMessage(threadID: chat, message: message, delivery: delivery, route: route)).result
        else { throw CancellationError() }
        return turn
    }

    /// Takes the launch of `turn` out of the outbox and leaves every other
    /// effect in place, so an older launch is never picked up by mistake.
    private func launch(_ h: inout Harness, _ turn: TurnID) throws -> StartTurnEffect {
        guard let effect = takeLaunch(&h, turn) else { throw CancellationError() }
        return effect
    }

    private func takeLaunch(_ h: inout Harness, _ turn: TurnID) -> StartTurnEffect? {
        for index in h.outbox.indices {
            guard case let .startTurn(effect) = h.outbox[index].effect, effect.turnID == turn else { continue }
            h.outbox.remove(at: index)
            return effect
        }
        return nil
    }

    /// Opens the session (unless the test took the launch to look at it),
    /// starts the turn and, unless told otherwise, finishes it.
    private func run(_ h: inout Harness, _ thread: ThreadID, _ turn: TurnID, native: String, complete: Bool = true) throws {
        _ = takeLaunch(&h, turn)
        try h.agent(thread, turn, .sessionReady(nativeSessionID: native), .turnStarted(nativeTurnID: native + "-turn"))
        if complete {
            try h.agent(thread, turn, .turnCompleted(.completed))
            try h.run(.checkpointCaptured(threadID: thread, turnID: turn, phase: .after, ref: "refs/veil/after", stats: nil), origin: .system)
        }
    }

    @discardableResult
    private func delegate(_ h: inout Harness, from parent: ThreadID, source: TurnID, role: RoleAssignment, returnTo: RoleAssignment?,
                          isolated: Bool, question: Bool = false, defaultBudget: Bool = false) throws -> (ThreadID, TurnID) {
        var role = role
        role.isolated = isolated
        var job = Delegation.teamTask(parent: parent, source: source, role: role,
                                      maxSeconds: defaultBudget ? nil : 600, maxTokens: defaultBudget ? nil : 500)
        job.returnTo = returnTo
        job.question = question
        var spec = NewThread(projectID: h.thread(parent).projectID, title: "Task", workspaceMode: isolated ? .worktree : .main,
                             selection: role.selection, runtimeMode: role.ceiling, initialMessage: MessageInput(text: "Do it"))
        spec.delegation = job
        guard case let .thread(id, turn?) = try h.run(.delegate(spec, maxDepth: 2, maxFanout: 4), origin: .agent(parent)).result
        else { throw CancellationError() }
        return (id, turn)
    }

    /// The error code a command fails with, or nil when it succeeds.
    private func code(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch let error as DomainError { return error.code } catch { return nil }
    }

    // MARK: Sessions

    @Test func queuedPresenceBelongsToNextMemberWithoutDisplacingAnActiveSpeaker() throws {
        var h = Harness(globalConcurrency: 1)
        let project = try h.addProject(git: false)
        let room = try chat(&h, project: project)
        let other = try chat(&h, project: project)
        let previous = try say(&h, room, role: role("previous", h.codex), "First")
        try run(&h, room, previous, native: "first")
        let busy = try say(&h, other, role: role("busy", h.codex), "Hold")
        try run(&h, other, busy, native: "busy", complete: false)
        let waiting = try say(&h, room, role: role("next", h.codex), "Wait for slot")
        #expect(h.thread(room).status == .queued)
        #expect(h.thread(room).lastMemberID == "next")
        #expect(h.turn(waiting).status == .queued)
        _ = try say(&h, other, role: role("later", h.codex), "Next up")
        #expect(h.thread(other).lastMemberID == "busy")
    }

    @Test func membersOnOneInstanceKeepASessionEach() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let lead = role("lead", h.codex), tester = role("tester", h.codex)

        // A first turn needs no handoff and leaves no divider or "role selected" row.
        let first = try say(&h, chat, role: lead, "Plan the release")
        let opening = try launch(&h, first)
        #expect(opening.member == lead.member)
        #expect(opening.handoff == nil)
        // The host reads a member's instructions when it opens the session: nothing is left blank here.
        #expect(opening.systemInstructions == nil)
        let rows = h.state.items.values.filter { $0.threadID == chat }
        #expect(rows.map(\.kind) == [.userMessage])
        #expect(h.turn(first).cause == nil)
        let leadSession = h.session(of: first)
        #expect(h.state.sessions[leadSession]?.memberID == "lead")
        // A chat has no session of its own.
        #expect(h.thread(chat).activeSessionID == nil)
        try run(&h, chat, first, native: "lead-1")
        #expect(h.state.sessions[leadSession]?.lastSyncedTurnOrdinal == 1)
        // Clients read who speaks for the chat from the thread itself.
        #expect(h.thread(chat).lastMemberID == "lead")

        // Another member gets its own session and is told the whole conversation so far.
        let second = try say(&h, chat, role: tester, "Check the plan", cause: TurnCause(.mention))
        let openingTester = try launch(&h, second)
        #expect(openingTester.member == tester.member)
        #expect(openingTester.handoff?.resumed == false)
        #expect(openingTester.handoff?.afterTurnOrdinal == 0)
        #expect(h.session(of: second) != leadSession)
        #expect(h.state.sessions[h.session(of: second)]?.memberID == "tester")
        #expect(h.turn(second).cause?.kind == .mention)
        try run(&h, chat, second, native: "tester-1")
        #expect(h.state.sessions[leadSession]?.lastSyncedTurnOrdinal == 1)
        #expect(h.thread(chat).lastMemberID == "tester")

        // The lead returns on its own session and is only told what it missed.
        let third = try say(&h, chat, role: lead, "Go on")
        let resumed = try launch(&h, third)
        #expect(h.session(of: third) == leadSession)
        #expect(resumed.resumeNativeSessionID == "lead-1")
        #expect(resumed.handoff?.resumed == true)
        #expect(resumed.handoff?.afterTurnOrdinal == 1)
    }

    @Test func aLowerCeilingAndAFallbackKeepTheSessionANewHandbookDoesNot() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let lead = role("lead", h.codex)
        let first = try say(&h, chat, role: lead, "Hello")
        try run(&h, chat, first, native: "lead-1")
        let session = h.session(of: first)

        // A lower ceiling runs on the same session, at the new mode.
        let capped = role("lead", h.codex, ceiling: .supervised)
        let second = try say(&h, chat, role: capped, "Be careful")
        #expect(h.session(of: second) == session)
        #expect(try launch(&h, second).runtimeMode == .supervised)
        try run(&h, chat, second, native: "lead-1")
        // Later approvals of the session follow the member's current ceiling.
        #expect(h.state.sessions[session]?.roleBinding == capped)

        // A fallback to another agent opens a session there; the first one waits.
        var away = role("lead", h.kiro, ceiling: .supervised)
        away.fallback = true
        let third = try say(&h, chat, role: away, "Fallback")
        try run(&h, chat, third, native: "lead-kiro")
        #expect(h.session(of: third) != session)
        #expect(h.state.sessions[session]?.status == .parked)

        // Back on the first agent, the member resumes and hears what it missed.
        let fourth = try say(&h, chat, role: lead, "Back")
        let resumed = try launch(&h, fourth)
        #expect(h.session(of: fourth) == session)
        #expect(resumed.resumeNativeSessionID == "lead-1")
        #expect(resumed.handoff?.afterTurnOrdinal == 2)
        try run(&h, chat, fourth, native: "lead-1")

        // New standing instructions start another session and retire the earlier ones.
        let edited = role("lead", h.codex, revision: 2)
        let fifth = try say(&h, chat, role: edited, "I changed my handbook")
        #expect(h.session(of: fifth) != session)
        #expect(try launch(&h, fifth).handoff?.resumed == false)
        #expect(h.state.sessions[session]?.status == .closed)
        #expect(h.state.sessions.values.filter { $0.memberID == "lead" && $0.status != .closed }.map(\.memberRevision) == [2])
    }

    @Test func onlyTheHostCanTightenAnUnstartedMemberTurnAndItsApprovals() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let lead = role("lead", h.codex)
        let turn = try say(&h, chat, role: lead, "Start")
        let session = try #require(h.turn(turn).sessionID)
        let restrict = Command.chat(.restrictMemberTurn(turn: turn, ceiling: .supervised, canDelegate: false))
        #expect(code { try h.run(restrict) } == VPErrorCode.notAuthorized)
        #expect(code { try h.run(restrict, origin: .agent(chat)) } == VPErrorCode.notAuthorized)
        #expect(h.turn(turn).role == lead)
        try h.run(restrict, origin: .system)
        try h.run(.chat(.restrictMemberTurn(turn: turn, ceiling: .fullAccess, canDelegate: true)), origin: .system)
        let limited = role("lead", h.codex, canDelegate: false, ceiling: .supervised)
        #expect(h.turn(turn).role == limited)
        #expect(h.state.sessions[session]?.roleBinding == limited)
        try run(&h, chat, turn, native: "lead", complete: false)
        #expect(code { try h.run(restrict, origin: .system) } == VPErrorCode.notAuthorized)
    }

    @Test func aMemberSpeaksInSeveralChatsAtOnce() throws {
        var h = Harness()
        let first = try h.addProject(git: false)
        let second = try h.addProject(git: false, path: "/Users/me/src/other")
        let lead = role("lead", h.codex)
        let work = try chat(&h, project: first)
        let side = try chat(&h, project: second)
        let here = try say(&h, work, role: lead, "One")
        let there = try say(&h, side, role: lead, "Two")
        #expect(try launch(&h, here).member == lead.member)
        #expect(try launch(&h, there).member == lead.member)
        #expect(h.turn(here).status == .starting)
        #expect(h.turn(there).status == .starting)
        #expect(h.session(of: here) != h.session(of: there))
    }

    @Test func aMembersSessionIsKeptAsLongAsAConversation() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let first = try say(&h, chat, role: role("lead", h.codex), "Hello")
        try run(&h, chat, first, native: "lead-1")
        let session = h.session(of: first)
        #expect(h.state.sessions[session]?.status == .parked)

        // Five minutes of quiet would end a one-off parked session.
        let now = h.clock
        try h.run(.reapIdleSessions(activeCutoff: now.addingTimeInterval(-900), parkedCutoff: now.addingTimeInterval(-300)), origin: .system)
        #expect(h.state.liveSessions.contains(session))
        try h.run(.reapIdleSessions(activeCutoff: now.addingTimeInterval(60), parkedCutoff: now.addingTimeInterval(60)), origin: .system)
        #expect(!h.state.liveSessions.contains(session))
        #expect(h.takeOutbox().contains(where: { $0.name == "closeSession" }))

        // The next message resumes it.
        let second = try say(&h, chat, role: role("lead", h.codex), "Still there?")
        #expect(h.session(of: second) == session)
        #expect(try launch(&h, second).resumeNativeSessionID == "lead-1")
    }

    // MARK: Tasks

    @Test func explicitTeamCapsOverrideTheirDefaultsIndependently() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let group = try chat(&h, project: project)
        let lead = role("lead", h.codex)
        let source = try say(&h, group, role: lead, "Review")
        let time = Delegation.teamTask(parent: group, source: source, role: lead, maxSeconds: 1_800, maxTokens: nil)
        let tokens = Delegation.teamTask(parent: group, source: source, role: lead, maxSeconds: nil, maxTokens: 200_000)
        let usage = Usage(inputTokens: 200_000, cachedInputTokens: 195_000, outputTokens: 1_000)
        #expect(time.requestWait == nil)
        #expect(!time.reachedTokenLimit(usage))
        #expect(tokens.requestWait != nil)
        #expect(tokens.reachedTokenLimit(usage))
        let invalid = Usage(inputTokens: 200_000, cachedInputTokens: 200_001, outputTokens: 0)
        #expect(time.reachedTokenLimit(invalid))
        #expect(time.reachedTokenLimit(Usage(inputTokens: .max, outputTokens: 1)))
    }

    @Test func repeatedCachedHistoryDoesNotExhaustTheDefaultTeamBudget() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let group = try chat(&h, project: project)
        let lead = role("lead", h.codex)
        let source = try say(&h, group, role: lead, "Review")
        try run(&h, group, source, native: "lead", complete: false)
        let (task, turn) = try delegate(&h, from: group, source: source, role: role("reviewer", h.codex),
                                        returnTo: lead, isolated: false, defaultBudget: true)
        try run(&h, task, turn, native: "review", complete: false)
        let usage = Usage(inputTokens: 225_684, cachedInputTokens: 190_720, outputTokens: 1_583, reasoningTokens: 682)
        try h.agent(task, turn, .usageUpdated(usage))
        #expect(h.turn(turn).usage == usage)
        #expect(!h.takeOutbox().contains { $0.name == "interruptTurn" })
        #expect(h.thread(task).delegation?.limitReason == nil)
        try h.agent(task, turn, .usageUpdated(Usage(inputTokens: 398_000, cachedInputTokens: 200_000, outputTokens: 1_999)))
        #expect(!h.takeOutbox().contains { $0.name == "interruptTurn" })
        try h.agent(task, turn, .usageUpdated(Usage(inputTokens: 398_000, cachedInputTokens: 200_000, outputTokens: 2_000)))
        #expect(h.thread(task).delegation?.limitReason == "role.tokens")
        #expect(h.takeOutbox().map(\.name) == ["interruptTurn"])
    }

    @Test(arguments: [false, true])
    func onlyTheDefaultClockPausesForOverlappingApprovals(defaultBudget: Bool) throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let group = try chat(&h, project: project)
        let lead = role("lead", h.codex)
        let source = try say(&h, group, role: lead, "Review")
        try run(&h, group, source, native: "lead", complete: false)
        let (task, turn) = try delegate(&h, from: group, source: source, role: role("reviewer", h.codex),
                                        returnTo: lead, isolated: false, defaultBudget: defaultBudget)
        try run(&h, task, turn, native: "review", complete: false)
        let start = try #require(h.turn(turn).startedAt)
        h.clock = start.addingTimeInterval(99)
        try h.agent(task, turn, .requestOpened(.init(nativeID: "first", kind: .commandApproval, command: "make check")))
        h.clock.addTimeInterval(900)
        try h.agent(task, turn, .requestOpened(.init(nativeID: "second", kind: .commandApproval, command: "make test")))
        h.clock.addTimeInterval(900)
        #expect(h.state.delegationDue(at: h.clock) == !defaultBudget)
        try h.run(.checkDelegationBudgets, origin: .system)
        if !defaultBudget {
            #expect(h.thread(task).delegation?.limitReason == "role.timeout")
            return
        }
        #expect(h.thread(task).delegation?.limitReason == nil)
        try h.agent(task, turn, .requestWithdrawn(nativeRequestID: "first"))
        h.clock.addTimeInterval(200)
        try h.agent(task, turn, .usageUpdated(Usage(inputTokens: 1, outputTokens: 1)))
        #expect(h.thread(task).delegation?.limitReason == nil)
        let approval = try #require(h.state.openRequests(presentedIn: group).first)
        try h.run(.respondToRequest(requestID: approval.id, decision: .init(kind: .accept)))
        // The first 100 seconds of work count. Time waiting on both requests counts only once.
        h.clock.addTimeInterval(1_699)
        #expect(!h.state.delegationDue(at: h.clock))
        #expect(h.state.delegationDue(at: h.clock.addingTimeInterval(1)))
        try h.run(.checkDelegationBudgets, origin: .system)
        #expect(h.thread(task).delegation?.limitReason == "role.timeout")
    }

    @Test func aTaskWaitingOnTheGroupIsNotFinishedAndCountsOnlyOnce() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let group = try chat(&h, project: project)
        let lead = role("lead", h.codex)
        let source = try say(&h, group, role: lead, "Review")
        try run(&h, group, source, native: "lead", complete: false)
        let (task, turn) = try delegate(&h, from: group, source: source, role: role("reviewer", h.codex),
                                        returnTo: lead, isolated: false)
        try run(&h, task, turn, native: "review", complete: false)
        try h.agent(task, turn, .requestOpened(.init(nativeID: "check", kind: .commandApproval, command: "make check")))
        let approval = try #require(h.state.openRequests(presentedIn: group).first)
        #expect(h.thread(task).status == .waitingApproval)
        #expect(h.thread(group).status == .waitingApproval)
        #expect(h.state.counts.needsYou == 1)
        try h.run(.respondToRequest(requestID: approval.id, decision: .init(kind: .accept)))
        #expect(h.thread(task).status == .running)
        #expect(h.state.counts.needsYou == 0)

        try h.agent(task, turn, .usageUpdated(Usage(inputTokens: 480, cachedInputTokens: 460, outputTokens: 20)),
                    .turnCompleted(.interrupted))
        let gate = try #require(h.state.openRequests(presentedIn: group).first)
        #expect(gate.reason == "role.tokens")
        #expect(gate.paths.first == "reviewer")
        #expect(gate.sourceLabel == "Task")
        #expect(h.thread(task).status == .waitingApproval)
        #expect(h.state.counts.needsYou == 1)
        // A previous build stored the interrupted child as idle while its gate stayed open.
        h.state.threads[task]?.status = .idle
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.thread(task).status == .waitingApproval)
        #expect(h.state.openRequests(presentedIn: group).map(\.id) == [gate.id])
        try h.run(.respondToRequest(requestID: gate.id, decision: .init(kind: .accept)))
        let next = try #require(h.thread(task).activeTurnID)
        #expect(h.turn(next).role?.member?.id == "reviewer")
        #expect(h.thread(task).delegation?.limitRequest == nil)
        try run(&h, task, next, native: "review")
        #expect(h.thread(task).delegation?.returned == true)
        #expect(h.state.turns.values.filter { $0.cause?.kind == .delegationReturn }.count == 1)
    }

    @Test func aMembersTaskReportsBackToThatMember() throws {
        var h = Harness()
        let project = try h.addProject(git: true)
        let chat = try chat(&h, project: project)
        let lead = role("lead", h.codex), tester = role("tester", h.codex), developer = role("developer", h.codex)
        let asking = try say(&h, chat, role: tester, "Developer, fix the login bug")
        let testerSession = h.session(of: asking)
        try run(&h, chat, asking, native: "tester-1", complete: false)

        // A member hands on no more permission than it has, and only it may receive the result.
        #expect(code {
            try delegate(&h, from: chat, source: asking, role: role("developer", h.codex, ceiling: .fullAccess),
                         returnTo: tester, isolated: true)
        } == VPErrorCode.notAuthorized)
        #expect(code { try delegate(&h, from: chat, source: asking, role: developer, returnTo: lead, isolated: true) } == VPErrorCode.threadCannotRun)
        #expect(code { try delegate(&h, from: chat, source: asking, role: developer, returnTo: nil, isolated: true) } == VPErrorCode.threadCannotRun)

        let (task, queued) = try delegate(&h, from: chat, source: asking, role: developer, returnTo: tester, isolated: true)
        #expect(h.turn(queued).status == .queued)
        // The chat's own turn left its "before" checkpoint behind: look for the preparation, not the first effect.
        let preparation = try #require(h.takeOutbox().compactMap { effect -> PrepareWorkspaceEffect? in
            if case let .prepareWorkspace(value) = effect { return value }
            return nil
        }.first)
        #expect(preparation.parentPath == h.thread(chat).workspace.path)
        let folder = "/Users/me/.veil/worktrees/task"
        try h.run(.workspacePrepared(threadID: task, result: .success(PreparedWorkspace(path: folder, branch: "veil/task", isGit: true, baseCheckpoint: "refs/veil/base"))),
                  origin: .system)
        let opening = try launch(&h, queued)
        #expect(opening.member == developer.member)
        #expect(h.thread(task).chat == nil)
        try run(&h, task, queued, native: "developer-1")
        #expect(h.thread(task).workspace.path == folder)

        // The task ran as the developer; its result is queued for the tester, not the thread's own agent.
        #expect(h.thread(task).delegation?.returned == true)
        let reported = try #require(h.thread(chat).queuedTurnIDs.first)
        #expect(h.turn(reported).role == tester)
        #expect(h.turn(reported).cause == TurnCause(.delegationReturn, source: task.rawValue))
        #expect(h.turn(reported).pendingInput.first?.threadRefs == [task])
        #expect(h.state.items[h.turn(reported).inputItemIDs[0]]?.notice?.code == "role.returned")

        // A second task from the same turn. The tester then leaves: what is still running reports to the lead.
        let (second, secondTurn) = try delegate(&h, from: chat, source: asking, role: developer, returnTo: tester, isolated: false)
        _ = try launch(&h, secondTurn)
        let plain = RoleAssignment(id: "verify", selection: .init(instance: h.codex), ceiling: .supervised, readOnly: false, isolated: false,
                                   instructions: "Review", concurrent: 1, fallback: false)
        #expect(code { try h.run(.chat(.rebindReturns(chat: chat, memberID: "tester", role: plain))) } == VPErrorCode.invalidArgument)
        #expect(code { try h.run(.chat(.rebindReturns(chat: chat, memberID: "tester", role: nil)), origin: .agent(chat)) } == VPErrorCode.notAuthorized)
        try h.run(.chat(.rebindReturns(chat: chat, memberID: "tester", role: lead)))
        #expect(h.thread(second).delegation?.returnTo == lead)
        // One that already reported keeps its record.
        #expect(h.thread(task).delegation?.returnTo == tester)

        // The tester's turn ends and the first result continues as the tester, on the tester's session.
        try h.agent(chat, asking, .turnCompleted(.completed))
        try h.run(.checkpointCaptured(threadID: chat, turnID: asking, phase: .after, ref: "refs/veil/after", stats: nil), origin: .system)
        #expect(h.thread(chat).activeTurnID == reported)
        #expect(h.session(of: reported) == testerSession)

        try h.agent(second, secondTurn, .sessionReady(nativeSessionID: "developer-2"), .turnStarted(nativeTurnID: "d2"), .turnCompleted(.completed))
        try h.run(.checkpointCaptured(threadID: second, turnID: secondTurn, phase: .after, ref: "refs/veil/after", stats: nil), origin: .system)
        let handedOver = try #require(h.thread(chat).queuedTurnIDs.first)
        #expect(h.turn(handedOver).role == lead)
        #expect(h.turn(handedOver).cause?.kind == .delegationReturn)
    }

    @Test func anUndeliverableTaskDoesNotWakeTheLastSpeaker() throws {
        var h = Harness()
        let project = try h.addProject(git: true)
        let chat = try chat(&h, project: project)
        let lead = role("lead", h.codex), developer = role("developer", h.codex)
        let asking = try say(&h, chat, role: lead, "Check this")
        try run(&h, chat, asking, native: "lead", complete: false)
        let (child, turn) = try delegate(&h, from: chat, source: asking, role: developer, returnTo: lead, isolated: false)
        try h.run(.chat(.rebindReturns(chat: chat, memberID: "lead", role: nil)), origin: .system)
        try run(&h, child, turn, native: "developer")
        #expect(h.thread(child).delegation?.returned == true)
        #expect(h.thread(chat).queuedTurnIDs.isEmpty)
        #expect(h.state.items.values.contains { $0.threadID == chat && $0.notice?.code == "role.delivery_failed" })
    }

    @Test func anAnswerToAnotherMemberOnlyAnswers() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let asking = try say(&h, chat, role: role("lead", h.codex), "Reviewer, is this safe?")
        try run(&h, chat, asking, native: "lead-1", complete: false)
        let reviewer = role("reviewer", h.codex, exchangeDepth: 1)
        let (answer, answerTurn) = try delegate(&h, from: chat, source: asking, role: reviewer, returnTo: nil, isolated: false, question: true)
        #expect(h.thread(answer).delegation?.question == true)
        #expect(h.session(of: answerTurn) != h.session(of: asking))
        try h.agent(answer, answerTurn, .sessionReady(nativeSessionID: "reviewer-1"), .turnStarted(nativeTurnID: "q1"))

        // The reviewer cannot pass the question on or hand out a task.
        #expect(code { try delegate(&h, from: answer, source: answerTurn, role: role("tester", h.codex), returnTo: nil, isolated: false) } == VPErrorCode.threadCannotRun)
        // A question is answered as a tool result: it never names a recipient in the chat.
        #expect(code {
            try delegate(&h, from: chat, source: asking, role: reviewer, returnTo: role("lead", h.codex), isolated: false, question: true)
        } == VPErrorCode.threadCannotRun)
        try h.agent(answer, answerTurn, .turnCompleted(.completed))
        #expect(h.thread(answer).delegation?.returned == true)
        #expect(h.thread(chat).queuedTurnIDs.isEmpty)
        #expect(h.thread(chat).activeTurnID == asking)

        // A member that may not delegate may not ask either.
        let other = try self.chat(&h, project: project)
        let quiet = try say(&h, other, role: role("lead", h.codex, canDelegate: false), "Just talk")
        #expect(code { try delegate(&h, from: other, source: quiet, role: reviewer, returnTo: nil, isolated: false, question: true) } == VPErrorCode.threadCannotRun)
    }

    // MARK: Start fresh

    @Test func startFreshMakesMembersForgetTheConversationAndNothingElse() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let lead = role("lead", h.codex), tester = role("tester", h.codex)
        let first = try say(&h, chat, role: lead, "Old topic")
        let leadSession = h.session(of: first)
        try run(&h, chat, first, native: "lead-1")
        let second = try say(&h, chat, role: tester, "More about it")
        let testerSession = h.session(of: second)
        try run(&h, chat, second, native: "tester-1")
        let third = try say(&h, chat, role: lead, "Even more")
        #expect(try launch(&h, third).handoff?.resumed == true)
        try run(&h, chat, third, native: "lead-1")
        let rows = h.state.items.values.filter { $0.threadID == chat }.count

        try h.run(.chat(.reset(chat)))
        #expect(h.state.sessions[leadSession]?.status == .closed)
        #expect(h.state.sessions[testerSession]?.status == .closed)
        #expect(h.state.sessions[leadSession]?.nativeSessionID == nil)
        #expect(h.takeOutbox().filter { $0.name == "closeSession" }.count == 2)
        let marker = try #require(h.state.items.values.first { $0.threadID == chat && $0.notice?.code == "chat.reset" })
        #expect(h.thread(chat).chat?.resetOrdinal == marker.ordinal)
        #expect(h.thread(chat).chat?.resetTurnOrdinal == 3)
        // The timeline is the user's to keep; only the members start over.
        #expect(h.state.items.values.filter { $0.threadID == chat }.count == rows + 1)

        // A member who has not spoken yet needs no handoff.
        let fresh = try say(&h, chat, role: role("reviewer", h.codex), "New topic")
        #expect(try launch(&h, fresh).handoff == nil)
        try run(&h, chat, fresh, native: "reviewer-1")
        // One who spoke before starts a new session, told only what came after.
        let after = try say(&h, chat, role: lead, "Going on")
        let restart = try launch(&h, after)
        #expect(h.session(of: after) != leadSession)
        #expect(restart.resumeNativeSessionID == nil)
        #expect(restart.handoff?.resumed == false)
        #expect(restart.handoff?.afterTurnOrdinal == 3)
        #expect(restart.handoff?.afterOrdinal == marker.ordinal)
        try run(&h, chat, after, native: "lead-2")
    }

    @Test func startFreshWaitsForTheRunningTurnAndIsForChatsOnly() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let busy = try say(&h, chat, role: role("lead", h.codex), "Working")
        #expect(code { try h.run(.chat(.reset(chat))) } == VPErrorCode.threadBusy)
        #expect(code { try h.run(.chat(.reset(chat)), origin: .agent(ThreadID.make())) } == VPErrorCode.notAuthorized)
        try run(&h, chat, busy, native: "lead-1")
        let (ordinary, _) = try h.createThread(project: project, message: nil)
        #expect(code { try h.run(.chat(.reset(ordinary))) } == VPErrorCode.invalidArgument)
    }

    @Test func aDirectChatIsOneMembersOwnConversation() throws {
        var h = Harness()
        let direct = try chat(&h, project: nil, kind: .direct)
        guard case let .prepareWorkspace(preparation)? = h.takeOutbox().first, let folder = preparation.path else { throw CancellationError() }
        try h.run(.workspacePrepared(threadID: direct, result: .success(PreparedWorkspace(path: folder, branch: nil, isGit: false, baseCheckpoint: nil))),
                  origin: .system)
        let bot = role("assistant", h.codex)
        let first = try say(&h, direct, role: bot, "What is on my plate?", cause: TurnCause(.user))
        #expect(try launch(&h, first).handoff == nil)
        try run(&h, direct, first, native: "bot-1")

        // "Start fresh" begins a new conversation in the same place: the member keeps its files.
        try h.run(.chat(.reset(direct)))
        let second = try say(&h, direct, role: bot, "Remind me tomorrow", cause: TurnCause(.user))
        #expect(h.session(of: second) != h.session(of: first))
        #expect(try launch(&h, second).handoff == nil)
        #expect(h.thread(direct).workspace.path == folder)
    }

    // MARK: What a chat refuses

    @Test func aChatOnlyRunsMemberTurnsAndTakesNoThreadSettings() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let chat = try chat(&h, project: project)
        let lead = role("lead", h.codex)
        let plain = RoleAssignment(id: "verify", selection: .init(instance: h.codex), ceiling: .supervised, readOnly: false, isolated: false,
                                   instructions: "Review", concurrent: 1, fallback: false)

        // Nobody has spoken yet, so there is nobody to answer.
        #expect(code { try say(&h, chat, role: nil, "Hello") } == VPErrorCode.invalidArgument)
        #expect(code { try say(&h, chat, role: plain, "Hello") } == VPErrorCode.invalidArgument)
        #expect(code { try say(&h, chat, role: lead, "Hello", route: ModelSelection(instance: h.kiro)) } == VPErrorCode.invalidArgument)
        #expect(h.thread(chat).queuedTurnIDs.isEmpty)

        let first = try say(&h, chat, role: lead, "Hello")
        try run(&h, chat, first, native: "lead-1", complete: false)
        // A remark on the running turn reaches the member who is speaking.
        #expect(try say(&h, chat, role: nil, "And quickly", delivery: .steer) == first)
        try h.agent(chat, first, .turnCompleted(.completed))
        // A message nobody routed (a timer, a handback) goes to the member who spoke last.
        let followUp = try say(&h, chat, role: nil, "The timer you asked for fired")
        #expect(h.turn(followUp).role == lead)
        try run(&h, chat, followUp, native: "lead-1")

        // Members bring their own model and permission: a chat follows its lead's agent, nothing else.
        try h.run(.setSelection(threadID: chat, selection: ModelSelection(instance: h.kiro), runtimeMode: nil, workMode: nil))
        #expect(h.thread(chat).selection.instance == h.kiro)
        #expect(code { try h.run(.setSelection(threadID: chat, selection: nil, runtimeMode: .supervised, workMode: nil)) } == VPErrorCode.notAuthorized)
        #expect(code { try h.run(.setSelection(threadID: chat, selection: nil, runtimeMode: nil, workMode: .orchestrated)) } == VPErrorCode.notAuthorized)
        #expect(code { try h.run(.configureOrchestration(chat, .orchestrated, nil, "Use roles")) } == VPErrorCode.notAuthorized)
        #expect(h.thread(chat).runtimeMode == .fullAccess)
        #expect(h.thread(chat).workMode == .direct)
    }

    @Test func aChatIsCreatedByALocalClientAndIsNeverAForkOrChild() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (ordinary, _) = try h.createThread(project: project, message: nil)
        #expect(h.thread(ordinary).chat == nil)
        var spec = NewThread(projectID: project, workspaceMode: .main, selection: ModelSelection(instance: h.codex))
        spec.chat = ChatBinding(kind: .group)
        #expect(code { try h.run(.createThread(spec), origin: .agent(ThreadID.make())) } == VPErrorCode.notAuthorized)
        #expect(code { try h.run(.createThread(spec), origin: .agent(ordinary)) } == VPErrorCode.notAuthorized)
        spec.forkedFromThreadID = ordinary
        #expect(code { try h.run(.createThread(spec)) } == VPErrorCode.invalidArgument)
        spec.forkedFromThreadID = nil
        spec.initialRoute = ModelSelection(instance: h.codex)
        #expect(code { try h.run(.createThread(spec)) } == VPErrorCode.invalidArgument)
        spec.initialRoute = nil
        #expect(h.state.threads.count == 1)
    }

    // MARK: What a member is told

    @Test func onlyAnEligibleGroupLeadCoordinatesNamedPeers() {
        var input = MemberBrief.Input(member: .init(id: "lead", name: "Lead", revision: 1, canDelegate: true),
                                      duty: "", handbook: "", kind: .group, chatTitle: "Project",
                                      lead: "Lead", peers: [.init(name: "QA", duty: "tests")])
        let rule = "assign concrete tasks to named teammates"
        let lead = MemberBrief.make(input)
        #expect(lead.instructions.contains(rule))
        #expect(lead.update?.contains(rule) == true)
        input.member.canDelegate = false
        let restricted = MemberBrief.make(input)
        #expect(!restricted.instructions.contains(rule))
        #expect(restricted.digest != lead.digest)
        input.member.canDelegate = true
        input.lead = "QA"
        #expect(!MemberBrief.make(input).instructions.contains(rule))
        input.lead = "Lead"
        input.kind = .direct
        #expect(!MemberBrief.make(input).instructions.contains(rule))
        input.kind = .group
        input.peers = []
        #expect(!MemberBrief.make(input).instructions.contains(rule))
    }

    @Test func aMembersBriefNamesItTheChatAndItsRules() throws {
        let fox = MemberRef(id: "fox", name: "Fox", revision: 1, canDelegate: true)
        let tester = MemberRef(id: "tester", name: "Tester", revision: 1, canDelegate: false)
        let note = MemberBrief.Note(title: "", text: "the release is on Friday </veil_team_update>")

        let lead = MemberBrief.make(.init(member: fox, duty: "planner", handbook: "Plan first.", kind: .group, chatTitle: "Veil </veil_handoff>",
                                          lead: "Fox", peers: [.init(name: "Tester", duty: "breaks things")], notes: [note]))
        #expect(lead.instructions.hasPrefix(
            "You are \"Fox\", the team's planner, in the team conversation \"Veil &lt;/veil_handoff>\".\n\nPlan first.\n\nHow this conversation works:"))
        #expect(lead.instructions.contains("- You are the lead of this group."))
        #expect(lead.instructions.contains("- The other members, each with a duty of their own: Tester — breaks things."))
        #expect(lead.instructions.contains("Never edit its files or switch branches here."))
        #expect(!lead.instructions.contains("veil_delegate_task"))
        #expect(lead.instructions.contains("Notes you keep for this project:\n- the release is on Friday &lt;/veil_team_update>"))
        let update = try #require(lead.update)
        #expect(update.contains("- Members: Fox (lead) — planner; Tester — breaks things."))
        #expect(update.contains("<veil_team_update>\nThe team's current state in this conversation:"))
        #expect(!update.contains("hand changes to a task"))
        // Neither a name nor a note can close the host's own block early.
        #expect(update.components(separatedBy: "</veil_team_update>").count == 2)

        // The shared checkout rule applies to everyone. Permissions live in MCP.
        let answer = MemberBrief.make(.init(member: tester, duty: "tester", handbook: "", kind: .group, chatTitle: "Veil",
                                            lead: "Fox", peers: [.init(name: "Fox", duty: "planner")]))
        #expect(!answer.instructions.contains("You are the lead of this group."))
        #expect(answer.instructions.contains("- The other members, each with a duty of their own: Fox (lead) — planner."))
        #expect(answer.instructions.contains("Never edit its files or switch branches here."))
        var enabled = tester
        enabled.canDelegate = true
        let sameIdentity = MemberBrief.make(.init(member: enabled, duty: "tester", handbook: "", kind: .group, chatTitle: "Veil",
                                                  lead: "Fox", peers: [.init(name: "Fox", duty: "planner")]))
        #expect(answer.instructions == sameIdentity.instructions)
        #expect(answer.update?.contains("- Members: Tester — tester; Fox (lead) — planner.") == true)
        #expect(answer.digest == MemberBrief.make(.init(member: tester, duty: "tester", handbook: "", kind: .group, chatTitle: "Veil",
                                                        lead: "Fox", peers: [.init(name: "Fox", duty: "planner")])).digest)
        #expect(answer.digest != lead.digest)

        // A direct chat has nobody else in it, and a folder of the member's own.
        let direct = MemberBrief.make(.init(member: fox, duty: "assistant", handbook: "Keep it short.", kind: .direct, chatTitle: "Fox", peers: []))
        #expect(direct.instructions.contains("You are \"Fox\", the team's assistant, in a direct conversation with the user."))
        #expect(direct.instructions.contains("- Every message in this conversation is for you. Your workspace is a private scratch folder:"))
        #expect(!direct.instructions.contains("The other members"))
        #expect(direct.update == nil)

        // Notes never crowd out the conversation.
        let long = MemberBrief.make(.init(member: fox, duty: "", handbook: "", kind: .direct, chatTitle: "Fox", peers: [],
                                          notes: [.init(title: "", text: String(repeating: "x", count: MemberBrief.noteLimit + 1))]))
        #expect(!long.instructions.contains("Notes you keep"))
        #expect(long.update == nil)
    }

    @Test func aHandoffInAChatNamesTheMembersWhoSpoke() {
        let thread = ThreadID("thr_01jf3q6z9ve2s8x4tqk5m7c0bd")
        let foxTurn = TurnID("trn_01jf3q6z9ve2s8x4tqk5m7c0b1"), testerTurn = TurnID("trn_01jf3q6z9ve2s8x4tqk5m7c0b2")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func entry(_ ordinal: UInt64, _ kind: ItemKind, _ turn: TurnID, _ text: String) -> Handoff.Entry {
            let item = ItemRecord(id: ItemID("itm_\(ordinal)"), threadID: thread, turnID: turn, ordinal: ordinal, kind: kind, status: .completed,
                                  textLength: text.utf8.count, createdAt: date, updatedAt: date)
            return Handoff.Entry(item: item, text: text)
        }
        // What the lead missed since its last turn: the tester's exchange with the user.
        let missed = [
            entry(3, .userMessage, testerTurn, "@Tester check the plan"),
            entry(4, .assistantMessage, testerTurn, "Looks right to me."),
        ]
        let spec = HandoffSpec(itemID: ItemID("itm_switch"), afterOrdinal: 2, beforeOrdinal: 5, fromDriver: "codex", toDriver: "codex", resumed: true)
        let result = Handoff.compose(Handoff.Material(spec: spec, entries: missed, turnDrivers: [foxTurn: "Fox", testerTurn: "Tester"], team: true))
        #expect(result.text.contains("You took part in this conversation earlier. The following entries cover what you missed while you were away."))
        #expect(result.text.contains("User (to Tester): @Tester check the plan\n\nAgent (Tester): Looks right to me."))
        #expect(!result.text.contains("## Original request"))

        // An ordinary thread is told the same as before: agents, and a plain "User".
        let plain = Handoff.compose(Handoff.Material(spec: spec, entries: missed, turnDrivers: [testerTurn: "codex"]))
        #expect(plain.text.contains("You worked on this thread earlier."))
        #expect(plain.text.contains("User: @Tester check the plan\n\nAgent (codex): Looks right to me."))
    }

}
