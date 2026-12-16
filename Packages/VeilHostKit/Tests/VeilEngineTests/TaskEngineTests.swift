import Foundation
import GRDB
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct TaskEngineTests {
    private func makeStore() throws -> (EngineStore, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-task-eng-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return (try EngineStore(path: "\(dir)/state.sqlite"), dir)
    }

    private func cleanup(_ dir: String) {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func taskSpec(project: ProjectID?, title: String? = "Fix login", requirements: String = "Fix login bug",
                          assignee: TaskAssignee? = nil, source: TaskSource = .home,
                          trackThreadID: ThreadID? = nil) -> NewTask {
        NewTask(projectID: project, title: title, requirements: requirements, acceptanceCriteria: "Tests pass",
                attachments: [], threadRefs: [], assignee: assignee, source: source,
                launch: TaskLaunchOptions(workspaceMode: project == nil ? .scratch : .worktree, baseBranch: nil,
                                          runtimeMode: .autoAcceptEdits, workMode: .direct),
                trackThreadID: trackThreadID)
    }

    private func startSpec(_ h: Harness, project: ProjectID?, mode: WorkspaceMode = .main, text: String = "Fix login bug",
                           role: RoleAssignment? = nil) -> NewThread {
        var msg = MessageInput(text: text)
        msg.role = role
        return NewThread(projectID: project, title: "Fix login", workspaceMode: mode,
                         selection: ModelSelection(instance: h.codex), runtimeMode: .autoAcceptEdits,
                         initialMessage: msg)
    }

    private func settleTurn(_ h: inout Harness, thread: ThreadID, turn: TurnID, reply: String = "Done",
                            withChange: Bool = true, checkpoint: String? = "cp-1") throws {
        try h.agent(thread, turn, .turnStarted(nativeTurnID: "nt-\(turn.rawValue)"))
        if withChange {
            try h.agent(thread, turn, .itemStarted(AgentItem(nativeID: "fc-\(turn.rawValue)", kind: .fileChange, text: "a.swift")))
            try h.agent(thread, turn, .itemCompleted(AgentItem(nativeID: "fc-\(turn.rawValue)", kind: .fileChange, status: .completed, text: "a.swift")))
        }
        try h.agent(thread, turn, .itemStarted(AgentItem(nativeID: "msg-\(turn.rawValue)", kind: .assistantMessage, text: reply)))
        try h.agent(thread, turn, .itemCompleted(AgentItem(nativeID: "msg-\(turn.rawValue)", kind: .assistantMessage, status: .completed, text: reply)))
        try h.agent(thread, turn, .turnCompleted(.completed))
        let outbox = h.takeOutbox()
        for effect in outbox {
            if case let .captureCheckpoint(cap) = effect {
                try h.run(.checkpointCaptured(
                    threadID: thread, turnID: turn, phase: cap.phase,
                    ref: checkpoint,
                    stats: withChange ? ChangeStats(files: 1, additions: 5, deletions: 1) : ChangeStats(),
                    changedPaths: withChange ? ["a.swift"] : nil
                ), origin: .system)
            }
        }
    }

    // MARK: ENG-01..04, ENG-06..09, ENG-13: Full 3-round lifecycle + persistence across restart

    @Test func fullThreeRoundLifecyclePersistsAcrossRestart() async throws {
        let (store, dir) = try makeStore()
        defer { cleanup(dir) }
        let processor = try CommandProcessor(store: store, config: EngineConfig(worktreesRoot: "\(dir)/wt", scratchRoot: "\(dir)/sc"),
                                             bootID: "boot-1", effects: nil)

        let h = Harness()
        let codex = h.codex
        var codexInstance = h.state.instances[codex]!
        codexInstance.capabilities.compaction = true
        _ = try await processor.submit(CommandEnvelope(id: CommandID.make(), origin: .system, issuedAt: Date(),
                                                       command: .upsertInstances([codexInstance])) )
        let pReceipt = try await processor.submit(CommandEnvelope(
            id: CommandID.make(), origin: .local, issuedAt: Date(),
            command: .addProject(rootPath: "\(dir)/repo", name: "repo", git: GitInfo(isRepository: true, defaultBranch: "main", currentBranch: "main"))
        ))
        guard case let .project(projectID, _) = pReceipt.result else { Issue.record("expected project"); return }

        // 1. Create Todo task.
        let assignee = TaskAssignee.agent(selection: ModelSelection(instance: codex), driver: "codex", model: "gpt-5")
        let cReceipt = try await processor.submit(CommandEnvelope(
            id: CommandID.make(), origin: .local, issuedAt: Date(),
            command: .task(.create(taskSpec(project: projectID, assignee: assignee), start: nil))
        ))
        guard case let .task(taskID, thread: initialThread, alreadyApplied: false) = cReceipt.result, initialThread == nil else {
            Issue.record("expected todo task"); return
        }
        let stageAfterCreate = await processor.read { $0.tasks[taskID]?.stage }
        #expect(stageAfterCreate == .todo)

        // 2. Start task -> inProgress, round 1.
        let sReceipt = try await processor.submit(CommandEnvelope(
            id: CommandID.make(), origin: .local, issuedAt: Date(),
            command: .task(.start(taskID: taskID, spec: startSpec(h, project: projectID, mode: .main), assignee: assignee))
        ))
        guard case let .task(_, thread: maybeThread, alreadyApplied: false) = sReceipt.result,
              let threadID = maybeThread else { Issue.record("expected bound thread"); return }
        let afterStart = await processor.read { $0 }
        #expect(afterStart.tasks[taskID]?.stage == .inProgress)
        #expect(afterStart.tasks[taskID]?.roundCount == 1)
        #expect(afterStart.threads[threadID]?.taskID == taskID)

        // Complete round 1, request changes via task.review (round 2), request changes via direct send (round 3), then accept.
        for roundIdx in 1...3 {
            let turnID = try #require(await processor.read { $0.threads[threadID]?.activeTurnID })
            let sessionID = try #require(await processor.read { $0.turns[turnID]?.sessionID })
            _ = try await processor.submit(CommandEnvelope(id: CommandID.make(), origin: .system, issuedAt: Date(), command: .agentEvents([
                AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .sessionReady(nativeSessionID: "ns-1")),
                AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .turnStarted(nativeTurnID: "nt-\(roundIdx)")),
                AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .itemCompleted(AgentItem(nativeID: "m-\(roundIdx)", kind: .assistantMessage, status: .completed, text: "Round \(roundIdx)"))),
                AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .turnCompleted(.completed)),
            ])))
            _ = try await processor.submit(CommandEnvelope(
                id: CommandID.make(), origin: .system, issuedAt: Date(),
                command: .checkpointCaptured(threadID: threadID, turnID: turnID, phase: .after,
                                             ref: "cp-\(roundIdx)",
                                             stats: ChangeStats(files: 1, additions: roundIdx, deletions: 0),
                                             changedPaths: ["a.swift"])
            ))
            let task = try #require(await processor.read { $0.tasks[taskID] })
            #expect(task.stage == .awaitingReview)
            let delivery = try #require(task.currentDelivery)

            if roundIdx == 1 {
                // Round 1 -> request changes via task.review.
                _ = try await processor.submit(CommandEnvelope(
                    id: CommandID.make(), origin: .local, issuedAt: Date(),
                    command: .task(.review(taskID: taskID, deliveryID: delivery.id, verdict: .changesRequested,
                                           comment: "Add unit tests", followUp: MessageInput(text: "Add unit tests")))
                ))
                let afterRev1 = await processor.read { $0.tasks[taskID] }
                #expect(afterRev1?.stage == .inProgress)
                #expect(afterRev1?.roundCount == 2)
            } else if roundIdx == 2 {
                // Round 2 -> compaction must NOT invalidate delivery or add a round!
                let compReceipt = try await processor.submit(CommandEnvelope(
                    id: CommandID.make(), origin: .local, issuedAt: Date(),
                    command: .sendMessage(threadID: threadID, message: MessageInput(text: "/compact"), delivery: .queue, route: nil)
                ))
                if case let .sent(compTurn, _, _) = compReceipt.result {
                    let compSession = await processor.read { $0.turns[compTurn]?.sessionID }
                    if let compSession {
                        _ = try await processor.submit(CommandEnvelope(id: CommandID.make(), origin: .system, issuedAt: Date(), command: .agentEvents([
                            AgentEventEnvelope(threadID: threadID, sessionID: compSession, turnID: compTurn, event: .turnStarted(nativeTurnID: "cmp")),
                            AgentEventEnvelope(threadID: threadID, sessionID: compSession, turnID: compTurn, event: .turnCompleted(.completed)),
                        ])))
                        if await processor.read({ $0.threads[threadID]?.settlingTurnID }) == compTurn {
                            _ = try await processor.submit(CommandEnvelope(
                                id: CommandID.make(), origin: .system, issuedAt: Date(),
                                command: .checkpointCaptured(threadID: threadID, turnID: compTurn, phase: .after,
                                                             ref: "cp-2", stats: ChangeStats(files: 1, additions: 2, deletions: 0),
                                                             changedPaths: ["a.swift"])
                            ))
                        }
                    }
                }
                let afterComp = await processor.read { $0.tasks[taskID] }
                #expect(afterComp?.stage == .awaitingReview)
                #expect(afterComp?.currentDelivery?.id == delivery.id)
                #expect(afterComp?.roundCount == 2)

                // Direct send while awaitingReview == request changes (ENG-07).
                _ = try await processor.submit(CommandEnvelope(
                    id: CommandID.make(), origin: .local, issuedAt: Date(),
                    command: .sendMessage(threadID: threadID, message: MessageInput(text: "Fix edge case"), delivery: .queue, route: nil)
                ))
                let afterDirect = await processor.read { $0.tasks[taskID] }
                #expect(afterDirect?.stage == .inProgress)
                #expect(afterDirect?.roundCount == 3)
            } else {
                // Round 3 -> accept.
                let revReceipt = try await processor.submit(CommandEnvelope(
                    id: CommandID.make(), origin: .local, issuedAt: Date(),
                    command: .task(.review(taskID: taskID, deliveryID: delivery.id, verdict: .accepted, comment: nil, followUp: nil))
                ))
                if case let .task(_, _, applied) = revReceipt.result { #expect(!applied) }
                // Duplicate accept on same delivery -> idempotent alreadyApplied = true (ENG-08).
                let dupReceipt = try await processor.submit(CommandEnvelope(
                    id: CommandID.make(), origin: .local, issuedAt: Date(),
                    command: .task(.review(taskID: taskID, deliveryID: delivery.id, verdict: .accepted, comment: nil, followUp: nil))
                ))
                if case let .task(_, _, applied) = dupReceipt.result { #expect(applied) }
                // Stale delivery ID fails (ENG-08).
                await #expect(throws: DomainError.self) {
                    _ = try await processor.submit(CommandEnvelope(
                        id: CommandID.make(), origin: .local, issuedAt: Date(),
                        command: .task(.review(taskID: taskID, deliveryID: TaskDeliveryID.make(), verdict: .accepted, comment: nil, followUp: nil))
                    ))
                }
            }
        }

        // Terminal task is no longer active in shell (ENG-13), excluded from cold boot load, and full history loads from SQLite!
        let afterAccept = await processor.read { $0.tasks[taskID] }
        #expect(afterAccept?.isActiveInShell == false)
        let reopenedStore = try EngineStore(path: "\(dir)/state.sqlite")
        let reloaded = try reopenedStore.load(config: EngineConfig(worktreesRoot: "\(dir)/wt", scratchRoot: "\(dir)/sc"), bootID: "boot-2")
        #expect(reloaded.state.tasks[taskID] == nil)
        let detail = try #require(try reopenedStore.taskDetail(taskID))
        #expect(detail.task.stage == .done)
        #expect(detail.rounds.count == 3)
        #expect(detail.deliveries.count == 3)
        #expect(detail.reviews.count == 3)
        #expect(detail.reviews.first?.verdict == .accepted)

        // Sending to done task thread is rejected with task.closed.
        do {
            _ = try await processor.submit(CommandEnvelope(
                id: CommandID.make(), origin: .local, issuedAt: Date(),
                command: .sendMessage(threadID: threadID, message: MessageInput(text: "more"), delivery: .queue, route: nil)
            ))
            Issue.record("expected task.closed")
        } catch let err as DomainError {
            #expect(err.code == VPErrorCode.taskClosed)
        }

        // Reopen restores awaitingReview & active set (ENG-09).
        _ = try await processor.submit(CommandEnvelope(
            id: CommandID.make(), origin: .local, issuedAt: Date(),
            command: .task(.reopen(taskID: taskID))
        ))
        let afterReopen = await processor.read { $0.tasks[taskID] }
        #expect(afterReopen?.stage == .awaitingReview)
        #expect(afterReopen?.latestReview?.reverted == true)
    }

    // MARK: ENG-03, ENG-11: Thread binding & Thread guard table (§5.4)

    @Test func threadBindingAndGuardRulesAreEnforced() throws {
        var h = Harness()
        let project = try h.addProject()
        let (threadID, turnID) = try h.createThread(project: project, mode: .main, message: "Work on feature")
        let tid = try #require(turnID)
        try settleTurn(&h, thread: threadID, turn: tid)

        // Track existing ordinary thread in place.
        let created = try h.run(.task(.create(taskSpec(project: project, trackThreadID: threadID), start: nil)))
        guard case let .task(taskID, thread: bound, alreadyApplied: false) = created.result else {
            Issue.record("expected tracked task"); return
        }
        #expect(bound == threadID)
        #expect(h.state.tasks[taskID]?.stage == .awaitingReview)

        // Reject binding an already-bound thread.
        #expect(throws: DomainError.self) {
            try h.run(.task(.create(taskSpec(project: project, trackThreadID: threadID), start: nil)))
        }

        // Guard table §5.4: done and later rejected on task threads; archiving an active task cancels it.
        for lifecycle: ThreadLifecycle in [.done, .later] {
            #expect(throws: DomainError.self) {
                try h.run(.setLifecycle(threadID: threadID, lifecycle: lifecycle, pinned: nil))
            }
        }

        // Non-local origin cannot invoke task commands (ENG-04).
        #expect(throws: DomainError.self) {
            try h.run(.task(.cancel(taskID: taskID)), origin: .system)
        }

        // Reject comment-less changesRequested (ENG-08).
        let delID = try #require(h.state.tasks[taskID]?.currentDelivery?.id)
        do {
            try h.run(.task(.review(taskID: taskID, deliveryID: delID, verdict: .changesRequested, comment: "   ", followUp: nil)))
            Issue.record("expected task.comment_required")
        } catch let err as DomainError {
            #expect(err.code == VPErrorCode.taskCommentRequired)
        }

        // §5.4: archiving an active task thread cancels the task; archiving a terminal task archives the task.
        try h.run(.setLifecycle(threadID: threadID, lifecycle: .archived, pinned: nil))
        #expect(h.state.threads[threadID]?.lifecycle == .archived)
        #expect(h.state.tasks[taskID]?.stage == .cancelled)
        try h.run(.setLifecycle(threadID: threadID, lifecycle: .archived, pinned: nil))
        #expect(h.state.tasks[taskID]?.archived == true)
    }

    // MARK: ENG-05, ENG-12: Pure derivation + own request vs child request attribution

    @Test func derivationDistinguishesOwnRequestFromChildRequest() throws {
        var h = Harness()
        let project = try h.addProject()
        let assignee = TaskAssignee.agent(selection: ModelSelection(instance: h.codex), driver: "codex", model: "gpt-5")
        var parentSpec = startSpec(h, project: project, mode: .main)
        parentSpec.workMode = .orchestrated
        let created = try h.run(.task(.create(taskSpec(project: project, assignee: assignee),
                                              start: parentSpec)))
        guard case let .task(taskID, thread: maybeParent, _) = created.result,
              let parentThread = maybeParent else { Issue.record("expected started task"); return }
        let parentTurn = try #require(h.thread(parentThread).activeTurnID)
        try h.agent(parentThread, parentTurn, .turnStarted(nativeTurnID: "p1"))

        // Spawn a child thread under parentThread and open a request on the child.
        let childRole = RoleAssignment(id: "worker", selection: ModelSelection(instance: h.codex),
                                       ceiling: .supervised, readOnly: false, isolated: false,
                                       instructions: "", concurrent: 1, fallback: false)
        var childSpec = NewThread(projectID: project, title: "Child", workspaceMode: .main,
                                  selection: ModelSelection(instance: h.codex), runtimeMode: .supervised,
                                  initialMessage: MessageInput(text: "Subwork"))
        childSpec.delegation = Delegation(parent: parentThread, source: parentTurn, role: childRole,
                                          maxSeconds: 600, maxTokens: 100_000)
        let childDec = try h.run(.delegate(childSpec, maxDepth: 3, maxFanout: 4), origin: .agent(parentThread))
        guard case let .thread(childThread, maybeChildTurn) = childDec.result,
              let childTurn = maybeChildTurn else { Issue.record("expected child"); return }
        try h.agent(childThread, childTurn, .turnStarted(nativeTurnID: "c1"))
        try h.agent(childThread, childTurn, .requestOpened(AgentRequest(nativeID: "cr1", kind: .commandApproval, command: "ls")))

        // Child has open request -> parent task stays inProgress with .childNeedsYou (ENG-12)!
        let duringChildWait = try #require(h.state.tasks[taskID])
        #expect(duringChildWait.stage == .inProgress)
        #expect(duringChildWait.substate == .childNeedsYou)
        #expect(duringChildWait.blockingRequestID == nil)

        // Now parent itself opens a question -> parent task moves to needsYou!
        try h.agent(parentThread, parentTurn, .requestOpened(AgentRequest(nativeID: "pr1", kind: .question, reason: "Confirm?")))
        let duringOwnWait = try #require(h.state.tasks[taskID])
        #expect(duringOwnWait.stage == .needsYou)
        #expect(duringOwnWait.substate == .needsAnswer)
        #expect(duringOwnWait.blockingRequestID != nil)

        // Pure derivation matches stored derivation identically (ENG-05).
        let derived = TaskDerivation.derive(task: duringOwnWait, state: h.state)
        #expect(derived.stage == duringOwnWait.stage)
        #expect(derived.substate == duringOwnWait.substate)
        #expect(derived.blockingRequestID == duringOwnWait.blockingRequestID)
    }

    // MARK: ENG-06, ENG-10, ENG-14: Pause, Manual Deliver, Untrack, Restart Recovery

    @Test func pauseManualDeliverUntrackAndRestartRecovery() throws {
        var h = Harness()
        let project = try h.addProject()
        let assignee = TaskAssignee.agent(selection: ModelSelection(instance: h.codex), driver: "codex", model: "gpt-5")
        var parentSpec = startSpec(h, project: project, mode: .main)
        parentSpec.workMode = .orchestrated
        let created = try h.run(.task(.create(taskSpec(project: project, assignee: assignee),
                                              start: parentSpec)))
        guard case let .task(taskID, thread: maybeThread, _) = created.result,
              let threadID = maybeThread else { Issue.record("expected started task"); return }
        let turnID = try #require(h.thread(threadID).activeTurnID)
        try h.agent(threadID, turnID, .turnStarted(nativeTurnID: "nt-1"))

        // User stops turn -> paused (inProgress / paused), NOT awaitingReview (ENG-06).
        try h.run(.interruptTurn(threadID: threadID))
        try h.agent(threadID, turnID, .turnCompleted(.interrupted))
        for effect in h.takeOutbox() {
            if case let .captureCheckpoint(cap) = effect {
                try h.run(.checkpointCaptured(threadID: threadID, turnID: turnID, phase: cap.phase,
                                              ref: "cp-int", stats: ChangeStats(), changedPaths: nil), origin: .system)
            }
        }
        #expect(h.state.tasks[taskID]?.stage == .inProgress)
        #expect(h.state.tasks[taskID]?.substate == .paused)

        // Manual deliver from paused -> moves to awaitingReview!
        try h.run(.task(.deliver(taskID: taskID, checkpoint: "cp-manual", stats: ChangeStats(files: 1, additions: 2, deletions: 0),
                                 attributedPaths: ["x.swift"], summary: "Manual handoff",
                                 finalReplyItemID: nil, finalReplyText: "Manual handoff", commandEvidence: [])))
        #expect(h.state.tasks[taskID]?.stage == .awaitingReview)
        #expect(h.state.tasks[taskID]?.currentDelivery?.checkpoint == "cp-manual")

        // Re-start work via direct message, then simulate host restart -> needsYou / interrupted (ENG-14).
        try h.run(.sendMessage(threadID: threadID, message: MessageInput(text: "Keep going"), delivery: .queue, route: nil))
        #expect(h.state.tasks[taskID]?.stage == .inProgress)
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.state.tasks[taskID]?.stage == .needsYou)
        #expect(h.state.tasks[taskID]?.substate == .interrupted)

        // Untrack unbinds thread and preserves thread cleanly (ENG-10).
        try h.run(.task(.untrack(taskID: taskID)))
        #expect(h.state.threads[threadID]?.taskID == nil)
        #expect(h.state.tasks[taskID]?.stage == .cancelled)
        #expect(h.state.tasks[taskID]?.threadID == nil)
    }

    // MARK: ENG-15, ENG-16, ENG-17, ENG-18: Delegated subtasks, canDelegate, chat notices

    @Test func delegatedSubtasksAndChatNoticesFollowSpec() throws {
        var h = Harness()
        let project = try h.addProject()
        let lead = MemberRef(id: "mem_lead", name: "Fox", revision: 1, canDelegate: true)
        let worker = MemberRef(id: "mem_worker", name: "Bee", revision: 1, canDelegate: false)

        // Create a group chat thread.
        var chatMsg = MessageInput(text: "Build feature")
        var leadRole = RoleAssignment(id: lead.id, selection: ModelSelection(instance: h.codex),
                                      ceiling: .autoAcceptEdits, readOnly: false, isolated: false,
                                      instructions: "", concurrent: 1, fallback: false)
        leadRole.member = lead
        chatMsg.role = leadRole
        var chatSpec = NewThread(projectID: project, title: "Team", workspaceMode: .main,
                                 selection: ModelSelection(instance: h.codex), runtimeMode: .autoAcceptEdits,
                                 initialMessage: chatMsg)
        chatSpec.chat = ChatBinding(kind: .group)
        let chatDec = try h.run(.createThread(chatSpec))
        guard case let .thread(chatID, maybeChatTurn) = chatDec.result,
              let chatTurn = maybeChatTurn else { Issue.record("expected chat"); return }

        // 1. Task sourced from chat emits task.created & task.delivered notices without adding chat turns (ENG-18).
        let turnsBefore = h.state.turns.values.filter { $0.threadID == chatID }.count
        let chatTaskDec = try h.run(.task(.create(
            taskSpec(project: project, assignee: .agent(selection: ModelSelection(instance: h.codex), driver: "codex", model: "gpt-5"),
                     source: .chatComposer(chatID: chatID)),
            start: startSpec(h, project: project, mode: .main)
        )))
        guard case let .task(_, thread: maybeCT, _) = chatTaskDec.result, let ctID = maybeCT else {
            Issue.record("expected chat task"); return
        }
        let ctTurn = try #require(h.thread(ctID).activeTurnID)
        try settleTurn(&h, thread: ctID, turn: ctTurn)
        let chatNotices = h.state.items.values.filter { $0.threadID == chatID && $0.kind == .notice }.compactMap { $0.notice?.code }
        #expect(chatNotices.contains("task.created"))
        #expect(chatNotices.contains("task.delivered"))
        #expect(h.state.turns.values.filter { $0.threadID == chatID }.count == turnsBefore)

        // 2. Delegated subtask with NO changes auto-completes (ENG-15, ENG-16).
        var workerRole = RoleAssignment(id: worker.id, selection: ModelSelection(instance: h.codex),
                                        ceiling: .autoAcceptEdits, readOnly: false, isolated: false,
                                        instructions: "", concurrent: 1, fallback: false)
        workerRole.member = worker
        var sub1Spec = NewThread(
            projectID: project, title: "Investigate", workspaceMode: .main,
            selection: ModelSelection(instance: h.codex), runtimeMode: .autoAcceptEdits,
            initialMessage: MessageInput(text: "Check logs")
        )
        var sub1Del = Delegation(parent: chatID, source: chatTurn, role: workerRole,
                                 maxSeconds: 600, maxTokens: 100_000)
        sub1Del.returnTo = leadRole
        sub1Spec.delegation = sub1Del
        let sub1Dec = try h.run(.delegate(sub1Spec, maxDepth: 3, maxFanout: 4), origin: .agent(chatID))
        guard case let .thread(sub1Thread, maybeSub1Turn) = sub1Dec.result,
              let sub1Turn = maybeSub1Turn else { Issue.record("expected sub1"); return }
        let sub1TaskID = try #require(h.thread(sub1Thread).taskID)
        #expect(h.state.tasks[sub1TaskID]?.isDelegatedSubtask == true)
        try settleTurn(&h, thread: sub1Thread, turn: sub1Turn, reply: "All clean", withChange: false, checkpoint: nil)
        #expect(h.state.tasks[sub1TaskID]?.stage == .done)
        #expect(h.state.tasks[sub1TaskID]?.hasChanges == false)

        // 3. Delegated subtask WITH changes enters awaitingReview (ENG-16).
        var sub2Spec = NewThread(
            projectID: project, title: "Patch bug", workspaceMode: .main,
            selection: ModelSelection(instance: h.codex), runtimeMode: .autoAcceptEdits,
            initialMessage: MessageInput(text: "Patch bug")
        )
        var sub2Del = Delegation(parent: chatID, source: chatTurn, role: workerRole,
                                 maxSeconds: 600, maxTokens: 100_000)
        sub2Del.returnTo = leadRole
        sub2Spec.delegation = sub2Del
        let sub2Dec = try h.run(.delegate(sub2Spec, maxDepth: 3, maxFanout: 4), origin: .agent(chatID))
        guard case let .thread(sub2Thread, maybeSub2Turn) = sub2Dec.result,
              let sub2Turn = maybeSub2Turn else { Issue.record("expected sub2"); return }
        let sub2TaskID = try #require(h.thread(sub2Thread).taskID)
        try settleTurn(&h, thread: sub2Thread, turn: sub2Turn, reply: "Patched", withChange: true, checkpoint: "cp-sub2")
        #expect(h.state.tasks[sub2TaskID]?.stage == .awaitingReview)
        #expect(h.state.tasks[sub2TaskID]?.hasChanges == true)

        // 4. ENG-17: member task thread honors canDelegate.
        let memberTaskDec = try h.run(.task(.create(
            taskSpec(project: project, assignee: .member(TaskMemberAssignee(
                memberID: lead.id, memberName: lead.name, memberRevision: 1,
                selection: ModelSelection(instance: h.codex), ceiling: .autoAcceptEdits,
                canDelegate: true, usedFallback: false, fallbackFrom: nil, driver: "codex", model: "gpt-5"
            ))),
            start: startSpec(h, project: project, mode: .main, role: leadRole)
        )))
        guard case let .task(_, thread: maybeMT, _) = memberTaskDec.result, let mtID = maybeMT else {
            Issue.record("expected member task"); return
        }
        let mtTurn = try #require(h.thread(mtID).activeTurnID)
        #expect(h.thread(mtID).allowsDelegation(from: h.turn(mtTurn)) == true)
        #expect(h.thread(sub1Thread).allowsDelegation(from: h.turn(sub1Turn)) == false)
    }

    @Test func delegatedSubtaskEmptyDiffWithDistinctCheckpointSHAsAutoCompletesWhileUnaccountedWritesAwaitReview() throws {
        var h = Harness()
        let project = try h.addProject()
        let lead = MemberRef(id: "mem_lead", name: "Fox", revision: 1, canDelegate: true)
        let worker = MemberRef(id: "mem_worker", name: "Bee", revision: 1, canDelegate: false)

        var leadRole = RoleAssignment(id: lead.id, selection: ModelSelection(instance: h.codex),
                                      ceiling: .autoAcceptEdits, readOnly: false, isolated: false,
                                      instructions: "", concurrent: 1, fallback: false)
        leadRole.member = lead
        var chatMsg = MessageInput(text: "Check status")
        chatMsg.role = leadRole
        var chatSpec = NewThread(projectID: project, title: "Team", workspaceMode: .main,
                                 selection: ModelSelection(instance: h.codex), runtimeMode: .autoAcceptEdits,
                                 initialMessage: chatMsg)
        chatSpec.chat = ChatBinding(kind: .group)
        let chatDec = try h.run(.createThread(chatSpec))
        guard case let .thread(chatID, maybeChatTurn) = chatDec.result,
              let chatTurn = maybeChatTurn else { Issue.record("expected chat"); return }
        _ = h.takeOutbox()

        var workerRole = RoleAssignment(id: worker.id, selection: ModelSelection(instance: h.codex),
                                        ceiling: .autoAcceptEdits, readOnly: false, isolated: false,
                                        instructions: "", concurrent: 1, fallback: false)
        workerRole.member = worker

        func delegateSubtask(_ h: inout Harness, title: String, prompt: String) throws -> (ThreadID, TurnID, TaskID) {
            var spec = NewThread(
                projectID: project, title: title, workspaceMode: .main,
                selection: ModelSelection(instance: h.codex), runtimeMode: .autoAcceptEdits,
                initialMessage: MessageInput(text: prompt)
            )
            var del = Delegation(parent: chatID, source: chatTurn, role: workerRole,
                                 maxSeconds: 600, maxTokens: 100_000)
            del.returnTo = leadRole
            spec.delegation = del
            let dec = try h.run(.delegate(spec, maxDepth: 3, maxFanout: 8), origin: .agent(chatID))
            guard case let .thread(threadID, maybeTurnID) = dec.result,
                  let turnID = maybeTurnID else {
                throw DomainError(VPErrorCode.hostInternal)
            }
            let taskID = try #require(h.thread(threadID).taskID)
            _ = h.takeOutbox()
            return (threadID, turnID, taskID)
        }

        // 1. ENG-16 regression: distinct before/after checkpoint SHAs with empty diff (changeStats.files == 0)
        //    must NOT be treated as file changes; delegated Q&A subtask auto-completes.
        let (qaThread, qaTurn, qaTaskID) = try delegateSubtask(&h, title: "Answer QA", prompt: "Explain config")
        try h.run(.checkpointCaptured(
            threadID: qaThread, turnID: qaTurn, phase: .before,
            ref: "sha-before-qa", stats: nil
        ), origin: .system)
        try h.agent(qaThread, qaTurn, .turnStarted(nativeTurnID: "nt-qa"))
        try h.agent(qaThread, qaTurn, .itemStarted(AgentItem(nativeID: "msg-qa", kind: .assistantMessage, text: "No changes needed.")))
        try h.agent(qaThread, qaTurn, .itemCompleted(AgentItem(nativeID: "msg-qa", kind: .assistantMessage, status: .completed, text: "No changes needed.")))
        try h.agent(qaThread, qaTurn, .turnCompleted(.completed))
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(
            threadID: qaThread, turnID: qaTurn, phase: .after,
            ref: "sha-after-qa",
            stats: ChangeStats(files: 0, additions: 0, deletions: 0),
            turnStats: ChangeStats(files: 0, additions: 0, deletions: 0),
            changedPaths: []
        ), origin: .system)
        #expect(h.thread(qaThread).baseCheckpoint == "sha-before-qa")
        #expect(h.thread(qaThread).lastCheckpoint == "sha-after-qa")
        #expect(h.state.tasks[qaTaskID]?.hasChanges == false)
        #expect(h.state.tasks[qaTaskID]?.stage == .done)
        #expect(h.state.tasks[qaTaskID]?.substate == .returned)
        #expect(h.state.tasks[qaTaskID]?.currentDelivery == nil)

        // 2. Protection: a real completed fileChange write still enters awaitingReview even if checkpoint diff stats failed/stayed zero.
        let (writeThread, writeTurn, writeTaskID) = try delegateSubtask(&h, title: "Write file", prompt: "Edit README")
        try h.run(.checkpointCaptured(
            threadID: writeThread, turnID: writeTurn, phase: .before,
            ref: "sha-before-write", stats: nil
        ), origin: .system)
        try h.agent(writeThread, writeTurn, .turnStarted(nativeTurnID: "nt-write"))
        try h.agent(writeThread, writeTurn, .itemStarted(AgentItem(nativeID: "fc-write", kind: .fileChange, text: "README.md")))
        try h.agent(writeThread, writeTurn, .itemCompleted(AgentItem(nativeID: "fc-write", kind: .fileChange, status: .completed, text: "README.md")))
        try h.agent(writeThread, writeTurn, .itemCompleted(AgentItem(nativeID: "msg-write", kind: .assistantMessage, status: .completed, text: "Updated README.")))
        try h.agent(writeThread, writeTurn, .turnCompleted(.completed))
        _ = h.takeOutbox()
        try h.run(.workspaceCheckpointFailed(
            threadID: writeThread, turnID: writeTurn, error: DomainError(VPErrorCode.hostInternal)
        ), origin: .system)
        #expect(h.thread(writeThread).changeStats.files == 0)
        #expect(h.state.tasks[writeTaskID]?.hasChanges == true)
        #expect(h.state.tasks[writeTaskID]?.stage == .awaitingReview)
        #expect(h.state.tasks[writeTaskID]?.currentDelivery?.hasChanges == true)

        // 3. Real diff stats without a fileChange item (e.g. shell command edit) still enters awaitingReview.
        let (shellThread, shellTurn, shellTaskID) = try delegateSubtask(&h, title: "Shell edit", prompt: "Generate file")
        try h.run(.checkpointCaptured(
            threadID: shellThread, turnID: shellTurn, phase: .before,
            ref: "sha-before-shell", stats: nil
        ), origin: .system)
        try h.agent(shellThread, shellTurn, .turnStarted(nativeTurnID: "nt-shell"))
        try h.agent(shellThread, shellTurn, .itemCompleted(AgentItem(nativeID: "msg-shell", kind: .assistantMessage, status: .completed, text: "Generated output.")))
        try h.agent(shellThread, shellTurn, .turnCompleted(.completed))
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(
            threadID: shellThread, turnID: shellTurn, phase: .after,
            ref: "sha-after-shell",
            stats: ChangeStats(files: 1, additions: 4, deletions: 0),
            turnStats: ChangeStats(files: 1, additions: 4, deletions: 0),
            changedPaths: ["generated.txt"]
        ), origin: .system)
        #expect(h.state.tasks[shellTaskID]?.hasChanges == true)
        #expect(h.state.tasks[shellTaskID]?.stage == .awaitingReview)

        // 4. Declined fileChange item with empty diff does NOT mark hasChanges.
        let (declinedThread, declinedTurn, declinedTaskID) = try delegateSubtask(&h, title: "Declined edit", prompt: "Try edit")
        try h.run(.checkpointCaptured(
            threadID: declinedThread, turnID: declinedTurn, phase: .before,
            ref: "sha-before-declined", stats: nil
        ), origin: .system)
        try h.agent(declinedThread, declinedTurn, .turnStarted(nativeTurnID: "nt-declined"))
        try h.agent(declinedThread, declinedTurn, .itemCompleted(AgentItem(nativeID: "fc-declined", kind: .fileChange, status: .declined, text: "README.md")))
        try h.agent(declinedThread, declinedTurn, .itemCompleted(AgentItem(nativeID: "msg-declined", kind: .assistantMessage, status: .completed, text: "Skipped edit.")))
        try h.agent(declinedThread, declinedTurn, .turnCompleted(.completed))
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(
            threadID: declinedThread, turnID: declinedTurn, phase: .after,
            ref: "sha-after-declined",
            stats: ChangeStats(files: 0, additions: 0, deletions: 0),
            turnStats: ChangeStats(files: 0, additions: 0, deletions: 0),
            changedPaths: []
        ), origin: .system)
        #expect(h.state.tasks[declinedTaskID]?.hasChanges == false)
        #expect(h.state.tasks[declinedTaskID]?.stage == .done)
        #expect(h.state.tasks[declinedTaskID]?.substate == .returned)
    }

    // MARK: HOST-08: Database Format Version Stamp & Safe Archive

    @Test func incompatibleDatabaseIsRefusedWithoutModificationAndCanBeArchived() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-fmt-\(UUID().uuidString.prefix(8))").path
        defer { cleanup(dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let dbPath = "\(dir)/state.sqlite"

        // Create an old-format SQLite DB (user_version = 0, existing thread table).
        do {
            let db = try DatabaseQueue(path: dbPath)
            try db.write { conn in
                try conn.execute(sql: "CREATE TABLE thread (id TEXT PRIMARY KEY); INSERT INTO thread VALUES ('thr_old');")
                try conn.execute(sql: "PRAGMA user_version = 0")
            }
        }
        let beforeData = try Data(contentsOf: URL(fileURLWithPath: dbPath))

        // Opening EngineStore refuses with DatabaseFormatError and does NOT touch the file.
        do {
            _ = try EngineStore(path: dbPath)
            Issue.record("expected DatabaseFormatError")
        } catch let err as DatabaseFormatError {
            #expect(err.found == 0)
            #expect(err.expected == EngineStore.formatVersion)
        }
        let afterData = try Data(contentsOf: URL(fileURLWithPath: dbPath))
        #expect(beforeData == afterData)

        // Confirming archive renames old DB and preserves contents, then fresh EngineStore opens cleanly.
        let archived = try EngineStore.archiveIncompatibleDatabase(at: dbPath)
        #expect(FileManager.default.fileExists(atPath: archived))
        #expect(try Data(contentsOf: URL(fileURLWithPath: archived)) == beforeData)
        #expect(!FileManager.default.fileExists(atPath: dbPath))

        let fresh = try EngineStore(path: dbPath)
        #expect(try fresh.listTasks(includeTerminal: true, includeArchived: true).tasks.isEmpty)
    }
}
