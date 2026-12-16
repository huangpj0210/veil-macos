import Foundation
import VeilProtocol

extension DecisionContext {
    // MARK: Thread Send & Rollback Hooks (ENG-07, ENG-08, ENG-11)

    mutating func prepareTaskSend(threadID: ThreadID, message: inout MessageInput, delivery: Delivery) throws -> (taskID: TaskID, trigger: TaskRoundTrigger?)? {
        guard let taskID = state.threads[threadID]?.taskID, var record = state.tasks[taskID] else { return nil }
        let isCompaction = message.text.trimmingCharacters(in: .whitespacesAndNewlines) == "/compact"
            && message.attachments.isEmpty && message.threadRefs.isEmpty
        if record.stage == .done || record.stage == .cancelled {
            throw DomainError(VPErrorCode.taskClosed, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        // Keep member identity attached on follow-up messages to member tasks.
        if message.role == nil, case let .member(m) = record.assignee, let thread = state.threads[threadID] {
            message.role = m.asRoleAssignment(fallbackSelection: thread.selection)
        }
        if isCompaction || delivery == .steer { return nil }

        // Sending directly while awaiting review == requesting changes (ENG-07).
        if record.stage == .awaitingReview, var del = record.currentDelivery, !del.superseded {
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            del.superseded = true
            recordHistory(del)
            let review = TaskReviewRecord(id: mint.next(), taskID: taskID, deliveryID: del.id,
                                          verdict: .changesRequested, comment: trimmed, createdAt: now, reverted: false)
            recordHistory(review)
            if var prevRound = record.currentRound {
                prevRound.outcome = .changesRequested
                prevRound.reviewComment = trimmed
                prevRound.completedAt = prevRound.completedAt ?? now
                recordHistory(prevRound)
            }
            record.currentDelivery = del
            record.latestReview = review
            put(record)
            return (taskID, .changesRequested)
        }
        if record.roundCount == 0 {
            return (taskID, .initial)
        }
        if record.stage == .needsYou {
            return (taskID, .resumed)
        }
        if record.substate == .paused {
            return (taskID, .continued)
        }
        return nil
    }

    mutating func finishTaskSend(_ info: (taskID: TaskID, trigger: TaskRoundTrigger?)?, turnID: TurnID, itemID: ItemID) {
        guard let info, let trigger = info.trigger, var record = state.tasks[info.taskID] else { return }
        startNextRound(&record, trigger: trigger, turnID: turnID, itemID: itemID)
    }

    mutating func startNextRound(_ record: inout TaskRecord, trigger: TaskRoundTrigger, turnID: TurnID, itemID: ItemID) {
        let turn = state.turns[turnID]
        let selection = turn?.selection ?? record.assignee?.selection ?? state.threads[record.threadID!]?.selection ?? ModelSelection(instance: InstanceID(""))
        let driver = turn?.driver ?? state.instances[selection.instance]?.driver ?? record.assignee?.driver ?? ""
        let memberName: String? = if case let .member(m) = record.assignee { m.memberName } else { nil }
        let usedFallback = turn?.role?.fallback ?? { if case let .member(m) = record.assignee { return m.usedFallback } else { return false } }()
        let fallbackFrom: String? = if case let .member(m) = record.assignee { m.fallbackFrom } else { nil }

        let nextNumber = record.roundCount + 1
        let round = TaskRoundRecord(
            id: mint.next(), taskID: record.id, number: nextNumber, trigger: trigger,
            startTurnID: turnID, startItemID: itemID, endTurnID: nil,
            driver: driver, selection: selection, memberID: record.assignee?.memberID,
            memberName: memberName, usedFallback: usedFallback, fallbackFrom: fallbackFrom,
            startedAt: now, completedAt: nil, outcome: .running, reviewComment: nil
        )
        recordHistory(round)
        record.roundCount = nextNumber
        record.currentRound = round
        record.startedAt = record.startedAt ?? now
        record.statusError = nil
        record.updatedAt = now
        put(record)
    }

    mutating func handleTaskRollback(threadID: ThreadID) {
        guard let taskID = state.threads[threadID]?.taskID, var record = state.tasks[taskID] else { return }
        if var del = record.currentDelivery, !del.superseded {
            del.superseded = true
            recordHistory(del)
            record.currentDelivery = del
        }
        record.settledTurnID = nil
        record.updatedAt = now
        put(record)
    }

    mutating func cancelTasksForDeletedProject(_ projectID: ProjectID) {
        let projectTasks = state.tasks.values
            .filter { $0.projectID == projectID }
            .sorted { $0.id < $1.id }
        for var record in projectTasks {
            if !record.stage.isTerminal {
                record.cancelled = true
                record.stage = .cancelled
                record.substate = .none
                record.completedAt = now
                if var round = record.currentRound, round.outcome == .running {
                    round.outcome = .cancelled
                    round.completedAt = now
                    recordHistory(round)
                    record.currentRound = round
                }
            }
            record.projectID = nil
            record.updatedAt = now
            put(record)
        }
    }

    /// Creates a delegated subtask record atomically alongside a writable member delegation (ENG-15).
    mutating func createDelegatedSubtaskIfNeeded(childThreadID: ThreadID, turnID: TurnID?, job: Delegation, spec: NewThread) {
        guard let parent = state.threads[job.parent] else { return }
        let isTeamParent = parent.chat != nil || parent.taskID != nil
        guard isTeamParent, !job.role.readOnly, job.question != true, job.managed != true,
              let member = job.role.member else { return }
        let taskID: TaskID = mint.next()
        guard var child = state.threads[childThreadID] else { return }
        child.taskID = taskID
        child.lastMemberID = member.id
        put(child)

        let driver = state.instances[job.role.selection.instance]?.driver
        let model = job.role.selection.model
        let memberAssignee = TaskMemberAssignee(
            memberID: member.id, memberName: member.name, memberRevision: member.revision,
            selection: job.role.selection, ceiling: job.role.ceiling, canDelegate: member.canDelegate,
            usedFallback: job.role.fallback, fallbackFrom: nil, driver: driver, model: model
        )
        let turn = turnID.flatMap { state.turns[$0] }
        let title = child.title ?? ShortTitleFormatter.make(from: spec.initialMessage?.text ?? "") ?? "Task"
        let round = TaskRoundRecord(
            id: mint.next(), taskID: taskID, number: 1, trigger: .initial,
            startTurnID: turnID, startItemID: turn?.inputItemIDs.first, endTurnID: nil,
            driver: driver ?? "", selection: job.role.selection, memberID: member.id,
            memberName: member.name, usedFallback: job.role.fallback, fallbackFrom: nil,
            startedAt: now, completedAt: nil, outcome: .running, reviewComment: nil
        )
        recordHistory(round)

        let record = TaskRecord(
            id: taskID, projectID: child.projectID, title: title, userRenamed: false,
            requirements: spec.initialMessage?.text ?? title, acceptanceCriteria: "",
            attachments: spec.initialMessage?.attachments ?? [], threadRefs: spec.initialMessage?.threadRefs ?? [],
            assignee: .member(memberAssignee),
            source: .delegation(parentThreadID: job.parent, sourceTurnID: job.source),
            parentTaskID: parent.taskID,
            launch: TaskLaunchOptions(workspaceMode: child.workspaceMode, baseBranch: spec.baseBranch,
                                      runtimeMode: child.runtimeMode, workMode: child.workMode),
            threadID: childThreadID, stage: .inProgress, substate: .preparing, statusError: nil, blockingRequestID: nil,
            roundCount: 1, currentRound: round, currentDelivery: nil, latestReview: nil,
            integration: .unmerged, integrationPRURL: nil, integrationPRNumber: nil,
            isDelegatedSubtask: true, hasChanges: false, archived: false, cancelled: false,
            settledTurnID: nil, branch: child.workspace.branch, workspacePath: child.workspace.path,
            workspaceMode: child.workspaceMode, isGit: child.workspace.isGit,
            createdAt: now, startedAt: now, deliveredAt: nil, completedAt: nil, archivedAt: nil,
            updatedAt: now, blockedSince: nil
        )
        put(record)
    }

    // MARK: Reconcile in finish() (ENG-05, ENG-06, ENG-12, ENG-16)

    mutating func reconcileTasks(affectedThreads: Set<ThreadID>) {
        var taskIDs = Set<TaskID>()
        for key in order {
            if case let .task(id) = key { taskIDs.insert(id) }
        }
        for tid in affectedThreads {
            if let taskID = state.threads[tid]?.taskID { taskIDs.insert(taskID) }
            if let parentID = state.threads[tid]?.parentThreadID, let parentTaskID = state.threads[parentID]?.taskID {
                taskIDs.insert(parentTaskID)
            }
        }
        if case .recoverAfterRestart = envelope.command {
            taskIDs.formUnion(state.tasks.keys)
        }
        if dirty.contains(where: {
            switch $0 {
            case .instance, .instanceDeleted: true
            default: false
            }
        }) {
            taskIDs.formUnion(state.tasks.keys)
        }

        for id in taskIDs.sorted() {
            guard var record = state.tasks[id] else { continue }
            let before = record

            if let threadID = record.threadID, let row = state.threads[threadID] {
                record.branch = row.workspace.branch
                record.workspacePath = row.workspace.path
                record.workspaceMode = row.workspaceMode
                record.isGit = row.workspace.isGit

                // Invalidate host verification if workspace checkpoint changed afterwards (HS-07).
                if var del = record.currentDelivery, var verify = del.hostVerification,
                   !verify.invalidated, let cp = verify.checkpoint, row.lastCheckpoint != cp {
                    verify.invalidated = true
                    del.hostVerification = verify
                    record.currentDelivery = del
                    recordHistory(del)
                }

                // Settlement check (ENG-06, ENG-16).
                let hasOwnOpenRequest = state.requests.values.contains { $0.status == .open && $0.threadID == threadID }
                let settledIdle = !record.cancelled
                    && !(record.latestReview?.verdict == .accepted && record.latestReview?.reverted == false)
                    && row.activeTurnID == nil && row.settlingTurnID == nil && row.queuedTurnIDs.isEmpty
                    && !hasPendingChildren(threadID) && !hasOwnOpenRequest
                if settledIdle, let lastTurnID = row.lastTurnID, let lastTurn = state.turns[lastTurnID],
                   !lastTurn.compaction, lastTurn.status == .completed, record.settledTurnID != lastTurnID {
                    record.settledTurnID = lastTurnID
                    let hasDiffStats = row.changeStats.files > 0
                        || row.changeStats.additions > 0
                        || row.changeStats.deletions > 0
                        || (lastTurn.changeStats.map { $0.files > 0 || $0.additions > 0 || $0.deletions > 0 } ?? false)
                        || !(row.checkpointPaths?.isEmpty ?? true)
                    let hasUnaccountedFileWrite = state.items.values.contains {
                        $0.threadID == threadID
                            && $0.turnID == lastTurnID
                            && $0.kind == .fileChange
                            && $0.status != .declined
                            && $0.status != .failed
                            && $0.status != .interrupted
                    } || (lastTurn.checkpointAfter == nil && !(lastTurn.attributedPaths?.isEmpty ?? true))
                    let hasFileChanges = hasDiffStats || hasUnaccountedFileWrite
                    record.hasChanges = hasFileChanges

                    if var round = record.currentRound {
                        round.endTurnID = lastTurnID
                        round.completedAt = lastTurn.completedAt ?? now
                        round.outcome = .delivered
                        recordHistory(round)
                        record.currentRound = round
                    }

                    if record.isDelegatedSubtask && !hasFileChanges {
                        // ENG-16: delegated subtask with no code changes auto-completes on return.
                        record.completedAt = now
                    } else {
                        if var prev = record.currentDelivery, !prev.superseded {
                            prev.superseded = true
                            recordHistory(prev)
                        }
                        let delivery = TaskDeliveryRecord(
                            id: mint.next(), taskID: id, roundNumber: max(1, record.roundCount),
                            turnID: lastTurnID, checkpoint: row.lastCheckpoint, baseCheckpoint: row.baseCheckpoint,
                            workspaceMode: row.workspaceMode, isGit: row.workspace.isGit,
                            attributedPaths: row.attributedPaths, changeStats: row.changeStats,
                            summary: row.completionSummary, finalReplyItemID: nil, finalReplyText: nil,
                            hostVerification: nil, commandEvidence: [], hasChanges: hasFileChanges,
                            superseded: false, createdAt: now
                        )
                        recordHistory(delivery)
                        record.currentDelivery = delivery
                        record.deliveredAt = now
                        enqueue(.taskDelivered(taskID: id, deliveryID: delivery.id), lane: threadID)
                        emitChatTaskNotice(for: record, code: "task.delivered", deliveryID: delivery.id)
                    }
                }
            }

            // Pure stage derivation (ENG-05, §5.2).
            let derived = TaskDerivation.derive(task: record, state: state)
            let previousStage = record.stage
            record.stage = derived.stage
            record.substate = derived.substate
            record.statusError = derived.statusError
            record.blockingRequestID = derived.blockingRequestID

            if record.stage == .needsYou {
                if previousStage != .needsYou || record.blockedSince == nil {
                    record.blockedSince = now
                }
            } else {
                record.blockedSince = nil
            }

            // Sync round outcome on pause / failure.
            if var round = record.currentRound, round.outcome == .running {
                if record.substate == .paused {
                    round.outcome = .paused
                    round.completedAt = now
                    recordHistory(round)
                    record.currentRound = round
                } else if [.failed, .cannotRun, .limited, .interrupted].contains(record.substate) {
                    round.outcome = .failed
                    round.completedAt = now
                    recordHistory(round)
                    record.currentRound = round
                }
            }

            if record != before {
                record.updatedAt = now
                put(record)
            }
        }
    }

    mutating func emitChatTaskNotice(for task: TaskRecord, code: String, deliveryID: TaskDeliveryID? = nil) {
        guard let chatID = task.source.chatID, state.threads[chatID] != nil else { return }
        var args: [String: String] = [
            "task": task.id.rawValue,
            "title": task.title,
        ]
        if let threadID = task.threadID { args["thread"] = threadID.rawValue }
        if let deliveryID { args["delivery"] = deliveryID.rawValue }
        if case let .member(m) = task.assignee { args["member"] = m.memberName }
        if case let .chatMessage(_, msgID) = task.source { args["message"] = msgID.rawValue }
        var item = newItem(thread: chatID, turn: nil, kind: .notice, status: .completed)
        item.notice = NoticeRecord(code: code, args: args)
        put(item)
    }
}
