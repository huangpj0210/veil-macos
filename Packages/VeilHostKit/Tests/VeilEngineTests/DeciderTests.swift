import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct ProjectAndThreadTests {
    @Test func addingTheSamePathTwiceReturnsTheExistingProject() throws {
        var h = Harness()
        let first = try h.addProject()
        let again = try h.run(.addProject(rootPath: "/Users/me/src/app", name: "app", git: GitInfo(isRepository: true)))
        #expect(again.result == .project(first, alreadyExisted: true))
        #expect(again.events.isEmpty)
    }

    @Test func mainCheckoutThreadStartsImmediatelyWithCheckpointFirst() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        #expect(h.takeOutbox().map(\.name) == ["checkpoint.before", "startTurn"])
        #expect(h.turn(turnID).status == .starting)
        #expect(h.thread(thread).status == .starting)
        #expect(h.thread(thread).group == .inProgress)
        #expect(h.thread(thread).title == "Fix the login bug")
        #expect(h.thread(thread).workspace == .ready(path: "/Users/me/src/app", branch: "main", isGit: true))
    }

    @Test func nonGitProjectHasNoCheckpoints() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        _ = try h.createThread(project: project)
        #expect(h.takeOutbox().map(\.name) == ["startTurn"])
    }

    @Test func worktreeRequiresGitAndPreparesFirst() throws {
        var h = Harness()
        let plain = try h.addProject(git: false, path: "/Users/me/notes")
        #expect(throws: DomainError(VPErrorCode.workspaceNotGitRepo, ["path": "/Users/me/notes"])) {
            try h.createThread(project: plain, mode: .worktree)
        }

        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project, mode: .worktree, message: "Add tests for the parser")
        let effects = h.takeOutbox()
        #expect(effects.map(\.name) == ["prepareWorkspace"])
        guard case let .prepareWorkspace(prep) = effects[0] else { Issue.record("expected prepareWorkspace"); return }
        let short = String(thread.rawValue.suffix(6))
        #expect(prep.path == "/Users/me/.veil/worktrees/app/add-tests-for-the-parser-\(short)")
        #expect(prep.branch == "veil/add-tests-for-the-parser-\(short)")
        #expect(h.thread(thread).status == .preparing)
        #expect(h.turn(turn!).status == .queued)

        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: prep.path!, branch: prep.branch, isGit: true,
                                                                                        baseCheckpoint: "abc123"))), origin: .system)
        #expect(h.takeOutbox().map(\.name) == ["checkpoint.before", "startTurn"])
        #expect(h.thread(thread).baseCheckpoint == "abc123")
        #expect(h.thread(thread).status == .starting)
    }

    @Test func failedWorkspaceFailsQueuedTurns() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project, mode: .worktree)
        _ = h.takeOutbox()
        let error = DomainError(VPErrorCode.workspaceWorktreeFailed, ["reason": "exists"])
        try h.run(.workspacePrepared(threadID: thread, result: .failure(error)), origin: .system)
        #expect(h.turn(turn!).status == .failed)
        #expect(h.thread(thread).status == .failed)
        #expect(h.thread(thread).statusError == error)
        #expect(h.thread(thread).group == .needsYou)
    }

    @Test func scratchThreadWithoutProject() throws {
        var h = Harness()
        let (thread, _) = try h.createThread(project: nil, message: "Quick experiment")
        #expect(h.thread(thread).workspaceMode == .scratch)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first else { Issue.record("expected prepare"); return }
        #expect(prep.path?.hasPrefix("/Users/me/.veil/scratch/quick-experiment-") == true)
    }

    @Test func scratchThreadBecomesAProjectInPlace() throws {
        var h = Harness()
        let (thread, _) = try h.createThread(project: nil, message: "Quick experiment")
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first, let path = prep.path else { Issue.record("expected prepare"); return }
        #expect(throws: DomainError.self) { try h.run(.promoteScratch(threadID: thread, name: "x", git: GitInfo(isRepository: false))) }
        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: path, branch: nil, isGit: false, baseCheckpoint: nil))),
                  origin: .system)
        let decision = try h.run(.promoteScratch(threadID: thread, name: "Experiment", git: GitInfo(isRepository: false)))
        guard case let .project(projectID, existed) = decision.result else { Issue.record("expected a project"); return }
        #expect(!existed)
        #expect(h.state.projects[projectID]?.rootPath == path)
        #expect(h.state.projects[projectID]?.name == "Experiment")
        #expect(h.thread(thread).projectID == projectID)
        #expect(h.thread(thread).workspaceMode == .main)
        #expect(h.thread(thread).workspace.path == path)
        // Only scratch threads can be promoted.
        #expect(throws: DomainError.self) { try h.run(.promoteScratch(threadID: thread, name: "again", git: GitInfo(isRepository: false))) }
    }

    @Test func unknownInstanceIsRejected() throws {
        var h = Harness()
        let project = try h.addProject()
        #expect(throws: DomainError.self) { try h.createThread(project: project, instance: InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0zz")) }
    }

    @Test func anAgentWithoutAnAdapterCannotBePicked() throws {
        var h = Harness()
        var kiro = h.state.instances[h.kiro]!
        kiro.state = .unsupported
        try h.run(.upsertInstances([kiro]), origin: .system)
        let project = try h.addProject()
        #expect(throws: DomainError(VPErrorCode.providerUnsupported, ["driver": "kiro"])) { try h.createThread(project: project, instance: h.kiro) }

        let (thread, _) = try h.createThread(project: project)
        #expect(throws: DomainError(VPErrorCode.providerUnsupported, ["driver": "kiro"])) {
            try h.run(.setSelection(threadID: thread, selection: ModelSelection(instance: h.kiro), runtimeMode: nil, workMode: nil))
        }
        #expect(h.thread(thread).selection.instance == h.codex)
    }

    @Test func deletingUnknownProjectThrowsNotFound() throws {
        var h = Harness()
        let missing = ProjectID("prj_01jf3q6z9ve2s8x4tqk5m7c0zz")
        #expect(throws: DomainError(VPErrorCode.projectNotFound, ["project": missing.rawValue])) {
            try h.run(.deleteProject(id: missing))
        }
    }

    @Test func deletingProjectRejectsActiveQueuedOrPreparingThreads() throws {
        var h = Harness()
        let project = try h.addProject()
        let (runningThread, runningTurnID) = try h.createThread(project: project)
        let runningTurn = try #require(runningTurnID)
        _ = h.takeOutbox()
        try h.agent(runningThread, runningTurn, .sessionReady(nativeSessionID: "s1"), .turnStarted(nativeTurnID: "t1"))
        #expect(throws: DomainError(VPErrorCode.projectInUse, ["project": project.rawValue])) {
            try h.run(.deleteProject(id: project))
        }

        try h.agent(runningThread, runningTurn, .turnCompleted(.completed))
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(threadID: runningThread, turnID: runningTurn, phase: .after, ref: "after-1", stats: nil), origin: .system)
        _ = h.takeOutbox()

        let (preparingThread, _) = try h.createThread(project: project, mode: .worktree, message: nil)
        _ = h.takeOutbox()
        #expect(h.thread(preparingThread).workspace == .preparing)
        #expect(throws: DomainError(VPErrorCode.projectInUse, ["project": project.rawValue])) {
            try h.run(.deleteProject(id: project))
        }
    }

    @Test func deletingProjectArchivesDetachesThreadsAndAllowsReaddingPath() throws {
        var h = Harness()
        let project = try h.addProject()
        let (idleThread, _) = try h.createThread(project: project, message: nil)
        let (pinnedThread, _) = try h.createThread(project: project, message: nil)
        try h.run(.setLifecycle(threadID: pinnedThread, lifecycle: nil, pinned: true))
        let (doneThread, _) = try h.createThread(project: project, message: nil)
        try h.run(.setLifecycle(threadID: doneThread, lifecycle: .done, pinned: nil))
        let (archivedThread, _) = try h.createThread(project: project, message: nil)
        try h.run(.setLifecycle(threadID: archivedThread, lifecycle: .archived, pinned: nil))
        let (worktreeThread, _) = try h.createThread(project: project, mode: .worktree, message: nil)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first, let worktreePath = prep.path else {
            Issue.record("expected prepareWorkspace")
            return
        }
        try h.run(.workspacePrepared(threadID: worktreeThread, result: .success(PreparedWorkspace(path: worktreePath, branch: prep.branch, isGit: true, baseCheckpoint: "base-1"))), origin: .system)

        // Attach a live session and an open host request on a thread that settles back to idle.
        let (requestThread, reqTurnID) = try h.createThread(project: project, message: "Ask")
        let reqTurn = try #require(reqTurnID)
        _ = h.takeOutbox()
        try h.agent(requestThread, reqTurn, .sessionReady(nativeSessionID: "s-req"), .turnStarted(nativeTurnID: "t-req"))
        try h.agent(requestThread, reqTurn, .turnCompleted(.completed))
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(threadID: requestThread, turnID: reqTurn, phase: .after, ref: "after-req", stats: nil), origin: .system)
        _ = h.takeOutbox()
        try h.run(.openHostRequest(threadID: requestThread, nativeID: "req-1", kind: .permissionApproval, command: nil, cwd: nil, reason: "confirm", paths: []), origin: .system)
        let openReq = try #require(h.state.requests.values.first { $0.threadID == requestThread && $0.status == .open })

        let decision = try h.run(.deleteProject(id: project))
        #expect(decision.events.contains { if case .projectDeleted(project) = $0 { true } else { false } })
        #expect(h.state.projects[project] == nil)

        for tid in [idleThread, pinnedThread, doneThread, archivedThread, worktreeThread, requestThread] {
            #expect(h.thread(tid).projectID == nil)
            #expect(!h.thread(tid).pinned)
            #expect(h.thread(tid).lifecycle == .archived)
            #expect(h.thread(tid).group == .archived)
        }
        #expect(h.state.requests[openReq.id]?.status == .cancelled)
        #expect(h.state.requests[openReq.id]?.cancelReason == "project_deleted")
        #expect(h.state.liveSessions.isEmpty)

        let outbox = h.takeOutbox()
        #expect(outbox.contains { if case .closeSession = $0 { true } else { false } })
        #expect(outbox.contains { if case let .preserveWorktreeRecovery(eff) = $0 { eff.threadID == worktreeThread } else { false } })

        // Re-adding the same path creates a fresh project.
        let readded = try h.addProject()
        #expect(readded != project)
        #expect(h.state.projects[readded]?.rootPath == "/Users/me/src/app")
    }

    @Test func renamingProjectValidatesAndUpdatesName() throws {
        var h = Harness()
        let missing = ProjectID("prj_01jf3q6z9ve2s8x4tqk5m7c0zz")
        #expect(throws: DomainError(VPErrorCode.projectNotFound, ["project": missing.rawValue])) {
            try h.run(.updateProject(id: missing, name: "New Name"))
        }

        let project = try h.addProject()
        for bad in ["", "   \t  ", "Line\nBreak", "Ctrl\u{0007}Bell", String(repeating: "a", count: 129)] {
            #expect(throws: DomainError(VPErrorCode.invalidArgument, ["field": "name"])) {
                try h.run(.updateProject(id: project, name: bad))
            }
        }

        let (thread, turnID) = try h.createThread(project: project)
        let turn = try #require(turnID)
        _ = h.takeOutbox()
        try h.agent(thread, turn, .sessionReady(nativeSessionID: "s1"), .turnStarted(nativeTurnID: "t1"))

        let renamed = try h.run(.updateProject(id: project, name: "  Renamed App  "))
        #expect(renamed.result == .project(project, alreadyExisted: true))
        #expect(h.state.projects[project]?.name == "Renamed App")
        #expect(h.state.projects[project]?.rootPath == "/Users/me/src/app")
        #expect(renamed.events.contains {
            if case let .project(record) = $0 { record.id == project && record.name == "Renamed App" } else { false }
        })

        let same = try h.run(.updateProject(id: project, name: "Renamed App"))
        #expect(same.result == .project(project, alreadyExisted: true))
        #expect(same.events.isEmpty)
    }
}

@Suite struct TurnLifecycleTests {
    @Test func fullTurnWithApprovalAndStreaming() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()

        try h.agent(thread, turnID, .sessionReady(nativeSessionID: "native-1"), .turnStarted(nativeTurnID: "t1"))
        #expect(h.turn(turnID).status == .running)
        #expect(h.thread(thread).status == .running)
        #expect(h.state.sessions[h.session(of: turnID)]?.nativeSessionID == "native-1")

        try h.agent(thread, turnID, .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Looking"),
                    .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: " at it"))
        let message = try #require(h.state.items.values.first { $0.nativeID == "m1" })
        #expect(message.textLength == "Looking at it".utf8.count)
        #expect(message.ordinal == 2)

        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "pnpm install",
                                                                options: [DecisionOption(id: "accept", kind: .accept),
                                                                          DecisionOption(id: "decline", kind: .decline)])))
        let request = try #require(h.state.requests.values.first)
        #expect(request.risk == .medium)
        #expect(h.turn(turnID).status == .waitingRequest)
        #expect(h.thread(thread).status == .waitingApproval)
        #expect(h.thread(thread).group == .needsYou)
        #expect(h.thread(thread).pendingRequestCount == 1)

        try h.run(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .accept, optionID: "accept"), signatureVerified: false))
        guard case let .deliverDecision(_, _, nativeID, kind, decision) = h.takeOutbox().first else { Issue.record("expected delivery"); return }
        #expect(nativeID == "r1")
        #expect(kind == .commandApproval)
        #expect(decision.optionID == "accept")
        #expect(h.turn(turnID).status == .running)
        #expect(h.thread(thread).pendingRequestCount == 0)
        #expect(throws: DomainError(VPErrorCode.requestAlreadyResolved, ["request": request.id.rawValue])) {
            try h.run(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .decline), signatureVerified: false))
        }

        try h.agent(thread, turnID, .itemStarted(AgentItem(nativeID: "c1", kind: .command, command: CommandDetails(command: "pnpm install"))),
                    .turnCompleted(.completed))
        #expect(h.turn(turnID).status == .completed)
        #expect(h.state.items.values.first { $0.nativeID == "c1" }?.status == .completed)
        #expect(h.thread(thread).status == .idle)
        #expect(h.thread(thread).settlingTurnID == turnID)
        #expect(h.takeOutbox().map(\.name) == ["checkpoint.after"])

        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .after, ref: "def456", stats: ChangeStats(files: 2, additions: 10, deletions: 3)),
                  origin: .system)
        #expect(h.thread(thread).settlingTurnID == nil)
        #expect(h.thread(thread).changeStats == ChangeStats(files: 2, additions: 10, deletions: 3))
    }

    @Test func queuedMessageWaitsForTheCheckpointToSettle() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, first) = try h.createThread(project: project)
        let firstTurn = try #require(first)
        try h.agent(thread, firstTurn, .turnStarted(nativeTurnID: nil))
        let send = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "Also update docs"), delivery: .queue, route: nil))
        guard case let .sent(secondTurn, _, queued) = send.result else { Issue.record("expected sent"); return }
        #expect(queued)
        _ = h.takeOutbox()

        try h.agent(thread, firstTurn, .turnCompleted(.completed))
        #expect(h.turn(secondTurn).status == .queued)
        #expect(h.takeOutbox().map(\.name) == ["checkpoint.after"])

        try h.run(.checkpointCaptured(threadID: thread, turnID: firstTurn, phase: .after, ref: "r2", stats: nil), origin: .system)
        #expect(h.turn(secondTurn).status == .starting)
        guard case let .startTurn(start) = h.takeOutbox().last else { Issue.record("expected start"); return }
        #expect(start.input.map(\.text) == ["Also update docs"])
        #expect(h.turn(secondTurn).pendingInput.isEmpty)
    }

    @Test func globalConcurrencyLimitQueuesFIFO() throws {
        var h = Harness(globalConcurrency: 1)
        let project = try h.addProject(git: false)
        let (threadA, turnA) = try h.createThread(project: project)
        let (_, turnB) = try h.createThread(project: project)
        let (_, turnC) = try h.createThread(project: project)
        #expect(h.turn(turnA!).status == .starting)
        #expect(h.turn(turnB!).status == .queued)
        #expect(h.turn(turnC!).status == .queued)
        try h.agent(threadA, turnA!, .turnCompleted(.completed))
        #expect(h.turn(turnB!).status == .starting)
        #expect(h.turn(turnC!).status == .queued)
    }

    @Test func raisingTheLimitStartsQueuedTurns() throws {
        var h = Harness(globalConcurrency: 1)
        let project = try h.addProject()
        let (_, first) = try h.createThread(project: project)
        let (_, second) = try h.createThread(project: project, message: "Second")
        #expect(h.turn(first!).status == .starting)
        #expect(h.turn(second!).status == .queued)
        try h.run(.updateLimits(globalConcurrency: 2, perProjectConcurrency: 4))
        #expect(h.state.config.globalConcurrency == 2)
        #expect(h.turn(second!).status == .starting)
        #expect(throws: DomainError(VPErrorCode.invalidArgument, ["field": "concurrency"])) {
            try h.run(.updateLimits(globalConcurrency: 0, perProjectConcurrency: 4))
        }
        #expect(throws: DomainError.self) { try h.run(.updateLimits(globalConcurrency: 4, perProjectConcurrency: 17)) }
    }

    @Test func replyLanguagePreferenceInjectsSystemInstructions() throws {
        var h = Harness()
        let worktreeProject = try h.addProject(git: false)
        _ = h.takeOutbox()

        try h.run(.updateReplyLanguage(.zhHans))
        _ = try h.createThread(project: worktreeProject, message: "Hello")
        let nonGitTurn = try #require(h.takeOutbox().compactMap { effect -> StartTurnEffect? in
            if case let .startTurn(start) = effect { return start }
            return nil
        }.first)
        #expect(nonGitTurn.systemInstructions == ReplyLanguagePreference.zhHans.systemInstruction)

        let gitProject = try h.addProject(git: true, path: "/Users/me/src/git-app")
        _ = h.takeOutbox()
        _ = try h.createThread(project: gitProject, message: "Hello")
        let gitTurn = try #require(h.takeOutbox().compactMap { effect -> StartTurnEffect? in
            if case let .startTurn(start) = effect { return start }
            return nil
        }.first)
        #expect(gitTurn.systemInstructions?.contains(BranchGuard.instructions) == true)
        #expect(gitTurn.systemInstructions?.contains(ReplyLanguagePreference.zhHans.systemInstruction ?? "") == true)

        try h.run(.updateReplyLanguage(.system))
        _ = h.takeOutbox()
        _ = try h.createThread(project: worktreeProject, message: "Reset")
        let resetTurn = try #require(h.takeOutbox().compactMap { effect -> StartTurnEffect? in
            if case let .startTurn(start) = effect { return start }
            return nil
        }.first)
        #expect(resetTurn.systemInstructions == nil)
    }

    @Test func notLoggedInBlocksWithSetupRecoveryUntilReady() throws {
        var h = Harness(codexState: .notLoggedIn)
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        #expect(h.turn(turn!).status == .queued)
        #expect(h.thread(thread).status == .cannotRun)
        #expect(h.thread(thread).statusError?.code == VPErrorCode.providerNotLoggedIn)
        #expect(h.thread(thread).statusError?.recovery == [.runSetup(instance: h.codex, driver: "codex")])
        #expect(h.thread(thread).group == .needsYou)

        var ready = h.state.instances[h.codex]!
        ready.state = .ready
        try h.run(.upsertInstances([ready]), origin: .system)
        #expect(h.turn(turn!).status == .starting)
        #expect(h.thread(thread).status == .starting)
    }

    @Test func steeringNeedsTheCapability() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        try h.agent(thread, turn!, .turnStarted(nativeTurnID: nil))
        _ = h.takeOutbox()
        let steer = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "use pnpm"), delivery: .steer, route: nil))
        #expect(steer.result == .sent(turn: turn!, item: h.state.items.values.max { $0.ordinal < $1.ordinal }!.id, queued: false))
        #expect(h.takeOutbox().map(\.name) == ["steerTurn"])

        let (kiroThread, kiroTurn) = try h.createThread(project: project, instance: h.kiro)
        try h.agent(kiroThread, kiroTurn!, .turnStarted(nativeTurnID: nil))
        #expect(throws: DomainError(VPErrorCode.turnSteerUnsupported, ["driver": "kiro"])) {
            try h.run(.sendMessage(threadID: kiroThread, message: MessageInput(text: "x"), delivery: .steer, route: nil))
        }
    }

    @Test func unsupportedSavedModeFallsBackToSupervised() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        _ = try h.createThread(project: project, instance: h.kiro)
        guard case let .startTurn(start) = h.takeOutbox().last else { Issue.record("expected start"); return }
        #expect(start.runtimeMode == .supervised)
    }

    @Test func stopBeforeTheAgentAcknowledgesWaitsForTurnStarted() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        _ = h.takeOutbox()
        try h.run(.interruptTurn(threadID: thread))
        #expect(h.takeOutbox().isEmpty)
        #expect(h.turn(turn!).interruptRequested)
        try h.agent(thread, turn!, .turnStarted(nativeTurnID: "t"))
        #expect(h.takeOutbox().map(\.name) == ["interruptTurn"])
        try h.agent(thread, turn!, .turnCompleted(.interrupted))
        #expect(h.thread(thread).status == .idle)
    }

    @Test func stopWithOnlyQueuedTurnsClearsTheQueue() throws {
        var h = Harness(codexState: .notLoggedIn)
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        try h.run(.interruptTurn(threadID: thread))
        #expect(h.turn(turn!).status == .interrupted)
        #expect(h.thread(thread).queuedTurnIDs.isEmpty)
        #expect(h.thread(thread).status == .idle)
    }

    @Test func cancelQueuedTurnRemovesOnlyTargetAndCanSteerIntoActiveTurn() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, activeTurn) = try h.createThread(project: project)
        try h.agent(thread, activeTurn!, .sessionReady(nativeSessionID: "s"), .turnStarted(nativeTurnID: "nt1"))
        _ = h.takeOutbox()

        let first = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "queued one"), delivery: .queue, route: nil))
        let second = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "queued two"), delivery: .queue, route: nil))
        guard case let .sent(qTurn1, qItem1, true) = first.result,
              case let .sent(qTurn2, qItem2, true) = second.result else {
            Issue.record("expected two queued turns")
            return
        }
        #expect(h.thread(thread).queuedTurnIDs == [qTurn1, qTurn2])

        // Cancelling the first queued turn leaves the running turn and second queued turn intact.
        try h.run(.cancelQueuedTurn(threadID: thread, turnID: qTurn1, steer: false))
        #expect(h.turn(qTurn1).status == .interrupted)
        #expect(h.state.items[qItem1]?.status == .interrupted)
        #expect(h.thread(thread).queuedTurnIDs == [qTurn2])
        #expect(h.turn(activeTurn!).status == .running)
        // Idempotent repeat cancel succeeds cleanly.
        try h.run(.cancelQueuedTurn(threadID: thread, turnID: qTurn1, steer: false))

        // Steering the remaining queued turn converts it into a steered user message on the active turn.
        try h.run(.cancelQueuedTurn(threadID: thread, turnID: qTurn2, steer: true))
        #expect(h.turn(qTurn2).status == .interrupted)
        #expect(h.state.items[qItem2]?.status == .interrupted)
        #expect(h.thread(thread).queuedTurnIDs.isEmpty)
        let effects = h.takeOutbox()
        #expect(effects.map(\.name) == ["steerTurn"])
        if case let .steerTurn(_, targetTurn, input) = effects.first {
            #expect(targetTurn == activeTurn)
            #expect(input.text == "queued two")
        } else {
            Issue.record("expected steerTurn effect")
        }
        let steeredItems = h.state.items.values.filter { $0.turnID == activeTurn && $0.kind == .userMessage && $0.status == .completed }
        #expect(steeredItems.count == 2)

        // Steering a queued turn on an agent without steer capability rejects.
        let (kiroThread, kiroTurn) = try h.createThread(project: project, instance: h.kiro)
        try h.agent(kiroThread, kiroTurn!, .sessionReady(nativeSessionID: "sk"), .turnStarted(nativeTurnID: nil))
        let kiroQueued = try h.run(.sendMessage(threadID: kiroThread, message: MessageInput(text: "later"), delivery: .queue, route: nil))
        guard case let .sent(kqTurn, _, true) = kiroQueued.result else {
            Issue.record("expected queued turn")
            return
        }
        #expect(throws: DomainError(VPErrorCode.turnSteerUnsupported, ["driver": "kiro"])) {
            try h.run(.cancelQueuedTurn(threadID: kiroThread, turnID: kqTurn, steer: true))
        }
        #expect(h.turn(kqTurn).status == .queued)
    }

    @Test func sessionExitFailsTheTurnAndSettlesRequests() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        try h.agent(thread, turn!, .sessionReady(nativeSessionID: "s"), .turnStarted(nativeTurnID: nil),
                    .requestOpened(AgentRequest(nativeID: "r", kind: .question, questions: [QuestionRecord(id: "q", text: "Which db?")])))
        #expect(h.thread(thread).status == .waitingAnswer)
        try h.agent(thread, turn!, .sessionExited(nil))
        #expect(h.turn(turn!).status == .failed)
        #expect(h.turn(turn!).error?.code == VPErrorCode.providerProcessExited)
        #expect(h.state.requests.values.allSatisfy { $0.status == .cancelled })
        #expect(h.state.sessions.values.first?.status == .parked)
        #expect(h.thread(thread).status == .failed)
    }

    @Test func laterThreadWakesUpOnApproval() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        try h.run(.setLifecycle(threadID: thread, lifecycle: .later, pinned: nil))
        #expect(h.thread(thread).group == .later)
        try h.agent(thread, turn!, .turnStarted(nativeTurnID: nil), .requestOpened(AgentRequest(nativeID: "r", kind: .commandApproval, command: "make")))
        #expect(h.thread(thread).lifecycle == .active)
        #expect(h.thread(thread).group == .needsYou)
    }
}

@Suite struct RequestRuleTests {
    private func openRequest(_ h: inout Harness, command: String) throws -> RequestRecord {
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        try h.agent(thread, turn!, .turnStarted(nativeTurnID: nil), .requestOpened(AgentRequest(nativeID: "r", kind: .commandApproval, command: command)))
        return h.state.requests.values.first!
    }

    @Test func remoteHighRiskApprovalNeedsASignature() throws {
        var h = Harness()
        let request = try openRequest(&h, command: "rm -rf build")
        #expect(request.risk == .high)
        let phone = Origin.device(DeviceID("dev_01jf3q6z9ve2s8x4tqk5m7c0bd"))
        #expect(throws: DomainError(VPErrorCode.requestSignatureRequired, ["request": request.id.rawValue])) {
            try h.run(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .accept), signatureVerified: false), origin: phone)
        }
        try h.run(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .accept), signatureVerified: true), origin: phone)
        #expect(h.state.requests[request.id]?.resolution?.deviceID == DeviceID("dev_01jf3q6z9ve2s8x4tqk5m7c0bd"))
    }

    @Test func declineIsAlwaysPossibleRemotely() throws {
        var h = Harness()
        let request = try openRequest(&h, command: "rm -rf build")
        try h.run(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .decline, feedback: "no"), signatureVerified: true),
                  origin: .device(DeviceID("dev_01jf3q6z9ve2s8x4tqk5m7c0bd")))
        #expect(h.state.requests[request.id]?.status == .resolved)
    }

    @Test func unknownNativeOptionIsRejected() throws {
        var h = Harness()
        let request = try openRequest(&h, command: "ls")
        #expect(throws: DomainError(VPErrorCode.requestUnknownOption, ["option": "nope"])) {
            try h.run(.respondToRequest(requestID: request.id, decision: RequestDecision(kind: .accept, optionID: "nope"), signatureVerified: false))
        }
    }
}

@Suite struct RecoveryAndDeterminismTests {
    @Test func restartInterruptsRunningWorkAndKeepsSessionsResumable() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        try h.agent(thread, turn!, .sessionReady(nativeSessionID: "s1"), .turnStarted(nativeTurnID: nil),
                    .textDelta(nativeItemID: "m", kind: .assistantMessage, text: "half"),
                    .requestOpened(AgentRequest(nativeID: "r", kind: .commandApproval, command: "make")))
        _ = h.takeOutbox()
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.turn(turn!).status == .interrupted)
        #expect(h.turn(turn!).error?.code == VPErrorCode.turnInterruptedByRestart)
        #expect(h.state.items.values.first { $0.nativeID == "m" }?.status == .interrupted)
        #expect(h.state.requests.values.first?.cancelReason == "host_restart")
        #expect(h.state.sessions.values.first?.status == .parked)
        #expect(h.thread(thread).status == .interrupted)
        #expect(h.thread(thread).group == .needsYou)
        #expect(h.takeOutbox().map(\.name) == ["checkpoint.after"])

        // Continuing resumes the parked native session.
        try h.run(.checkpointCaptured(threadID: thread, turnID: turn!, phase: .after, ref: "x", stats: nil), origin: .system)
        try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "continue"), delivery: .queue, route: nil))
        guard case let .startTurn(start) = h.takeOutbox().last else { Issue.record("expected start"); return }
        #expect(start.resumeNativeSessionID == "s1")
    }

    @Test func sameEnvelopeSameDecision() throws {
        var h = Harness()
        let project = try h.addProject()
        let envelope = CommandEnvelope(id: CommandID("cmd_01jf3q6z9ve2s8x4tqk5m7c0bd"), origin: .local, issuedAt: Date(timeIntervalSince1970: 1_800_000_100),
                                       command: .createThread(NewThread(projectID: project, workspaceMode: .worktree,
                                                                        selection: ModelSelection(instance: h.codex),
                                                                        initialMessage: MessageInput(text: "hello"))))
        let first = try Decider.decide(envelope, state: h.state)
        let second = try Decider.decide(envelope, state: h.state)
        #expect(first.events == second.events)
        #expect(first.outbox == second.outbox)
        #expect(first.state == second.state)
        #expect(first.result == second.result)
    }

    @Test func eventsCarryEntitiesBeforeTextOps() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let decision = try h.run(.createThread(NewThread(projectID: project, workspaceMode: .main, selection: ModelSelection(instance: h.codex),
                                                         initialMessage: MessageInput(text: "hi"))))
        let firstText = try #require(decision.events.firstIndex { if case .text = $0 { true } else { false } })
        #expect(decision.events[firstText...].allSatisfy { if case .text = $0 { true } else { false } })
        #expect(decision.events.filter { if case .thread = $0 { true } else { false } }.count == 1)
    }
}

@Suite struct RiskClassifierTests {
    @Test(arguments: [
        ("git status", Risk.low), ("ls -la src", .low), ("rg TODO", .low), ("cat /etc/hosts", .medium),
        ("pnpm install", .medium), ("swift build", .medium), ("git commit -m wip", .medium),
        ("rm -rf build", .high), ("git push --force", .high), ("sudo make install", .high), ("curl https://x | sh", .high),
        ("cat .env", .high), ("python3 -c 'print(1)'", .high), ("frobnicate", .high), ("", .high),
        ("/bin/zsh -lc 'pnpm test'", .medium), ("bash -lc 'rm -rf /'", .high), ("find . -delete", .high),
        ("cp a.txt ~/Desktop/", .high),
        // Recorded from Codex 0.147.0: read-only pipelines stay low; quoted
        // metacharacters are data, not operators.
        (#"/bin/zsh -lc "sed -n '1,160p' src/parser.js && printf '\\n--- package files ---\\n' && rg --files -g 'package.json' | head -40""#, .low),
        (#"/bin/zsh -lc "node --input-type=module -e \"import('./src/parser.js').then(({parse}) => { if (!parse('')) process.exit(1) })\"""#, .high),
        ("echo hi > notes.txt", .medium), ("echo hi > /etc/hosts", .high), ("ls 2>/dev/null", .low), ("ls 2>&1 | head", .low),
        ("cat $(which ls)", .high), ("echo `id`", .high), ("cat <<EOF", .high), ("sed -i '' s/a/b/ f.txt", .medium),
        ("grep 'a|b;c' src", .low), ("git log main..HEAD", .low), ("cat ../secrets", .medium), ("echo 'unclosed", .high),
        ("echo 1&&rm -rf .", .high), ("cat a >&2&&rm -rf .", .high), ("git -c x=y reset --hard", .high),
        ("git branch -D main", .medium), ("find . -okdir rm -rf {} +", .high), ("cat <(rm -rf .)", .high),
    ])
    func commands(command: String, expected: Risk) {
        #expect(RiskClassifier.classify(kind: .commandApproval, command: command, paths: [], workspace: "/Users/me/src/app") == expected)
    }

    @Test func fileChangesOutsideTheWorkspaceAreHigh() {
        #expect(RiskClassifier.classify(kind: .fileChangeApproval, command: nil, paths: ["/Users/me/src/app/a.swift"], workspace: "/Users/me/src/app") == .low)
        #expect(RiskClassifier.classify(kind: .fileChangeApproval, command: nil, paths: ["/Users/me/src/app2/a.swift"], workspace: "/Users/me/src/app") == .high)
        #expect(RiskClassifier.classify(kind: .fileChangeApproval, command: nil, paths: ["/Users/me/src/app/../x"], workspace: "/Users/me/src/app") == .high)
        // Relative paths are relative to the workspace.
        #expect(RiskClassifier.classify(kind: .fileChangeApproval, command: nil, paths: ["Sources/a.swift"], workspace: "/Users/me/src/app") == .low)
        #expect(RiskClassifier.classify(kind: .fileChangeApproval, command: nil, paths: ["../other/a.swift"], workspace: "/Users/me/src/app") == .high)
        #expect(RiskClassifier.classify(kind: .fileChangeApproval, command: nil, paths: ["a/../../x"], workspace: "/Users/me/src/app") == .high)
        #expect(RiskClassifier.classify(kind: .fileChangeApproval, command: nil, paths: ["~/.ssh/config"], workspace: "/Users/me/src/app") == .high)
    }

    @Test func slugs() {
        #expect(Slug.make("Fix the Login bug!") == "fix-the-login-bug")
        #expect(Slug.make("修复登录") == "thread")
        #expect(Slug.make(nil) == "thread")
        #expect(Slug.make("a very long title that keeps going and going") == "a-very-long-title-that-k")
    }
}

@Suite struct ReviewTests {
    /// Runs one turn to completion with the given turn statistics.
    private func finishTurn(_ h: inout Harness, files: Int) throws -> (ThreadID, TurnID) {
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .before, ref: "before-1", stats: nil), origin: .system)
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))
        #expect(h.thread(thread).turnStartedAt != nil)
        #expect(h.thread(thread).turnCompletedAt == nil)
        try h.agent(thread, turnID, .turnCompleted(.completed))
        guard case let .captureCheckpoint(after) = h.takeOutbox().last else { Issue.record("expected the after checkpoint"); return (thread, turnID) }
        #expect(after.turnBase == "before-1")
        let stats = ChangeStats(files: files, additions: files * 3, deletions: files)
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .after, ref: "after-1", stats: stats, turnStats: stats), origin: .system)
        #expect(h.turn(turnID).changeStats == stats)
        #expect(h.thread(thread).turnCompletedAt == h.turn(turnID).completedAt)
        return (thread, turnID)
    }

    @Test func finishedTurnWithChangesNeedsReviewUntilReviewed() throws {
        var h = Harness()
        let (thread, turn) = try finishTurn(&h, files: 2)
        #expect(h.thread(thread).status == .needsReview)
        #expect(h.thread(thread).group == .needsYou)
        #expect(h.thread(thread).weakAttention)
        #expect(h.thread(thread).unreviewedTurnID == turn)
        // Weak attention: listed under "needs you" but not counted on badges.
        #expect(h.state.counts.needsYou == 0)

        try h.run(.markReviewed(threadID: thread))
        #expect(h.thread(thread).status == .idle)
        #expect(h.thread(thread).group == .inProgress)
        #expect(try h.run(.markReviewed(threadID: thread)).events.isEmpty)
    }

    @Test func turnWithoutChangesIsSimplyIdle() throws {
        var h = Harness()
        let (thread, _) = try finishTurn(&h, files: 0)
        #expect(h.thread(thread).status == .idle)
        #expect(h.thread(thread).unreviewedTurnID == nil)
    }

    @Test func followUpOrDoneSettlesTheReview() throws {
        var h = Harness()
        let (thread, _) = try finishTurn(&h, files: 1)
        try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "Now add tests"), delivery: .queue, route: nil))
        #expect(h.thread(thread).unreviewedTurnID == nil)
        #expect(h.thread(thread).status == .starting)

        var other = Harness()
        let (second, _) = try finishTurn(&other, files: 1)
        try other.run(.setLifecycle(threadID: second, lifecycle: .done, pinned: nil))
        #expect(other.thread(second).unreviewedTurnID == nil)
        try other.run(.setLifecycle(threadID: second, lifecycle: .active, pinned: nil))
        #expect(other.thread(second).status == .idle)
    }

    @Test func slashCommandsPublishedUpdatesInstanceRecord() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        let commands = [
            SlashCommandInfo(name: "imagegen", description: "Generate images", kind: .skill),
            SlashCommandInfo(name: "compact", description: "Compact context", kind: .command),
        ]
        try h.agent(thread, turnID, .slashCommandsPublished(commands))
        #expect(h.state.instances[h.codex]?.slashCommands == commands)
        // Re-publishing identical commands emits no redundant instance touch.
        let decision = try h.run(.agentEvents([AgentEventEnvelope(threadID: thread, sessionID: h.session(of: turnID),
                                                                  turnID: turnID, event: .slashCommandsPublished(commands))]), origin: .system)
        #expect(decision.events.isEmpty)
    }

    @Test func liveChangeStatsUpdatesOnlyActiveUnsettledTurn() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))

        let live = ChangeStats(files: 3, additions: 25, deletions: 4)
        let first = try h.run(.updateLiveChangeStats(threadID: thread, turnID: turnID, stats: live), origin: .system)
        #expect(!first.events.isEmpty)
        #expect(h.thread(thread).changeStats == live)
        #expect(h.thread(thread).status == .running)
        #expect(h.thread(thread).unreviewedTurnID == nil)
        #expect(h.turn(turnID).changeStats == nil)

        // Identical stats emit no redundant event.
        #expect(try h.run(.updateLiveChangeStats(threadID: thread, turnID: turnID, stats: live), origin: .system).events.isEmpty)

        // Mismatched turn ID is ignored.
        let wrongTurn = TurnID.make()
        let stale = ChangeStats(files: 9, additions: 99, deletions: 0)
        #expect(try h.run(.updateLiveChangeStats(threadID: thread, turnID: wrongTurn, stats: stale), origin: .system).events.isEmpty)
        #expect(h.thread(thread).changeStats == live)

        // While settlingTurnID != nil (turn completed, awaiting after-checkpoint), live updates are ignored.
        try h.agent(thread, turnID, .turnCompleted(.completed))
        #expect(h.thread(thread).settlingTurnID == turnID)
        #expect(try h.run(.updateLiveChangeStats(threadID: thread, turnID: turnID, stats: stale), origin: .system).events.isEmpty)
        #expect(h.thread(thread).changeStats == live)

        // Once settled, live updates for that turn remain ignored.
        let finalStats = ChangeStats(files: 4, additions: 30, deletions: 5)
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .after, ref: "after-1",
                                      stats: finalStats, turnStats: finalStats), origin: .system)
        #expect(h.thread(thread).settlingTurnID == nil)
        #expect(h.thread(thread).changeStats == finalStats)
        #expect(try h.run(.updateLiveChangeStats(threadID: thread, turnID: turnID, stats: stale), origin: .system).events.isEmpty)
        #expect(h.thread(thread).changeStats == finalStats)
    }

    @Test func setSelectionRuntimeModeUpdatesLiveSessionAndSettlesEligibleOpenRequests() throws {
        var h = Harness()
        let agy = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bf")
        h.state.instances[agy] = InstanceRecord(
            id: agy,
            driver: "antigravity",
            authMode: .vendorCLI,
            state: .ready,
            capabilities: Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess]),
            models: [ModelInfo(id: "gemini-4-hydrogen", isDefault: true)]
        )
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project, instance: agy)
        let turnID = try #require(turn)
        let session = h.session(of: turnID)
        _ = h.takeOutbox()

        // Start explicitly in .supervised so req-mcp stays open until switched to .auto.
        try h.run(.setSelection(threadID: thread, selection: nil, runtimeMode: .supervised, workMode: nil))
        _ = h.takeOutbox()

        try h.agent(thread, turnID,
                    .sessionReady(nativeSessionID: "s-agy"),
                    .turnStarted(nativeTurnID: "turn-1"),
                    .requestOpened(AgentRequest(
                        nativeID: "req-mcp", kind: .permissionApproval, reason: "MCP Tool veil_browser_open",
                        options: [DecisionOption(id: "allow", kind: .accept), DecisionOption(id: "deny", kind: .decline)],
                        autoApproveAfterGuardrails: true, builtinVeilMCP: true
                    )),
                    .requestOpened(AgentRequest(
                        nativeID: "req-cmd", kind: .commandApproval, command: "ls -la", cwd: "/Users/me/src/app",
                        options: [DecisionOption(id: "allow", kind: .accept), DecisionOption(id: "deny", kind: .decline)],
                        autoApproveAfterGuardrails: true, builtinVeilMCP: false
                    )))
        #expect(h.turn(turnID).status == .waitingRequest)
        _ = h.takeOutbox()

        // Switching to .auto notifies the live session and settles only the built-in MCP request.
        try h.run(.setSelection(threadID: thread, selection: nil, runtimeMode: .auto, workMode: nil))
        let autoEffects = h.takeOutbox()
        #expect(autoEffects.contains(.setRuntimeMode(sessionID: session, runtimeMode: .auto)))
        #expect(autoEffects.contains { effect in
            if case let .deliverDecision(s, _, native, _, decision) = effect {
                return s == session && native == "req-mcp" && decision.kind == .accept && decision.optionID == "allow"
            }
            return false
        })
        #expect(!autoEffects.contains { effect in
            if case let .deliverDecision(_, _, native, _, _) = effect { return native == "req-cmd" }
            return false
        })
        #expect(h.turn(turnID).status == .waitingRequest)

        // Switching to .fullAccess notifies the live session and settles the remaining command approval.
        try h.run(.setSelection(threadID: thread, selection: nil, runtimeMode: .fullAccess, workMode: nil))
        let fullEffects = h.takeOutbox()
        #expect(fullEffects.contains(.setRuntimeMode(sessionID: session, runtimeMode: .fullAccess)))
        #expect(fullEffects.contains { effect in
            if case let .deliverDecision(s, _, native, _, decision) = effect {
                return s == session && native == "req-cmd" && decision.kind == .accept && decision.optionID == "allow"
            }
            return false
        })
        #expect(h.turn(turnID).status == .running)
    }
}
