import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct SessionAuditRegressionTests {
    @Test func terminalTurnRejectsLateNewItemsWhileAllowingTrailingAccounting() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, maybeTurn) = try h.createThread(project: project)
        let turn = try #require(maybeTurn)
        let session = h.session(of: turn)
        try h.agent(thread, turn, .turnStarted(nativeTurnID: "turn-1"))
        try h.agent(thread, turn, .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Done"))
        try h.agent(thread, turn, .turnCompleted(.completed))

        let itemCountAfterComplete = h.state.items.values.filter { $0.threadID == thread }.count

        // Spontaneous post-turn events (e.g. Kimi background command timeout wakeup) must not open new items.
        try h.run(.agentEvents([
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn,
                               event: .textDelta(nativeItemID: "late-thought", kind: .reasoning, text: "late")),
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn,
                               event: .itemStarted(AgentItem(nativeID: "late-cmd", kind: .command, status: .inProgress,
                                                             command: CommandDetails(command: "echo late")))),
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn,
                               event: .planUpdated(PlanDetails(steps: [.init(text: "late", status: .inProgress)]))),
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn,
                               event: .itemCompleted(AgentItem(nativeID: "brand-new", kind: .toolCall, status: .completed))),
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn,
                               event: .contextUpdated(ContextUsage(usedTokens: 4096, windowTokens: 128_000))),
        ]), origin: .system)

        #expect(h.state.items.values.filter { $0.threadID == thread }.count == itemCountAfterComplete)
        #expect(!h.state.items.values.contains { $0.status == .inProgress })
        #expect(h.state.sessions[session]?.context?.usage.usedTokens == 4096)
    }

    @Test func recoverSettlesOrphanInProgressItemsAndCleansOrphanBrowserPages() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (source, maybeTurn) = try h.createThread(project: project)
        let turn = try #require(maybeTurn)
        try h.agent(source, turn, .turnStarted(nativeTurnID: "t1"))
        try h.agent(source, turn, .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Source answer"))
        try h.agent(source, turn, .turnCompleted(.completed))

        // 1. Inject orphan inProgress items on a completed turn.
        let orphanThought = ItemID.make()
        let orphanCmd = ItemID.make()
        h.state.put(item: ItemRecord(
            id: orphanThought, threadID: source, turnID: turn, ordinal: 90,
            kind: .reasoning, status: .inProgress, nativeID: "orphan-r", textLength: 12,
            createdAt: h.clock, updatedAt: h.clock
        ))
        h.state.put(item: ItemRecord(
            id: orphanCmd, threadID: source, turnID: turn, ordinal: 91,
            kind: .command, status: .inProgress, nativeID: "orphan-c",
            command: CommandDetails(command: "sleep 300"), textLength: 0,
            createdAt: h.clock, updatedAt: h.clock
        ))

        // 2. Inject open browser pages on a done thread, an agent orphan without threadID, and a valid personal page.
        let (doneThread, doneTurn) = try h.createThread(project: project, message: "Done task")
        try h.agent(doneThread, try #require(doneTurn), .turnCompleted(.completed))
        h.state.threads[doneThread]?.lifecycle = .done
        let leakedDoneUserPage = SurfaceID.make()
        let orphanAgentPage = SurfaceID.make()
        let validPersonalPage = SurfaceID.make()
        h.state.browserPages[leakedDoneUserPage] = BrowserPageRecord(
            id: leakedDoneUserPage, threadID: doneThread, label: "p1", origin: .user,
            url: "https://example.com", createdAt: h.clock, updatedAt: h.clock
        )
        h.state.browserPages[orphanAgentPage] = BrowserPageRecord(
            id: orphanAgentPage, threadID: nil, origin: .agent,
            url: "https://example.com", createdAt: h.clock, updatedAt: h.clock
        )
        h.state.browserPages[validPersonalPage] = BrowserPageRecord(
            id: validPersonalPage, threadID: nil, origin: .user,
            url: "https://example.com", createdAt: h.clock, updatedAt: h.clock
        )

        try h.run(.recoverAfterRestart, origin: .system)

        #expect(h.state.items[orphanThought]?.status == .completed)
        #expect(h.state.items[orphanCmd]?.status == .interrupted)
        #expect(h.state.browserPages[leakedDoneUserPage]?.status == .closed)
        #expect(h.state.browserPages[orphanAgentPage]?.status == .closed)
        #expect(h.state.browserPages[validPersonalPage]?.status == .open)
    }

    @Test func markReviewedDismissesTurnInterruptedByRestart() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, maybeTurn) = try h.createThread(project: project)
        let turn = try #require(maybeTurn)
        try h.agent(thread, turn, .turnStarted(nativeTurnID: "t1"))

        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.thread(thread).status == .interrupted)
        #expect(h.thread(thread).group == .needsYou)
        #expect(!h.thread(thread).weakAttention)
        #expect(h.turn(turn).error?.code == VPErrorCode.turnInterruptedByRestart)

        try h.run(.markReviewed(threadID: thread))
        #expect(h.turn(turn).error == nil)
        #expect(h.thread(thread).status == .idle)
        #expect(h.thread(thread).group == .inProgress)
    }

    @Test func forkedThreadInheritsAncestorTimelineAcrossSnapshotsPagesAndSearch() async throws {
        let dir = NSTemporaryDirectory() + "veil-fork-query-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = try EngineStore(path: dir + "/host.sqlite")
        let processor = try CommandProcessor(
            store: store,
            config: EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch"),
            bootID: "test",
            effects: nil
        )
        let instance = InstanceID.make()
        try await processor.submit(.upsertInstances([
            InstanceRecord(id: instance, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: []),
        ]))
        guard case let .project(project, _) = try await processor.submit(
            .addProject(rootPath: dir + "/app", name: "app", git: GitInfo(isRepository: false))
        ).result else { Issue.record("no project"); return }

        guard case let .thread(source, sourceTurn1?) = try await processor.submit(
            .createThread(NewThread(projectID: project, workspaceMode: .main, selection: ModelSelection(instance: instance),
                                    initialMessage: MessageInput(text: "First parent prompt")))
        ).result else { Issue.record("no source"); return }
        let s1 = try #require(await processor.read { $0.turns[sourceTurn1]?.sessionID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: source, sessionID: s1, turnID: sourceTurn1, event: .turnStarted(nativeTurnID: "t1")),
            AgentEventEnvelope(threadID: source, sessionID: s1, turnID: sourceTurn1,
                               event: .textDelta(nativeItemID: "a1", kind: .assistantMessage, text: "First parent answer")),
            AgentEventEnvelope(threadID: source, sessionID: s1, turnID: sourceTurn1, event: .turnCompleted(.completed)),
        ]), origin: .system)

        let cutoff = try #require(await processor.read { $0.threads[source].map { $0.nextItemOrdinal - 1 } })

        // Add a second turn to source AFTER the fork cutoff; forked thread must NOT see it.
        guard case let .sent(sourceTurn2, _, _) = try await processor.submit(
            .sendMessage(threadID: source, message: MessageInput(text: "Later parent branch"), delivery: .queue, route: nil)
        ).result else { Issue.record("no turn 2"); return }
        let s2 = try #require(await processor.read { $0.turns[sourceTurn2]?.sessionID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: source, sessionID: s2, turnID: sourceTurn2, event: .turnStarted(nativeTurnID: "t2")),
            AgentEventEnvelope(threadID: source, sessionID: s2, turnID: sourceTurn2,
                               event: .textDelta(nativeItemID: "a2", kind: .assistantMessage, text: "Unrelated later reply")),
        ]), origin: .system)

        // Fork at `cutoff` with no initial message (matches UI "Fork from here").
        guard case let .thread(forkA, _) = try await processor.submit(
            .createThread(NewThread(projectID: project, workspaceMode: .main, selection: ModelSelection(instance: instance),
                                    initialMessage: nil, forkedFromThreadID: source, forkedUpToOrdinal: cutoff))
        ).result else { Issue.record("no forkA"); return }

        let initialSnap = try #require(try store.threadSnapshot(forkA, window: 50, maxTextBytes: 4096))
        #expect(initialSnap.items.map(\.text) == ["First parent prompt", "First parent answer"])
        #expect(!initialSnap.items.contains { $0.text.contains("Later parent") || $0.text.contains("Unrelated") })
        #expect(try store.firstUserMessage(in: forkA) == "First parent prompt")

        // Send a message in forkA and verify ordinals remain strictly monotonic after inherited items.
        _ = try await processor.submit(
            .sendMessage(threadID: forkA, message: MessageInput(text: "Child follow-up"), delivery: .queue, route: nil)
        )
        let afterSendSnap = try #require(try store.threadSnapshot(forkA, window: 50, maxTextBytes: 4096))
        let ordinals = afterSendSnap.items.map(\.item.ordinal)
        #expect(zip(ordinals, ordinals.dropFirst()).allSatisfy { $0 < $1 })
        #expect(afterSendSnap.items.first?.text == "First parent prompt")
        #expect(afterSendSnap.items.last?.text == "Child follow-up")

        // Pagination (`thread.page`) and `veil_thread_read` also see inherited items.
        let tailSnap = try #require(try store.threadSnapshot(forkA, window: 1, maxTextBytes: 4096))
        #expect(tailSnap.hasMoreBefore)
        let olderPage = try store.items(in: forkA, before: tailSnap.items.first?.item.ordinal, limit: 10, maxTextBytes: 4096)
        #expect(olderPage.items.contains { $0.text == "First parent prompt" })
        let searched = try store.readTimeline(in: forkA, query: "First parent answer")
        #expect(searched.items.count == 1)
    }

    @Test func archivingClosesKeptAndUserPagesAndRefusalsIgnoreInactiveTurns() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, maybeTurn) = try h.createThread(project: project)
        let turn = try #require(maybeTurn)
        try h.agent(thread, turn, .turnStarted(nativeTurnID: "t1"))

        try h.run(.browser(.acquire(thread: thread)), origin: .system)
        let keptAgent = SurfaceID.make()
        let userTab = SurfaceID.make()
        try h.run(.browser(.pageOpened(BrowserPageSeed(id: keptAgent, threadID: thread, origin: .agent, url: "https://example.com"))), origin: .system)
        try h.run(.browser(.pageOpened(BrowserPageSeed(id: userTab, threadID: thread, origin: .user, url: "https://example.org"))), origin: .system)
        try h.run(.browser(.finish(thread: thread, keep: [keptAgent], outcome: "done", note: nil)), origin: .system)
        #expect(h.state.browserSpaces[thread]?.lifecycle == .ended)

        // space_ended refusal during active turn does NOT emit a misleading "agent_waiting" notice.
        try h.run(.browser(.refused(thread: thread, code: "browser.space_ended")), origin: .system)
        #expect(!h.state.items.values.contains { $0.threadID == thread && $0.notice?.code == "surface.agent_waiting" })

        try h.agent(thread, turn, .turnCompleted(.completed))

        // Late refusal after turn ended is ignored completely.
        let countBefore = h.state.items.values.filter { $0.threadID == thread }.count
        try h.run(.browser(.refused(thread: thread, code: "browser.control_taken")), origin: .system)
        #expect(h.state.items.values.filter { $0.threadID == thread }.count == countBefore)

        // Marking thread done/archived closes ALL open pages on the thread even when space was already .ended.
        try h.run(.setLifecycle(threadID: thread, lifecycle: .done, pinned: nil))
        #expect(h.state.browserPages[keptAgent]?.status == .closed)
        #expect(h.state.browserPages[userTab]?.status == .closed)
    }

    @Test func workspaceAttributionRecognizesACPAndVeilToolVariants() {
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "@veil/veil_window_run"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "mcp__veil__veil_browser_act"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "MCP Tool veil_browser_open"))
        #expect(CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "@veil/veil_secret_exec"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "File Packages/VeilKit/Package.swift"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Reading Apps/VeilMac/Sources/MainView.swift"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Searching InspectorPanels"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Fetch URL"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Read File"))
    }

    @Test func secretQuestionAnswersAreRedactedInStateWhileDeliveredToSession() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, maybeTurn) = try h.createThread(project: project)
        let turn = try #require(maybeTurn)
        let session = h.session(of: turn)
        let q = QuestionRecord(id: "token", header: "API Key", text: "Enter API key", options: [], allowOther: true, secret: true)
        try h.agent(thread, turn,
                    .turnStarted(nativeTurnID: "t1"),
                    .requestOpened(AgentRequest(nativeID: "q1", kind: .question, questions: [q])))
        let reqID = try #require(h.state.requests.values.first(where: { $0.threadID == thread && $0.status == .open })?.id)
        _ = h.takeOutbox()

        try h.run(.respondToRequest(requestID: reqID,
                                    decision: RequestDecision(kind: .answer, answers: [RequestDecision.Answer(questionID: "token", values: ["super-secret-123"])]),
                                    signatureVerified: true))

        // Stored request.resolution must have empty values for secret questions.
        let stored = try #require(h.state.requests[reqID]?.resolution)
        #expect(stored.decision.answers.first?.values == [])

        // Outbox deliverDecision to the live provider session must carry the real secret answer.
        let effects = h.takeOutbox()
        let delivered = try #require(effects.compactMap { effect -> RequestDecision? in
            if case let .deliverDecision(sid, _, _, _, dec) = effect, sid == session { return dec }
            return nil
        }.first)
        #expect(delivered.answers.first?.values == ["super-secret-123"])
    }

    @Test func cancellingBlockedQueuedHeadSchedulesNextQueuedTurnAndArchiveSettlesHandoff() throws {
        var h = Harness(codexState: .notInstalled)
        // Add a ready instance as well.
        let readyID = InstanceID.make()
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits])
        caps.resume = true
        h.state.instances[readyID] = InstanceRecord(id: readyID, driver: "replay", authMode: .vendorCLI, state: .ready, capabilities: caps, models: [])
        let project = try h.addProject(git: false)

        // Create thread with ready instance, start turn 1.
        let (thread, maybeT1) = try h.createThread(project: project, instance: readyID)
        let t1 = try #require(maybeT1)
        try h.agent(thread, t1, .sessionReady(nativeSessionID: "s1"), .turnStarted(nativeTurnID: "t1"))

        // Queue blocked turn T2 (routed to uninstalled codex) and runnable turn T3 (readyID).
        let d2 = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "Blocked"), delivery: .queue, route: ModelSelection(instance: h.codex)))
        guard case let .sent(t2, _, _) = d2.result else { Issue.record("missing t2"); return }
        let d3 = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "Next"), delivery: .queue, route: nil))
        guard case let .sent(t3, _, _) = d3.result else { Issue.record("missing t3"); return }

        // Complete T1; T2 stays blocked head of queue, activeTurnID becomes nil.
        try h.agent(thread, t1, .turnCompleted(.completed))
        #expect(h.thread(thread).activeTurnID == nil)
        #expect(h.thread(thread).queuedTurnIDs == [t2, t3])

        // Cancel blocked T2 -> T3 must be scheduled immediately!
        try h.run(.cancelQueuedTurn(threadID: thread, turnID: t2, steer: false))
        #expect(h.thread(thread).activeTurnID == t3)

        // Now queue a cross-agent handoff turn T4 and archive the thread -> handoffItemID must settle so live session closes.
        let ready2 = InstanceID.make()
        h.state.instances[ready2] = InstanceRecord(id: ready2, driver: "replay2", authMode: .vendorCLI, state: .ready, capabilities: caps, models: [])
        try h.run(.setSelection(threadID: thread, selection: ModelSelection(instance: ready2), runtimeMode: nil, workMode: nil))
        let d4 = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "Switch"), delivery: .queue, route: nil))
        guard case let .sent(t4, _, _) = d4.result else { Issue.record("missing t4"); return }
        let handoffID = try #require(h.turn(t4).handoffItemID)
        #expect(h.state.items[handoffID]?.status == .inProgress)

        _ = h.takeOutbox()
        try h.run(.setLifecycle(threadID: thread, lifecycle: .archived, pinned: nil))
        #expect(h.state.items[handoffID]?.status == .interrupted)
        _ = h.takeOutbox()
        try h.agent(thread, t3, .turnStarted(nativeTurnID: "t3"))
        try h.agent(thread, t3, .turnCompleted(.interrupted))
        #expect(h.takeOutbox().contains(where: { $0.name == "closeSession" }))
    }

    @Test func recoverCancelsOrphanTurnlessOpenRequestsAndRollbackClearsCheckpointAfter() throws {
        var h = Harness()
        let project = try h.addProject(git: true)
        let (thread, maybeTurn) = try h.createThread(project: project)
        let turn = try #require(maybeTurn)
        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: "/Users/me/src/app", branch: "main", isGit: true, baseCheckpoint: "refs/veil/c0"))), origin: .system)
        try h.run(.checkpointCaptured(threadID: thread, turnID: turn, phase: .before, ref: "refs/veil/c0", stats: ChangeStats(), turnStats: nil, branch: "main", head: nil), origin: .system)
        try h.agent(thread, turn, .turnStarted(nativeTurnID: "t1"))
        try h.agent(thread, turn, .turnCompleted(.completed))
        try h.run(.checkpointCaptured(threadID: thread, turnID: turn, phase: .after, ref: "refs/veil/c1",
                                      stats: ChangeStats(files: 2, additions: 5, deletions: 1), turnStats: ChangeStats(files: 2, additions: 5, deletions: 1), branch: "main", head: nil), origin: .system)

        // Open a browser permission request while no turn is active (turnID == nil).
        let pageID = SurfaceID.make()
        try h.run(.browser(.pageOpened(BrowserPageSeed(id: pageID, threadID: thread, origin: .user, url: "https://example.com"))), origin: .system)
        try h.run(.browser(.requestPermission(page: pageID, prompt: 1, origin: "https://example.com", permissions: ["camera"])), origin: .system)
        #expect(h.state.requests.values.contains { $0.threadID == thread && $0.status == .open && $0.turnID == nil })

        try h.run(.recoverAfterRestart, origin: .system)
        #expect(!h.state.requests.values.contains { $0.threadID == thread && $0.status == .open })

        try h.run(.recordRollback(threadID: thread, targetTurnID: turn, restoredCheckpoint: "refs/veil/c0", safetyCheckpoint: nil, rolledBackTurns: 1))
        #expect(h.turn(turn).checkpointAfter == nil)
        #expect(h.thread(thread).lastCheckpoint == "refs/veil/c0")
        #expect(h.thread(thread).changeStats == ChangeStats())
    }
}
