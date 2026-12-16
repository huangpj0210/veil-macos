import Foundation
import VeilEngine
import VeilProtocol

extension VPMap {
    static func taskStage(_ stage: TaskStage) -> VPTaskStage {
        switch stage {
        case .todo: .todo
        case .inProgress: .inProgress
        case .needsYou: .needsYou
        case .awaitingReview: .awaitingReview
        case .done: .done
        case .cancelled: .cancelled
        }
    }

    static func taskStage(_ stage: VPTaskStage) -> TaskStage? {
        switch stage {
        case .todo: .todo
        case .inProgress: .inProgress
        case .needsYou: .needsYou
        case .awaitingReview: .awaitingReview
        case .done: .done
        case .cancelled: .cancelled
        default: nil
        }
    }

    static func taskSubstate(_ substate: TaskSubstate) -> VPTaskSubstate {
        switch substate {
        case .none: .unspecified
        case .unassigned: .unassigned
        case .assigneeUnavailable: .assigneeUnavailable
        case .running: .running
        case .queued: .queued
        case .preparing: .preparing
        case .paused: .paused
        case .waitingChildren: .waitingChildren
        case .childNeedsYou: .childNeedsYou
        case .needsApproval: .needsApproval
        case .needsAnswer: .needsAnswer
        case .needsGate: .needsGate
        case .needsHandback: .needsHandback
        case .failed: .failed
        case .limited: .limited
        case .cannotRun: .cannotRun
        case .interrupted: .interrupted
        case .accepted: .accepted
        case .returned: .returned
        }
    }

    static func taskIntegration(_ state: TaskIntegrationState) -> VPTaskIntegrationState {
        switch state {
        case .unmerged: .unmerged
        case .applied: .applied
        case .merged: .merged
        case .prOpened: .prOpened
        }
    }

    static func taskIntegration(_ state: VPTaskIntegrationState) -> TaskIntegrationState? {
        switch state {
        case .unmerged: .unmerged
        case .applied: .applied
        case .merged: .merged
        case .prOpened: .prOpened
        default: nil
        }
    }

    static func taskEvidenceLevel(_ level: TaskEvidenceLevel) -> VPTaskEvidenceLevel {
        switch level {
        case .none: .none
        case .selfReport: .selfReport
        case .turnCommands: .turnCommands
        case .hostVerified: .hostVerified
        case .hostVerifyFailed: .hostVerifyFailed
        }
    }

    static func taskAssignee(_ assignee: TaskAssignee) -> VPTaskAssignee {
        switch assignee {
        case let .member(m):
            .with {
                $0.kind = .member
                $0.memberID = m.memberID
                $0.memberName = m.memberName
                $0.memberRevision = UInt32(max(0, m.memberRevision))
                if let sel = m.selection { $0.selection = selection(sel) }
                $0.ceiling = mode(m.ceiling)
                $0.usedFallback = m.usedFallback
                $0.fallbackFrom = m.fallbackFrom ?? ""
                $0.driver = m.driver ?? ""
                $0.model = m.model ?? ""
            }
        case let .agent(sel, driver, model):
            .with {
                $0.kind = .agent
                $0.selection = selection(sel)
                $0.driver = driver ?? ""
                $0.model = model ?? sel.model ?? ""
            }
        }
    }

    static func taskSource(_ source: TaskSource) -> VPTaskSource {
        switch source {
        case .home:
            .with { $0.kind = .home }
        case let .thread(id):
            .with { $0.kind = .thread; $0.threadID = id.rawValue }
        case let .chatMessage(chatID, msgID):
            .with { $0.kind = .chatMessage; $0.chatID = chatID.rawValue; $0.messageItemID = msgID.rawValue }
        case let .chatComposer(chatID):
            .with { $0.kind = .chatComposer; $0.chatID = chatID.rawValue }
        case let .member(memberID):
            .with { $0.kind = .member; $0.memberID = memberID }
        case .board:
            .with { $0.kind = .board }
        case let .delegation(parentThreadID, sourceTurnID):
            .with { $0.kind = .delegation; $0.threadID = parentThreadID.rawValue; $0.sourceTurnID = sourceTurnID.rawValue }
        }
    }

    static func taskSource(_ source: VPTaskSource) -> TaskSource {
        switch source.kind {
        case .thread:
            if let id = ThreadID(validating: source.threadID) { return .thread(id) }
            return .home
        case .chatMessage:
            if let cid = ThreadID(validating: source.chatID), let mid = ItemID(validating: source.messageItemID) {
                return .chatMessage(chatID: cid, messageItemID: mid)
            }
            if let cid = ThreadID(validating: source.chatID) { return .chatComposer(chatID: cid) }
            return .home
        case .chatComposer:
            if let cid = ThreadID(validating: source.chatID) { return .chatComposer(chatID: cid) }
            return .home
        case .member:
            return .member(memberID: source.memberID)
        case .board:
            return .board
        case .delegation:
            if let pid = ThreadID(validating: source.threadID), let tid = TurnID(validating: source.sourceTurnID) {
                return .delegation(parentThreadID: pid, sourceTurnID: tid)
            }
            return .home
        default:
            return .home
        }
    }

    static func taskLaunch(_ launch: TaskLaunchOptions) -> VPTaskLaunchOptions {
        .with {
            $0.workspaceMode = workspaceMode(launch.workspaceMode)
            $0.baseBranch = launch.baseBranch ?? ""
            $0.runtimeMode = mode(launch.runtimeMode)
            $0.workMode = launch.workMode == .orchestrated ? .orchestrated : .direct
        }
    }

    static func workspaceMode(_ mode: WorkspaceMode) -> VPWorkspaceMode {
        switch mode {
        case .main: .main
        case .worktree: .worktree
        case .scratch: .scratch
        }
    }

    static func workspaceMode(_ mode: VPWorkspaceMode) -> WorkspaceMode? {
        switch mode {
        case .main: .main
        case .worktree: .worktree
        case .scratch: .scratch
        default: nil
        }
    }

    static func taskHostVerification(_ v: TaskHostVerification) -> VPTaskHostVerification {
        .with {
            $0.actionID = v.actionID
            $0.commandName = v.commandName
            $0.commandDigest = v.commandDigest
            $0.exitCode = v.exitCode
            $0.durationMs = v.durationMs
            $0.checkpoint = v.checkpoint ?? ""
            $0.ranAtMs = millis(v.ranAt)
            $0.invalidated = v.invalidated
        }
    }

    static func taskCommandEvidence(_ e: TaskCommandEvidence) -> VPTaskCommandEvidence {
        .with {
            $0.itemID = e.itemID.rawValue
            $0.command = e.command
            $0.exitCode = e.exitCode
            $0.durationMs = e.durationMs
            $0.afterLastFileChange = e.afterLastFileChange
        }
    }

    static func taskRound(_ r: TaskRoundRecord) -> VPTaskRound {
        .with {
            $0.id = r.id.rawValue
            $0.taskID = r.taskID.rawValue
            $0.number = UInt32(max(0, r.number))
            $0.trigger = switch r.trigger {
            case .initial: .initial
            case .changesRequested: .changesRequested
            case .resumed: .resumed
            case .continued: .continued
            }
            $0.startTurnID = r.startTurnID?.rawValue ?? ""
            $0.startItemID = r.startItemID?.rawValue ?? ""
            $0.endTurnID = r.endTurnID?.rawValue ?? ""
            $0.driver = r.driver
            $0.selection = selection(r.selection)
            $0.memberID = r.memberID ?? ""
            $0.memberName = r.memberName ?? ""
            $0.usedFallback = r.usedFallback
            $0.fallbackFrom = r.fallbackFrom ?? ""
            $0.startedAtMs = millis(r.startedAt)
            $0.completedAtMs = millis(r.completedAt)
            $0.outcome = switch r.outcome {
            case .running: .running
            case .delivered: .delivered
            case .changesRequested: .changesRequested
            case .paused: .paused
            case .failed: .failed
            case .cancelled: .cancelled
            }
            $0.reviewComment = r.reviewComment ?? ""
        }
    }

    static func taskDeliverySummary(_ d: TaskDeliveryRecord) -> VPTaskDeliverySummary {
        .with {
            $0.id = d.id.rawValue
            $0.roundNumber = UInt32(max(0, d.roundNumber))
            $0.checkpoint = d.checkpoint ?? ""
            if let s = d.changeStats { $0.changeStats = stats(s) }
            $0.summary = d.summary ?? ""
            $0.evidenceLevel = taskEvidenceLevel(d.evidenceLevel)
            $0.hasChanges_p = d.hasChanges
            $0.createdAtMs = millis(d.createdAt)
            $0.superseded = d.superseded
        }
    }

    static func taskDelivery(_ d: TaskDeliveryRecord) -> VPTaskDelivery {
        .with {
            $0.id = d.id.rawValue
            $0.taskID = d.taskID.rawValue
            $0.roundNumber = UInt32(max(0, d.roundNumber))
            $0.turnID = d.turnID?.rawValue ?? ""
            $0.checkpoint = d.checkpoint ?? ""
            $0.baseCheckpoint = d.baseCheckpoint ?? ""
            $0.workspaceMode = workspaceMode(d.workspaceMode)
            $0.isGit = d.isGit
            $0.attributedPaths = d.attributedPaths ?? []
            if let s = d.changeStats { $0.changeStats = stats(s) }
            $0.summary = d.summary ?? ""
            $0.finalReplyItemID = d.finalReplyItemID?.rawValue ?? ""
            $0.finalReplyText = d.finalReplyText ?? ""
            if let v = d.hostVerification { $0.hostVerification = taskHostVerification(v) }
            $0.commandEvidence = d.commandEvidence.map(taskCommandEvidence)
            $0.hasChanges_p = d.hasChanges
            $0.superseded = d.superseded
            $0.createdAtMs = millis(d.createdAt)
        }
    }

    static func taskReview(_ r: TaskReviewRecord) -> VPTaskReview {
        .with {
            $0.id = r.id.rawValue
            $0.taskID = r.taskID.rawValue
            $0.deliveryID = r.deliveryID.rawValue
            $0.verdict = r.verdict == .accepted ? .accepted : .changesRequested
            $0.comment = r.comment ?? ""
            $0.createdAtMs = millis(r.createdAt)
            $0.reverted = r.reverted
        }
    }

    static func taskSummary(_ record: TaskRecord, thread: ThreadRecord? = nil,
                            subtasks: EngineStore.TaskSubtaskCounts = .init()) -> VPTaskSummary {
        .with {
            $0.id = record.id.rawValue
            $0.projectID = record.projectID?.rawValue ?? ""
            $0.title = record.title
            $0.userRenamed = record.userRenamed
            if let assignee = record.assignee { $0.assignee = taskAssignee(assignee) }
            $0.source = taskSource(record.source)
            $0.parentTaskID = record.parentTaskID?.rawValue ?? ""
            $0.launch = taskLaunch(record.launch)
            $0.threadID = record.threadID?.rawValue ?? ""
            $0.stage = taskStage(record.stage)
            $0.substate = taskSubstate(record.substate)
            if let err = record.statusError { $0.statusError = error(err) }
            $0.blockingRequestID = record.blockingRequestID?.rawValue ?? ""
            $0.roundCount = UInt32(max(0, record.roundCount))
            if let del = record.currentDelivery { $0.currentDelivery = taskDeliverySummary(del) }
            if let rev = record.latestReview { $0.latestReview = taskReview(rev) }
            $0.integration = taskIntegration(record.integration)
            $0.integrationPrURL = record.integrationPRURL ?? ""
            $0.integrationPrNumber = record.integrationPRNumber ?? 0
            $0.isDelegatedSubtask = record.isDelegatedSubtask
            $0.hasChanges_p = record.hasChanges
            $0.archived = record.archived
            $0.branch = record.branch ?? thread?.workspace.branch ?? ""
            $0.workspaceMode = workspaceMode(record.workspaceMode)
            $0.isGit = record.isGit
            $0.subtaskTotal = subtasks.total
            $0.subtaskDone = subtasks.done
            $0.subtaskNeedsYou = subtasks.needsYou
            $0.subtaskAwaitingReview = subtasks.awaitingReview
            $0.createdAtMs = millis(record.createdAt)
            $0.startedAtMs = millis(record.startedAt)
            $0.deliveredAtMs = millis(record.deliveredAt)
            $0.completedAtMs = millis(record.completedAt)
            $0.archivedAtMs = millis(record.archivedAt)
            $0.updatedAtMs = millis(record.updatedAt)
            $0.blockedSinceMs = millis(record.blockedSince)
            if let thread {
                $0.limitResetAtMs = millis(thread.limitResetAt)
                $0.resumeOnReset = thread.resumeAfterResetAt != nil
                $0.overlapScanPartial = thread.overlapScanPartial == true
                $0.workspaceOverlaps = (thread.workspaceOverlaps ?? []).map { conflict in
                    .with {
                        $0.peerID = conflict.peer.rawValue
                        $0.paths = UInt32(clamping: conflict.paths)
                        $0.examplePath = conflict.example
                        $0.peerFirst = conflict.peerFirst
                    }
                }
            }
        }
    }

    static func taskDetail(_ snapshot: EngineStore.TaskDetailSnapshot, thread: ThreadRecord? = nil,
                           subtaskCounts: [TaskID: EngineStore.TaskSubtaskCounts] = [:],
                           verifyInfo: (hasVerify: Bool, command: String, digest: String, trusted: Bool) = (false, "", "", false)) -> VPTaskDetail {
        let ownCounts = subtaskCounts[snapshot.task.id] ?? EngineStore.TaskSubtaskCounts(
            total: UInt32(snapshot.subtasks.filter { !$0.archived }.count),
            done: UInt32(snapshot.subtasks.filter { !$0.archived && $0.stage == .done }.count),
            needsYou: UInt32(snapshot.subtasks.filter { !$0.archived && $0.stage == .needsYou }.count),
            awaitingReview: UInt32(snapshot.subtasks.filter { !$0.archived && $0.stage == .awaitingReview }.count)
        )
        return .with {
            $0.summary = taskSummary(snapshot.task, thread: thread, subtasks: ownCounts)
            $0.requirements = snapshot.task.requirements
            $0.acceptanceCriteria = snapshot.task.acceptanceCriteria
            $0.attachments = snapshot.task.attachments.map(attachment)
            $0.threadRefs = snapshot.task.threadRefs.map(\.rawValue)
            $0.workspacePath = snapshot.task.workspacePath ?? thread?.workspace.path ?? ""
            if let del = snapshot.task.currentDelivery { $0.currentDelivery = taskDelivery(del) }
            $0.rounds = snapshot.rounds.map(taskRound)
            $0.deliveries = snapshot.deliveries.map(taskDelivery)
            $0.reviews = snapshot.reviews.map(taskReview)
            $0.subtasks = snapshot.subtasks.map { sub in
                taskSummary(sub, subtasks: subtaskCounts[sub.id] ?? .init())
            }
            $0.projectHasVerify = verifyInfo.hasVerify
            $0.projectVerifyCommand = verifyInfo.command
            $0.projectVerifyDigest = verifyInfo.digest
            $0.projectVerifyTrusted = verifyInfo.trusted
        }
    }
}
