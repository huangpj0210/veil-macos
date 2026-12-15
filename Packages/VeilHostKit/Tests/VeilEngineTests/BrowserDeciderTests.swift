import Foundation
import Testing
@testable import VeilEngine

/// The browser control state machine (design §4.5.3), through the real processor and store.
struct BrowserDeciderTests {
    let processor: CommandProcessor
    let thread: ThreadID

    init() async throws {
        let directory = NSTemporaryDirectory() + "veil-browser-decider-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory + "/project", withIntermediateDirectories: true)
        processor = try CommandProcessor(store: try EngineStore(path: directory + "/host.sqlite"),
                                         config: EngineConfig(worktreesRoot: directory + "/wt", scratchRoot: directory + "/scratch"), bootID: "test", effects: nil)
        let instance = InstanceID.make()
        var capabilities = Capabilities()
        capabilities.steer = false
        try await processor.submit(.upsertInstances([InstanceRecord(id: instance, driver: "replay", authMode: .vendorCLI, state: .ready, capabilities: capabilities, models: [])]))
        guard case let .project(project, _) = try await processor.submit(.addProject(rootPath: directory + "/project", name: "p", git: GitInfo(isRepository: false))).result,
              case let .thread(thread, _) = try await processor.submit(.createThread(NewThread(projectID: project, workspaceMode: .main, selection: ModelSelection(instance: instance),
                                                                                               initialMessage: MessageInput(text: "go")))).result
        else { throw CancellationError() }
        self.thread = thread
    }

    func space() async -> BrowserSpaceRecord? { await processor.read { $0.browserSpaces[thread] } }

    func code(_ command: BrowserCommand) async -> String? {
        do { try await processor.submit(.browser(command)); return nil } catch let error as DomainError { return error.code } catch { return "other" }
    }

    func finishTurn() async throws {
        let (turn, session) = await processor.read { state in (state.threads[thread]?.activeTurnID, state.threads[thread]?.activeSessionID) }
        guard let turn, let session else { throw CancellationError() }
        try await processor.submit(.agentEvents([AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn, event: .turnCompleted(.completed))]))
    }

    @Test func agentTakesControlAndReleasesItAtTurnEnd() async throws {
        #expect(await code(.acquire(thread: thread)) == nil)
        #expect(await space()?.controller == .agent(thread))
        let epoch = await space()?.epoch
        try await finishTurn()
        #expect(await space()?.controller == BrowserController.none)
        #expect(await space()?.epoch == epoch, "T12 keeps the epoch")
    }

    @Test func takeoverIsAHardStopUntilHandBackWhichResumesAnIdleThread() async throws {
        #expect(await code(.acquire(thread: thread)) == nil)
        #expect(await code(.takeover(thread: thread)) == nil)
        #expect(await code(.acquire(thread: thread)) == "browser.control_taken")
        #expect(await code(.refused(thread: thread, code: "browser.control_taken")) == nil)
        #expect(await space()?.waitingHandback == true)
        let notices = await processor.read { state in state.items.values.filter { $0.threadID == thread && $0.notice?.code == "surface.agent_waiting" }.count }
        #expect(notices == 1)
        try await finishTurn()
        #expect(await code(.handBack(thread: thread, activePage: nil)) == nil)
        let (turns, resumed) = await processor.read { state in
            ((state.threads[thread]?.queuedTurnIDs.count ?? 0) + (state.threads[thread]?.activeTurnID == nil ? 0 : 1),
             state.items.values.contains { $0.threadID == thread && $0.notice?.code == "surface.returned" })
        }
        #expect(resumed, "hand back starts a resume turn")
        #expect(turns == 1)
        #expect(await space()?.waitingHandback == false)
    }

    @Test func threeRefusalsStopTheTurn() async throws {
        _ = await code(.acquire(thread: thread))
        _ = await code(.takeover(thread: thread))
        for _ in 0..<3 { _ = await code(.refused(thread: thread, code: "browser.control_taken")) }
        let stopped = await processor.read { state in state.items.values.contains { $0.threadID == thread && $0.notice?.code == "surface.turn_stopped" } }
        #expect(stopped)
    }

    @Test func implicitControlComesAndGoesWithTheEpoch() async throws {
        let page = SurfaceID.make()
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: page, threadID: thread, origin: .user, url: "about:blank"))))
        let before = await space()?.epoch ?? 0
        try await processor.submit(.browser(.humanInput(page: page)))
        #expect(await space()?.controller == .human(hold: .implicit))
        #expect(await code(.acquire(thread: thread)) == "browser.human_active")
        try await processor.submit(.browser(.humanIdle(thread: thread)))
        #expect(await space()?.controller == BrowserController.none)
        #expect(await space()?.epoch == before + 2)
    }

    @Test func finishClosesAgentPagesAndEndsTheTaskForTheTurn() async throws {
        _ = await code(.acquire(thread: thread))
        let agentPage = SurfaceID.make(), kept = SurfaceID.make(), personal = SurfaceID.make()
        for (id, origin) in [(agentPage, PageOrigin.agent), (kept, .agent), (personal, .user)] {
            try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: id, threadID: thread, origin: origin, url: "about:blank"))))
        }
        let labels = await processor.read { state in [agentPage, kept, personal].map { state.browserPages[$0]?.label } }
        #expect(labels == ["p1", "p2", "p3"])
        #expect(await code(.finish(thread: thread, keep: [kept], outcome: nil, note: nil)) == nil)
        let statuses = await processor.read { state in [agentPage, kept, personal].map { state.browserPages[$0]?.status } }
        #expect(statuses == [.closed, .open, .open])
        #expect(await space()?.lifecycle == .ended)
        #expect(await code(.acquire(thread: thread)) == "browser.space_ended")
        try await finishTurn()
        #expect(await code(.acquire(thread: thread)) == nil, "a later turn starts the task again")
    }

    @Test func handoffIsARequestThatHandsBackWhenAnswered() async throws {
        _ = await code(.acquire(thread: thread))
        #expect(await code(.handoff(thread: thread, reason: "signin", note: "Please sign in")) == nil)
        guard let request = await space()?.handoffRequestID else { Issue.record("no request"); return }
        #expect(await space()?.controller == .human(hold: .handoff))
        try await processor.submit(.respondToRequest(requestID: request, decision: RequestDecision(kind: .accept, optionID: "done")))
        #expect(await space()?.controller == BrowserController.none)
        #expect(await processor.read { $0.requests[request]?.status } == .resolved)
    }

    @Test func decliningHandoffPreservesSkipFeedbackAndReleasesControl() async throws {
        _ = await code(.acquire(thread: thread))
        #expect(await code(.handoff(thread: thread, reason: "two_factor", note: "Enter OTP")) == nil)
        guard let request = await space()?.handoffRequestID else { Issue.record("no request"); return }
        #expect(await space()?.controller == .human(hold: .handoff))
        try await processor.submit(.respondToRequest(
            requestID: request,
            decision: RequestDecision(kind: .decline, optionID: "skip", feedback: "No SMS signal")
        ))
        #expect(await space()?.controller == BrowserController.none)
        let resolved = await processor.read { $0.requests[request] }
        #expect(resolved?.status == .resolved)
        #expect(resolved?.resolution?.decision.feedback == "No SMS signal")
    }

    @Test func ephemeralAndMarkedPagesCleanUpOnTurnEnd() async throws {
        _ = await code(.acquire(thread: thread))
        let ephemeral = SurfaceID.make()
        let deliverable = SurfaceID.make()
        let handoff = SurfaceID.make()
        let personal = SurfaceID.make()
        let unmarkedSameTurn = SurfaceID.make()
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: ephemeral, threadID: thread, origin: .agent, url: "about:blank", ephemeral: true))))
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: deliverable, threadID: thread, origin: .agent, url: "about:blank", ephemeral: true))))
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: handoff, threadID: thread, origin: .agent, url: "about:blank"))))
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: unmarkedSameTurn, threadID: thread, origin: .agent, url: "about:blank"))))
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: personal, threadID: thread, origin: .user, url: "about:blank"))))

        #expect(await code(.markPage(page: deliverable, mark: .deliverable, ephemeral: nil)) == nil)
        #expect(await code(.markPage(page: handoff, mark: .handoff, ephemeral: nil)) == nil)

        try await finishTurn()

        let statuses = await processor.read { state in
            [ephemeral, deliverable, handoff, unmarkedSameTurn, personal].map { state.browserPages[$0]?.status }
        }
        #expect(statuses == [.closed, .open, .open, .closed, .open])
        let handoffMarkTurn = await processor.read { $0.browserPages[handoff]?.markTurnID }
        #expect(handoffMarkTurn == nil, "handoff mark is turn-scoped and resets after surviving the turn")
    }

    @Test func missedFinishKeepsOnlyTheLastTargetAndPreservesEarlierWork() async throws {
        _ = await code(.acquire(thread: thread))
        let earlier = SurfaceID.make()
        try await processor.submit(.browser(.pageOpened(.init(id: earlier, threadID: thread, origin: .agent, url: "https://example.com/earlier"))))
        try await finishTurn()
        try await processor.submit(.sendMessage(threadID: thread, message: MessageInput(text: "compare"), delivery: .queue, route: nil))
        _ = await code(.acquire(thread: thread))
        let first = SurfaceID.make(), second = SurfaceID.make(), popup = SurfaceID.make(), blank = SurfaceID.make()
        for id in [first, second, popup, blank] {
            let seed = BrowserPageSeed(id: id, threadID: thread, origin: .agent, openedBy: id == popup ? first : nil,
                                       url: id == blank ? "about:blank" : "https://example.com/")
            try await processor.submit(.browser(.pageOpened(seed)))
        }
        #expect(await code(.acquire(thread: thread, page: first)) == nil)
        try await processor.submit(.browser(.pageUpdated(page: second, url: nil, title: "background")))
        try await finishTurn()
        let statuses = await processor.read { state in
            [earlier, first, second, popup, blank].map { state.browserPages[$0]?.status }
        }
        #expect(statuses == [.open, .open, .closed, .closed, .closed])
        #expect(await space()?.lifecycle == .active)

        // Returning to a previous turn's working tab should not accumulate
        // one leftover comparison tab per turn.
        try await processor.submit(.sendMessage(threadID: thread, message: MessageInput(text: "compare again"), delivery: .queue, route: nil))
        _ = await code(.acquire(thread: thread))
        let extra = SurfaceID.make()
        try await processor.submit(.browser(.pageOpened(.init(id: extra, threadID: thread, origin: .agent, url: "https://example.com/other"))))
        #expect(await code(.acquire(thread: thread, page: earlier)) == nil)
        try await finishTurn()
        #expect(await processor.read { $0.browserPages[extra]?.status } == .closed)
        #expect(await processor.read { $0.browserPages[earlier]?.status } == .open)
    }

    @Test(arguments: [false, true])
    func automaticCleanupSkipsHumanControlAndOutstandingHandoff(handoff: Bool) async throws {
        let page = SurfaceID.make()
        #expect(await code(.acquire(thread: thread)) == nil)
        #expect(await code(.pageOpened(.init(id: page, threadID: thread, origin: .agent, url: "about:blank", ephemeral: true))) == nil)
        let hold: BrowserCommand = handoff ? .handoff(thread: thread, reason: "signin", note: nil) : .takeover(thread: thread)
        #expect(await code(hold) == nil)
        #expect(await code(.closePages(thread: thread, pages: [page])) == "browser.control_taken")
        try await finishTurn()
        #expect(await processor.read { $0.browserPages[page]?.status } == .open)
    }

    @Test func touchedTabsStaySafeBeforeAndAfterHandback() async throws {
        _ = await code(.acquire(thread: thread))
        let scratch = SurfaceID.make(), touched = SurfaceID.make()
        for id in [scratch, touched] {
            try await processor.submit(.browser(.pageOpened(.init(id: id, threadID: thread, origin: .agent, url: "about:blank", ephemeral: true))))
        }
        _ = await code(.takeover(thread: thread))
        _ = await code(.humanInput(page: touched))
        _ = await code(.handBack(thread: thread, activePage: touched))
        _ = await code(.acquire(thread: thread))
        #expect(await code(.closePages(thread: thread, pages: [scratch, touched])) != nil)
        #expect(await processor.read { $0.browserPages[scratch]?.status } == .open)
        try await finishTurn()
        #expect(await processor.read { $0.browserPages[scratch]?.status } == .closed)
        #expect(await processor.read { $0.browserPages[touched]?.status } == .open)
    }

    @Test func takeoverAndEndPreservesTouchedTabAndAllowsReacquireOnLaterTurn() async throws {
        let p1 = SurfaceID.make()
        _ = await code(.acquire(thread: thread))
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: p1, threadID: thread, origin: .agent, url: "https://example.com", ephemeral: true))))
        #expect(await code(.takeover(thread: thread)) == nil)
        try await processor.submit(.browser(.humanInput(page: p1)))
        #expect(await code(.end(thread: thread)) == nil)

        #expect(await space()?.lifecycle == .ended)
        #expect(await code(.acquire(thread: thread)) == "browser.space_ended")
        #expect(await code(.handoff(thread: thread, reason: "signin", note: "Sign in")) == "browser.space_ended")
        #expect(await code(.finish(thread: thread, keep: [], outcome: nil, note: nil)) == "browser.space_ended")
        #expect(await code(.markPage(page: p1, mark: .deliverable, ephemeral: nil)) == "browser.space_ended")

        try await finishTurn()

        // A later turn (even before calling acquire) can mark, handoff, acquire, and finish,
        // and the human-touched tab remains in the thread with its label and .user origin.
        #expect(await code(.markPage(page: p1, mark: .deliverable, ephemeral: nil)) == nil)
        let pageAfterReactivate = await processor.read { $0.browserPages[p1] }
        #expect(pageAfterReactivate?.threadID == thread)
        #expect(pageAfterReactivate?.label == "p1")
        #expect(pageAfterReactivate?.origin == .user)
        #expect(pageAfterReactivate?.ephemeral == false)
        #expect(pageAfterReactivate?.status == .open)

        #expect(await code(.acquire(thread: thread)) == nil)
        #expect(await space()?.lifecycle == .active)
        #expect(await code(.handoff(thread: thread, reason: "signin", note: "Sign in")) == nil)
        if let request = await space()?.handoffRequestID {
            try await processor.submit(.respondToRequest(requestID: request, decision: RequestDecision(kind: .accept, optionID: "done")))
        }
        #expect(await code(.finish(thread: thread, keep: [], outcome: "done", note: nil)) == nil)
        #expect(await processor.read { $0.browserPages[p1]?.status } == .open, "upgraded .user page stays open across finish")
    }

    @Test func endWhileIdleAllowsHandoffAndFinishOnNextTurn() async throws {
        _ = await code(.acquire(thread: thread))
        try await finishTurn()
        #expect(await code(.end(thread: thread)) == nil)
        #expect(await space()?.lifecycle == .ended)
        #expect(await space()?.endedTurnID == nil)

        #expect(await code(.handoff(thread: thread, reason: "confirmation", note: "Confirm")) == nil)
        #expect(await space()?.lifecycle == .active)
        if let request = await space()?.handoffRequestID {
            try await processor.submit(.respondToRequest(requestID: request, decision: RequestDecision(kind: .accept, optionID: "done")))
        }
        #expect(await code(.end(thread: thread)) == nil)
        #expect(await code(.finish(thread: thread, keep: [], outcome: nil, note: nil)) == nil)
    }

    @Test func handBackReactivatesUserEndedSpaceInSameTurn() async throws {
        _ = await code(.acquire(thread: thread))
        #expect(await code(.takeover(thread: thread)) == nil)
        #expect(await code(.end(thread: thread)) == nil)
        #expect(await code(.acquire(thread: thread)) == "browser.space_ended")

        #expect(await code(.handBack(thread: thread, activePage: nil)) == nil)
        #expect(await space()?.lifecycle == .active)
        #expect(await space()?.controller == BrowserController.none)
        #expect(await code(.acquire(thread: thread)) == nil)
    }

    @Test func steerReactivatesUserEndedSpaceInSameTurn() async throws {
        let steerInstance = InstanceID.make()
        var capabilities = Capabilities()
        capabilities.steer = true
        try await processor.submit(.upsertInstances([InstanceRecord(id: steerInstance, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: capabilities, models: [])]))
        let project = await processor.read { $0.threads[thread]?.projectID }!
        guard case let .thread(steerThread, _) = try await processor.submit(.createThread(NewThread(
            projectID: project, workspaceMode: .main, selection: ModelSelection(instance: steerInstance), initialMessage: MessageInput(text: "go")
        ))).result else { throw CancellationError() }
        let (turn, session) = await processor.read { ($0.threads[steerThread]?.activeTurnID, $0.threads[steerThread]?.activeSessionID) }
        guard let turn, let session else { throw CancellationError() }
        try await processor.submit(.agentEvents([AgentEventEnvelope(threadID: steerThread, sessionID: session, turnID: turn, event: .turnStarted(nativeTurnID: nil))]))

        #expect(await code(.acquire(thread: steerThread)) == nil)
        #expect(await code(.takeover(thread: steerThread)) == nil)
        #expect(await code(.end(thread: steerThread)) == nil)
        #expect(await code(.acquire(thread: steerThread)) == "browser.space_ended")

        _ = try await processor.submit(.sendMessage(threadID: steerThread, message: MessageInput(text: "re-takeover the tab"), delivery: .steer, route: nil))
        let spaceAfterSteer = await processor.read { $0.browserSpaces[steerThread] }
        #expect(spaceAfterSteer?.lifecycle == .active)
        #expect(spaceAfterSteer?.endedTurnID == nil)
        #expect(await code(.acquire(thread: steerThread)) == nil)
    }

    @Test func takeoverReactivatesEndedSpace() async throws {
        _ = await code(.acquire(thread: thread))
        #expect(await code(.end(thread: thread)) == nil)
        #expect(await space()?.lifecycle == .ended)

        #expect(await code(.takeover(thread: thread)) == nil)
        #expect(await space()?.lifecycle == .active)
        #expect(await space()?.controller == .human(hold: .takeover))
    }

    @Test func pageOpenedRecordsIncognitoFlag() async throws {
        let normal = SurfaceID.make()
        let incognito = SurfaceID.make()
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: normal, threadID: thread, origin: .user, url: "https://example.com"))))
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: incognito, threadID: thread, origin: .user, url: "https://example.org", incognito: true))))

        let (normalRecord, incognitoRecord) = await processor.read { ($0.browserPages[normal], $0.browserPages[incognito]) }
        #expect(normalRecord?.incognito == false)
        #expect(incognitoRecord?.incognito == true)
    }
}
