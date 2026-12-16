import Foundation
import VeilProtocol

extension DecisionContext {
    // MARK: Task storage bookkeeping

    mutating func put(_ record: TaskRecord) {
        state.tasks[record.id] = record
        touch(.task(record.id))
    }

    mutating func recordHistory(_ round: TaskRoundRecord) {
        taskHistoryEvents.append(.taskRound(round))
    }

    mutating func recordHistory(_ delivery: TaskDeliveryRecord) {
        taskHistoryEvents.append(.taskDelivery(delivery))
    }

    mutating func recordHistory(_ review: TaskReviewRecord) {
        taskHistoryEvents.append(.taskReview(review))
    }

    func task(_ id: TaskID) throws -> TaskRecord {
        guard let record = state.tasks[id] else {
            throw DomainError(VPErrorCode.taskNotFound, ["task": id.rawValue])
        }
        return record
    }

    // MARK: Thread rename (VP-04, THR-18)

    mutating func renameThread(threadID: ThreadID, title rawTitle: String) throws {
        guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
        guard let cleaned = Self.cleanUserTitle(rawTitle) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "title"])
        }
        var row = try thread(threadID)
        row.title = cleaned
        row.userRenamed = true
        row.suggestTitle = false
        put(row)
        if let taskID = row.taskID, var task = state.tasks[taskID] {
            task.title = cleaned
            task.userRenamed = true
            task.updatedAt = now
            put(task)
        }
    }

    mutating func applyTitleReady(threadID: ThreadID, taskID: TaskID?, title rawTitle: String) throws {
        guard case .system = envelope.origin else { throw DomainError(VPErrorCode.notAuthorized) }
        guard let cleaned = Self.cleanUserTitle(rawTitle) else { return }
        if var row = state.threads[threadID], !row.userRenamed, row.suggestTitle == true {
            row.title = cleaned
            row.suggestTitle = false
            put(row, bump: false)
        }
        let targetTaskID = taskID ?? state.threads[threadID]?.taskID
        if let tid = targetTaskID, var task = state.tasks[tid], !task.userRenamed {
            task.title = cleaned
            task.updatedAt = now
            put(task)
        }
    }

    static func cleanUserTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 120 ? String(trimmed.prefix(119)) + "…" : trimmed
    }

    // MARK: Task commands (ENG-04)

    mutating func handle(_ command: TaskCommand) throws {
        switch command {
        case let .create(spec, startSpec):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try createTask(spec, start: startSpec)
        case let .start(taskID, spec, assignee):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try startTask(taskID, spec: spec, assignee: assignee)
        case let .update(taskID, title, requirements, criteria, setAssignee, assignee, setProject, projectID, launch):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try updateTask(taskID, title: title, requirements: requirements, acceptanceCriteria: criteria,
                           setAssignee: setAssignee, assignee: assignee, setProject: setProject,
                           projectID: projectID, launch: launch)
        case let .deliver(taskID, checkpoint, stats, attributedPaths, summary, replyItemID, replyText, evidence):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try manualDeliverTask(taskID, checkpoint: checkpoint, stats: stats, attributedPaths: attributedPaths,
                                  summary: summary, finalReplyItemID: replyItemID, finalReplyText: replyText,
                                  commandEvidence: evidence)
        case let .enrichDelivery(taskID, deliveryID, summary, replyItemID, replyText, evidence):
            guard envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
            enrichTaskDelivery(taskID, deliveryID: deliveryID, summary: summary,
                               finalReplyItemID: replyItemID, finalReplyText: replyText, commandEvidence: evidence)
        case let .review(taskID, deliveryID, verdict, comment, followUp):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try reviewTask(taskID, deliveryID: deliveryID, verdict: verdict, comment: comment, followUp: followUp)
        case let .cancel(taskID):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try cancelTask(taskID)
        case let .reopen(taskID):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try reopenTask(taskID)
        case let .untrack(taskID):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try untrackTask(taskID)
        case let .archive(taskID):
            guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
            try archiveTask(taskID)
        case let .recordVerification(taskID, deliveryID, verification):
            guard envelope.origin == .local || envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
            try recordTaskVerification(taskID, deliveryID: deliveryID, result: verification)
        case let .recordIntegration(taskID, integration, prURL, prNumber):
            guard envelope.origin == .local || envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
            try recordTaskIntegration(taskID, integration: integration, prURL: prURL, prNumber: prNumber)
        case let .clearDeletedMember(memberID):
            guard envelope.origin == .local || envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
            clearDeletedMemberFromTodoTasks(memberID)
        }
    }

    // MARK: Create / Track

    mutating func createTask(_ spec: NewTask, start startSpec: NewThread?) throws {
        if let projectID = spec.projectID {
            guard state.projects[projectID] != nil else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
            }
        }
        if let parentTaskID = spec.parentTaskID {
            guard state.tasks[parentTaskID] != nil else {
                throw DomainError(VPErrorCode.taskNotFound, ["task": parentTaskID.rawValue])
            }
        }
        let taskID: TaskID = mint.next()
        let userProvidedTitle = spec.title.flatMap(Self.cleanUserTitle)

        // Track an existing ordinary top-level active thread in place (ENG-03, THR-19).
        if let trackID = spec.trackThreadID {
            guard startSpec == nil else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "start_now"])
            }
            var row = try thread(trackID)
            guard row.taskID == nil else {
                throw DomainError(VPErrorCode.taskThreadAlreadyBound, ["thread": trackID.rawValue])
            }
            guard row.chat == nil, row.parentThreadID == nil, row.delegation == nil,
                  row.pipeline == nil, row.lifecycle == .active else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "track_thread_id"])
            }
            let title = userProvidedTitle ?? row.title ?? ShortTitleFormatter.make(from: spec.requirements) ?? "Task"
            if let userProvidedTitle {
                row.title = userProvidedTitle
                row.userRenamed = true
                row.suggestTitle = false
            }
            row.taskID = taskID
            put(row)

            let assignee = spec.assignee ?? Self.inferredAssignee(for: row, in: state)
            let lastTurn = row.activeTurnID.flatMap { state.turns[$0] } ?? row.lastTurnID.flatMap { state.turns[$0] }
            let round: TaskRoundRecord?
            let roundCount: Int
            if let turn = lastTurn {
                let r = TaskRoundRecord(
                    id: mint.next(), taskID: taskID, number: 1, trigger: .initial,
                    startTurnID: turn.id, startItemID: turn.inputItemIDs.first,
                    endTurnID: turn.status.isTerminal ? turn.id : nil,
                    driver: turn.driver ?? state.instances[turn.selection.instance]?.driver ?? "",
                    selection: turn.selection, memberID: assignee?.memberID,
                    memberName: { if case let .member(m) = assignee { return m.memberName } else { return nil } }(),
                    usedFallback: turn.role?.fallback ?? false, fallbackFrom: nil,
                    startedAt: turn.startedAt ?? turn.queuedAt, completedAt: turn.completedAt,
                    outcome: turn.status.isTerminal ? (turn.status == .completed ? .delivered : .paused) : .running,
                    reviewComment: nil
                )
                recordHistory(r)
                round = r
                roundCount = 1
            } else {
                round = nil
                roundCount = 0
            }

            let launch = TaskLaunchOptions(workspaceMode: row.workspaceMode, baseBranch: nil,
                                           runtimeMode: row.runtimeMode, workMode: row.workMode)
            var record = TaskRecord(
                id: taskID, projectID: row.projectID, title: title, userRenamed: userProvidedTitle != nil || row.userRenamed,
                requirements: spec.requirements.isEmpty ? (row.initialPrompt ?? title) : spec.requirements,
                acceptanceCriteria: spec.acceptanceCriteria, attachments: spec.attachments, threadRefs: spec.threadRefs,
                assignee: assignee, source: spec.source, parentTaskID: spec.parentTaskID, launch: launch,
                threadID: trackID, stage: .inProgress, substate: .preparing, statusError: nil, blockingRequestID: nil,
                roundCount: roundCount, currentRound: round, currentDelivery: nil, latestReview: nil,
                integration: .unmerged, integrationPRURL: nil, integrationPRNumber: nil,
                isDelegatedSubtask: false, hasChanges: row.changeStats.files > 0, archived: false, cancelled: false,
                settledTurnID: nil, branch: row.workspace.branch, workspacePath: row.workspace.path,
                workspaceMode: row.workspaceMode, isGit: row.workspace.isGit,
                createdAt: now, startedAt: row.createdAt, deliveredAt: nil, completedAt: nil, archivedAt: nil,
                updatedAt: now, blockedSince: nil
            )
            let derived = TaskDerivation.derive(task: record, state: state)
            record.stage = derived.stage
            record.substate = derived.substate
            record.statusError = derived.statusError
            record.blockingRequestID = derived.blockingRequestID
            put(record)
            emitChatTaskNotice(for: record, code: "task.created")
            result = .task(taskID, thread: trackID, alreadyApplied: false)
            return
        }

        // Creating a new task (either todo or create+start atomically).
        let fallbackTitle = ShortTitleFormatter.make(from: spec.requirements) ?? "Task"
        let title = userProvidedTitle ?? fallbackTitle
        var record = TaskRecord(
            id: taskID, projectID: spec.projectID, title: title, userRenamed: userProvidedTitle != nil,
            requirements: spec.requirements, acceptanceCriteria: spec.acceptanceCriteria,
            attachments: spec.attachments, threadRefs: spec.threadRefs,
            assignee: spec.assignee, source: spec.source, parentTaskID: spec.parentTaskID,
            launch: spec.launch, threadID: nil, stage: .todo, substate: spec.assignee == nil ? .unassigned : .none,
            statusError: nil, blockingRequestID: nil, roundCount: 0, currentRound: nil, currentDelivery: nil,
            latestReview: nil, integration: .unmerged, integrationPRURL: nil, integrationPRNumber: nil,
            isDelegatedSubtask: spec.isDelegatedSubtask, hasChanges: false, archived: false, cancelled: false,
            settledTurnID: nil, branch: nil, workspacePath: nil, workspaceMode: spec.launch.workspaceMode,
            isGit: spec.projectID.flatMap { state.projects[$0]?.git?.isRepository } ?? false,
            createdAt: now, startedAt: nil, deliveredAt: nil, completedAt: nil, archivedAt: nil,
            updatedAt: now, blockedSince: nil
        )
        put(record)

        if var threadSpec = startSpec {
            guard let assignee = spec.assignee else {
                throw DomainError(VPErrorCode.taskAssigneeUnavailable)
            }
            threadSpec.title = title
            try bindAndStartNewThread(&record, spec: threadSpec, assignee: assignee)
            if config.summaryEffects, !record.userRenamed, !spec.requirements.isEmpty, let threadID = record.threadID {
                outbox.append(OutboxEntry(id: mint.next(), lane: "utility",
                                          effect: .generateTitle(threadID: threadID, taskID: taskID, prompt: spec.requirements),
                                          bootID: state.bootID, createdAt: now))
            }
        } else {
            let derived = TaskDerivation.derive(task: record, state: state)
            record.stage = derived.stage
            record.substate = derived.substate
            put(record)
        }

        emitChatTaskNotice(for: record, code: "task.created")
        result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    // MARK: Start Todo Task

    mutating func startTask(_ taskID: TaskID, spec: NewThread, assignee: TaskAssignee) throws {
        var record = try task(taskID)
        guard record.stage == .todo, record.threadID == nil, !record.cancelled else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        var threadSpec = spec
        threadSpec.title = record.title
        try bindAndStartNewThread(&record, spec: threadSpec, assignee: assignee)
        if config.summaryEffects, !record.userRenamed, !record.requirements.isEmpty, let threadID = record.threadID {
            outbox.append(OutboxEntry(id: mint.next(), lane: "utility",
                                      effect: .generateTitle(threadID: threadID, taskID: taskID, prompt: record.requirements),
                                      bootID: state.bootID, createdAt: now))
        }
        result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    private mutating func bindAndStartNewThread(_ record: inout TaskRecord, spec: NewThread, assignee: TaskAssignee) throws {
        let savedResult = result
        defer { result = savedResult }
        try createThread(spec)
        guard case let .thread(threadID, turnID) = result, var thread = state.threads[threadID] else {
            throw DomainError(VPErrorCode.hostInternal)
        }
        thread.taskID = record.id
        thread.userRenamed = record.userRenamed
        thread.suggestTitle = !record.userRenamed
        if !record.requirements.isEmpty {
            thread.initialPrompt = String(record.requirements.prefix(512))
        }
        if case let .member(m) = assignee {
            thread.lastMemberID = m.memberID
        }
        put(thread)

        let turn = turnID.flatMap { state.turns[$0] }
        let driver = turn?.driver ?? state.instances[spec.selection.instance]?.driver ?? assignee.driver ?? ""
        let memberName: String? = if case let .member(m) = assignee { m.memberName } else { nil }
        let usedFallback: Bool = if case let .member(m) = assignee { m.usedFallback } else { false }
        let fallbackFrom: String? = if case let .member(m) = assignee { m.fallbackFrom } else { nil }

        let round = TaskRoundRecord(
            id: mint.next(), taskID: record.id, number: 1, trigger: .initial,
            startTurnID: turnID, startItemID: turn?.inputItemIDs.first, endTurnID: nil,
            driver: driver, selection: spec.selection, memberID: assignee.memberID,
            memberName: memberName, usedFallback: usedFallback, fallbackFrom: fallbackFrom,
            startedAt: now, completedAt: nil, outcome: .running, reviewComment: nil
        )
        recordHistory(round)

        record.assignee = assignee
        record.threadID = threadID
        record.roundCount = 1
        record.currentRound = round
        record.startedAt = now
        record.branch = thread.workspace.branch
        record.workspacePath = thread.workspace.path
        record.workspaceMode = thread.workspaceMode
        record.isGit = thread.workspace.isGit
        record.statusError = nil
        record.updatedAt = now
        put(record)
    }

    // MARK: Update

    mutating func updateTask(_ taskID: TaskID, title: String?, requirements: String?, acceptanceCriteria: String?,
                             setAssignee: Bool, assignee: TaskAssignee?, setProject: Bool, projectID: ProjectID?,
                             launch: TaskLaunchOptions?) throws {
        var record = try task(taskID)
        let editsTodoOnlyFields = requirements != nil || acceptanceCriteria != nil || setAssignee || setProject || launch != nil
        if editsTodoOnlyFields {
            guard record.stage == .todo, record.threadID == nil else {
                throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": record.stage.rawValue])
            }
        }
        if let rawTitle = title {
            guard let cleaned = Self.cleanUserTitle(rawTitle) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "title"])
            }
            record.title = cleaned
            record.userRenamed = true
            if let threadID = record.threadID, var row = state.threads[threadID] {
                row.title = cleaned
                row.userRenamed = true
                row.suggestTitle = false
                put(row)
            }
        }
        if let requirements { record.requirements = requirements }
        if let acceptanceCriteria { record.acceptanceCriteria = acceptanceCriteria }
        if setAssignee { record.assignee = assignee }
        if setProject {
            if let projectID, state.projects[projectID] == nil {
                throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
            }
            record.projectID = projectID
            record.isGit = projectID.flatMap { state.projects[$0]?.git?.isRepository } ?? false
        }
        if let launch {
            record.launch = launch
            record.workspaceMode = launch.workspaceMode
        }
        record.updatedAt = now
        put(record)
        result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    // MARK: Manual Deliver ("按当前内容交付")

    mutating func manualDeliverTask(_ taskID: TaskID, checkpoint: String?, stats: ChangeStats?,
                                    attributedPaths: [String]?, summary: String?,
                                    finalReplyItemID: ItemID?, finalReplyText: String?,
                                    commandEvidence: [TaskCommandEvidence]) throws {
        var record = try task(taskID)
        guard let threadID = record.threadID, var row = state.threads[threadID] else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        guard !record.cancelled, !record.stage.isTerminal,
              record.stage == .awaitingReview || record.substate == .paused else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        guard row.activeTurnID == nil, row.settlingTurnID == nil, row.queuedTurnIDs.isEmpty else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }
        if let checkpoint {
            row.lastCheckpoint = checkpoint
            if row.baseCheckpoint == nil { row.baseCheckpoint = checkpoint }
        }
        if let stats { row.changeStats = stats }
        put(row)

        if var old = record.currentDelivery, !old.superseded {
            old.superseded = true
            recordHistory(old)
        }
        let effectiveCheckpoint = checkpoint ?? row.lastCheckpoint
        let effectiveStats = stats ?? row.changeStats
        let hasChanges = effectiveStats.files > 0
            || (effectiveCheckpoint != nil && effectiveCheckpoint != row.baseCheckpoint)
        let delivery = TaskDeliveryRecord(
            id: mint.next(), taskID: taskID, roundNumber: max(1, record.roundCount),
            turnID: row.lastTurnID, checkpoint: effectiveCheckpoint, baseCheckpoint: row.baseCheckpoint,
            workspaceMode: row.workspaceMode, isGit: row.workspace.isGit,
            attributedPaths: attributedPaths ?? row.attributedPaths, changeStats: effectiveStats,
            summary: summary ?? row.completionSummary, finalReplyItemID: finalReplyItemID,
            finalReplyText: finalReplyText, hostVerification: nil, commandEvidence: commandEvidence,
            hasChanges: hasChanges, superseded: false, createdAt: now
        )
        recordHistory(delivery)
        if var round = record.currentRound {
            round.endTurnID = row.lastTurnID
            round.completedAt = now
            round.outcome = .delivered
            recordHistory(round)
            record.currentRound = round
        }
        record.currentDelivery = delivery
        record.hasChanges = hasChanges
        record.deliveredAt = now
        record.settledTurnID = row.lastTurnID
        record.updatedAt = now
        put(record)
        enqueue(.taskDelivered(taskID: taskID, deliveryID: delivery.id), lane: threadID)
        emitChatTaskNotice(for: record, code: "task.delivered", deliveryID: delivery.id)
        result = .task(taskID, thread: threadID, alreadyApplied: false)
    }

    mutating func enrichTaskDelivery(_ taskID: TaskID, deliveryID: TaskDeliveryID, summary: String?,
                                     finalReplyItemID: ItemID?, finalReplyText: String?,
                                     commandEvidence: [TaskCommandEvidence]) {
        guard var record = state.tasks[taskID], var delivery = record.currentDelivery,
              delivery.id == deliveryID else { return }
        var changed = false
        if let summary, !summary.isEmpty, delivery.summary != summary {
            delivery.summary = summary
            changed = true
        }
        if let finalReplyItemID, delivery.finalReplyItemID != finalReplyItemID {
            delivery.finalReplyItemID = finalReplyItemID
            changed = true
        }
        if let finalReplyText, !finalReplyText.isEmpty, delivery.finalReplyText != finalReplyText {
            delivery.finalReplyText = finalReplyText
            changed = true
        }
        if delivery.commandEvidence.isEmpty, !commandEvidence.isEmpty {
            delivery.commandEvidence = commandEvidence
            changed = true
        }
        guard changed else { return }
        record.currentDelivery = delivery
        recordHistory(delivery)
        put(record)
    }

    // MARK: Review (CAS accept / request changes — ENG-07, ENG-08, ENG-09)

    mutating func reviewTask(_ taskID: TaskID, deliveryID: TaskDeliveryID, verdict: TaskReviewVerdict,
                             comment: String?, followUp: MessageInput?) throws {
        var record = try task(taskID)
        // Idempotent / conflicting repeat check (ENG-08, §5.6).
        if let latest = record.latestReview, !latest.reverted, latest.deliveryID == deliveryID {
            if latest.verdict == verdict {
                result = .task(taskID, thread: record.threadID, alreadyApplied: true)
                return
            }
            throw DomainError(VPErrorCode.taskAlreadyReviewed, ["task": taskID.rawValue])
        }
        guard record.stage == .awaitingReview else {
            throw DomainError(VPErrorCode.taskNotAwaitingReview, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        guard var delivery = record.currentDelivery, delivery.id == deliveryID, !delivery.superseded else {
            throw DomainError(VPErrorCode.taskDeliveryStale, ["task": taskID.rawValue])
        }
        guard let threadID = record.threadID, var row = state.threads[threadID] else {
            throw DomainError(VPErrorCode.threadNotFound)
        }
        guard row.activeTurnID == nil, row.settlingTurnID == nil, row.queuedTurnIDs.isEmpty else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }

        switch verdict {
        case .accepted:
            let review = TaskReviewRecord(id: mint.next(), taskID: taskID, deliveryID: deliveryID,
                                          verdict: .accepted, comment: comment, createdAt: now, reverted: false)
            recordHistory(review)
            record.latestReview = review
            record.completedAt = now
            record.stage = .done
            record.substate = .accepted
            record.updatedAt = now
            put(record)

            // Mark main thread lifecycle done (ENG-09).
            row.lifecycle = .done
            finishBrowserForHost(threadID)
            put(row)
            settleInactiveThread(threadID)
            result = .task(taskID, thread: threadID, alreadyApplied: false)

        case .changesRequested:
            let trimmed = (comment ?? followUp?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DomainError(VPErrorCode.taskCommentRequired, ["task": taskID.rawValue])
            }
            var input = followUp ?? MessageInput(text: trimmed)
            if input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { input.text = trimmed }
            if input.role == nil, case let .member(m) = record.assignee {
                input.role = m.asRoleAssignment(fallbackSelection: row.selection)
            }
            delivery.superseded = true
            recordHistory(delivery)
            let review = TaskReviewRecord(id: mint.next(), taskID: taskID, deliveryID: deliveryID,
                                          verdict: .changesRequested, comment: trimmed, createdAt: now, reverted: false)
            recordHistory(review)
            if var prevRound = record.currentRound {
                prevRound.outcome = .changesRequested
                prevRound.reviewComment = trimmed
                prevRound.completedAt = prevRound.completedAt ?? now
                recordHistory(prevRound)
            }
            record.currentDelivery = delivery
            record.latestReview = review
            put(record)

            let sent = try send(threadID, input, delivery: .queue, route: nil)
            startNextRound(&record, trigger: .changesRequested, turnID: sent.turn, itemID: sent.item)
            result = .task(taskID, thread: threadID, alreadyApplied: false)
        }
    }

    // MARK: Cancel / Reopen / Untrack / Archive (ENG-09, ENG-10)

    mutating func cancelTask(_ taskID: TaskID) throws {
        var record = try task(taskID)
        guard record.stage != .done else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        if record.cancelled {
            result = .task(taskID, thread: record.threadID, alreadyApplied: true)
            return
        }
        record.cancelled = true
        record.stage = .cancelled
        record.substate = .none
        record.completedAt = now
        record.updatedAt = now
        if var round = record.currentRound, round.outcome == .running {
            round.outcome = .cancelled
            round.completedAt = now
            recordHistory(round)
            record.currentRound = round
        }
        if let threadID = record.threadID, state.threads[threadID] != nil {
            stopTaskThreadWork(threadID, cancelReason: "task_cancelled")
        }
        put(record)
        result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    mutating func reopenTask(_ taskID: TaskID) throws {
        var record = try task(taskID)
        guard record.stage == .done || record.stage == .cancelled else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        record.cancelled = false
        record.archived = false
        record.archivedAt = nil
        record.completedAt = nil
        if var rev = record.latestReview, !rev.reverted, rev.verdict == .accepted {
            rev.reverted = true
            recordHistory(rev)
            record.latestReview = rev
        }
        if let threadID = record.threadID, var row = state.threads[threadID] {
            if row.lifecycle != .active {
                row.lifecycle = .active
                put(row)
            }
        }
        record.updatedAt = now
        put(record)
        result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    mutating func untrackTask(_ taskID: TaskID) throws {
        var record = try task(taskID)
        if let threadID = record.threadID, var row = state.threads[threadID] {
            row.taskID = nil
            put(row)
        }
        record.threadID = nil
        record.cancelled = true
        record.stage = .cancelled
        record.substate = .none
        record.completedAt = record.completedAt ?? now
        record.updatedAt = now
        put(record)
        result = .task(taskID, thread: nil, alreadyApplied: false)
    }

    mutating func archiveTask(_ taskID: TaskID) throws {
        var record = try task(taskID)
        guard record.stage == .done || record.stage == .cancelled else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": record.stage.rawValue])
        }
        record.archived = true
        record.archivedAt = now
        record.updatedAt = now
        put(record)
        result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    mutating func recordTaskVerification(_ taskID: TaskID, deliveryID: TaskDeliveryID, result verification: TaskHostVerification) throws {
        var record = try task(taskID)
        guard var delivery = record.currentDelivery, delivery.id == deliveryID else {
            throw DomainError(VPErrorCode.taskDeliveryStale, ["task": taskID.rawValue])
        }
        var updated = verification
        if delivery.superseded || (record.threadID.flatMap({ state.threads[$0]?.lastCheckpoint }) != delivery.checkpoint) {
            updated.invalidated = true
        }
        delivery.hostVerification = updated
        record.currentDelivery = delivery
        recordHistory(delivery)
        record.updatedAt = now
        put(record)
        self.result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    mutating func recordTaskIntegration(_ taskID: TaskID, integration: TaskIntegrationState, prURL: String?, prNumber: UInt32?) throws {
        var record = try task(taskID)
        record.integration = integration
        if let prURL, !prURL.isEmpty { record.integrationPRURL = prURL }
        if let prNumber, prNumber > 0 { record.integrationPRNumber = prNumber }
        record.updatedAt = now
        put(record)
        result = .task(taskID, thread: record.threadID, alreadyApplied: false)
    }

    mutating func clearDeletedMemberFromTodoTasks(_ memberID: String) {
        let targets = state.tasks.values
            .filter { $0.stage == .todo && $0.assignee?.memberID == memberID }
            .sorted { $0.id < $1.id }
        for var record in targets {
            record.assignee = nil
            record.substate = .unassigned
            record.updatedAt = now
            put(record)
        }
    }

    // MARK: Thread ↔ Task Interlocks (ENG-07, ENG-10, ENG-11)

    /// Intercepts `sendMessage` on a bound task thread.
    // MARK: Helpers

    private mutating func stopTaskThreadWork(_ threadID: ThreadID, cancelReason: String) {
        cancelPipeline(threadID)
        cancelDelegation(threadID)
        stopChildren(of: threadID)
        finishBrowserForHost(threadID)
        for var req in state.requests.values.filter({ $0.threadID == threadID && $0.status == .open }).sorted(by: { $0.id < $1.id }) {
            req.status = .cancelled
            req.cancelReason = cancelReason
            put(req)
            resolvedBrowserRequest(req, RequestDecision(kind: .cancel))
        }
        if state.threads[threadID]?.activeTurnID != nil {
            try? interrupt(threadID)
        }
        if var row = state.threads[threadID] {
            for turnID in row.queuedTurnIDs {
                guard var queued = state.turns[turnID] else { continue }
                queued.status = .interrupted
                queued.completedAt = now
                queued.pendingInput = []
                put(queued)
                for itemID in queued.inputItemIDs {
                    if var item = state.items[itemID], item.status == .inProgress {
                        item.status = .interrupted
                        item.updatedAt = now
                        put(item)
                    }
                }
            }
            row.queuedTurnIDs = []
            put(row)
        }
    }

    private static func inferredAssignee(for thread: ThreadRecord, in state: EngineState) -> TaskAssignee? {
        if let lastTurnID = thread.lastTurnID, let turn = state.turns[lastTurnID], let member = turn.role?.member {
            let driver = turn.driver ?? state.instances[turn.selection.instance]?.driver
            return .member(TaskMemberAssignee(
                memberID: member.id, memberName: member.name, memberRevision: member.revision,
                selection: turn.selection, ceiling: turn.role?.ceiling ?? thread.runtimeMode,
                canDelegate: member.canDelegate, usedFallback: turn.role?.fallback ?? false,
                fallbackFrom: nil, driver: driver, model: turn.selection.model
            ))
        }
        let driver = state.instances[thread.selection.instance]?.driver
        return .agent(selection: thread.selection, driver: driver, model: thread.selection.model)
    }
}
