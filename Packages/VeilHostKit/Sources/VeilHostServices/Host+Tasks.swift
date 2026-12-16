import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilWorkspace

/// Engineering task VP routes (VP-03, HS-01 ~ HS-08).
struct TaskRoutes {
    let host: HostContext

    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.taskCreate) { host, req, call in try await Self(host: host).create(req, call) }
        routes.on(.taskStart) { host, req, call in try await Self(host: host).start(req, call) }
        routes.on(.taskUpdate) { host, req, call in try await Self(host: host).update(req, call) }
        routes.on(.taskDeliver) { host, req, call in try await Self(host: host).deliver(req, call) }
        routes.on(.taskReview) { host, req, call in try await Self(host: host).review(req, call) }
        routes.on(.taskCancel) { host, req, call in try await Self(host: host).action(.cancel, req, call) }
        routes.on(.taskReopen) { host, req, call in try await Self(host: host).action(.reopen, req, call) }
        routes.on(.taskUntrack) { host, req, call in try await Self(host: host).action(.untrack, req, call) }
        routes.on(.taskArchive) { host, req, call in try await Self(host: host).action(.archive, req, call) }
        routes.on(.taskGet) { host, req, _ in try await Self(host: host).get(req) }
        routes.on(.taskList) { host, req, _ in try await Self(host: host).list(req) }
        routes.on(.taskVerify) { host, req, _ in try await Self(host: host).verify(req) }
        routes.on(.taskSetIntegration) { host, req, call in try await Self(host: host).setIntegration(req, call) }
    }

    enum ActionKind { case cancel, reopen, untrack, archive }

    // MARK: task.create (HS-01, HS-03, HS-04, HS-05)

    func create(_ request: VPTaskCreateRequest, _ call: CallContext) async throws -> VPTaskResponse {
        let projectID: ProjectID? = request.projectID.isEmpty ? nil : try HostContext.id(request.projectID, "project_id")
        let attachments = try host.blobs.resolve(request.attachments, dataDirectory: DataDirectory(host.dataDirectory))
        let threadRefs = try request.threadRefs.map { try HostContext.id($0, "thread_refs") as ThreadID }
        let source = VPMap.taskSource(request.source)

        // Track an existing thread in place (THR-19, HS-05).
        if !request.trackThreadID.isEmpty {
            let trackID: ThreadID = try HostContext.id(request.trackThreadID, "track_thread_id")
            let spec = NewTask(
                projectID: projectID,
                title: request.title.isEmpty ? nil : request.title,
                requirements: request.requirements,
                acceptanceCriteria: request.acceptanceCriteria,
                attachments: attachments,
                threadRefs: threadRefs,
                assignee: nil,
                source: request.source.kind == .unspecified ? .thread(trackID) : source,
                launch: TaskLaunchOptions(),
                trackThreadID: trackID
            )
            let receipt = try await host.submit(.task(.create(spec, start: nil)), commandID: call.commandID, origin: .local)
            guard case let .task(taskID, _, _) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            let detail = try await host.loadTaskDetail(taskID)
            return VPTaskResponse.with { $0.task = detail }
        }

        let requirements = request.requirements.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requirements.isEmpty || !title.isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "requirements"])
        }

        let project = try projectID.map { id -> ProjectRecord in
            guard let p = try host.store.project(id) else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": id.rawValue])
            }
            return p
        }
        let launch = resolveLaunchOptions(request.launch, project: project)
        let resolved = try await resolveAssignee(
            memberID: request.assigneeMemberID,
            selection: request.hasAssigneeSelection ? request.assigneeSelection : nil,
            requestedMode: launch.runtimeMode,
            requireRunnable: request.startNow
        )

        var startThreadSpec: NewThread?
        if request.startNow {
            guard let resolved else {
                throw DomainError(VPErrorCode.taskAssigneeUnavailable, ["reason": "unassigned"])
            }
            await host.refreshGuardrails(projectID: projectID)
            startThreadSpec = buildInitialThread(
                title: title.isEmpty ? (ShortTitleFormatter.make(from: requirements) ?? "Task") : title,
                requirements: requirements.isEmpty ? title : requirements,
                acceptanceCriteria: request.acceptanceCriteria,
                attachments: attachments,
                threadRefs: threadRefs,
                projectID: projectID,
                launch: launch,
                resolved: resolved
            )
        }

        let spec = NewTask(
            projectID: projectID,
            title: title.isEmpty ? nil : title,
            requirements: requirements.isEmpty ? title : requirements,
            acceptanceCriteria: request.acceptanceCriteria,
            attachments: attachments,
            threadRefs: threadRefs,
            assignee: resolved?.assignee,
            source: source,
            launch: launch
        )
        let receipt = try await host.submit(.task(.create(spec, start: startThreadSpec)), commandID: call.commandID, origin: .local)
        guard case let .task(taskID, _, _) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskResponse.with { $0.task = detail }
    }

    // MARK: task.start (HS-01, HS-03, HS-04, HS-05)

    func start(_ request: VPTaskStartRequest, _ call: CallContext) async throws -> VPTaskResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        guard let task = try host.store.task(taskID) else {
            throw DomainError(VPErrorCode.taskNotFound, ["task": taskID.rawValue])
        }
        guard task.stage == .todo, task.threadID == nil else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": task.stage.rawValue])
        }
        guard let existingAssignee = task.assignee else {
            throw DomainError(VPErrorCode.taskAssigneeUnavailable, ["reason": "unassigned"])
        }
        let project = try task.projectID.flatMap { try host.store.project($0) }
        let launch = resolveLaunchOptions(VPMap.taskLaunch(task.launch), project: project)
        let resolved: ResolvedAssignee?
        switch existingAssignee {
        case let .member(m):
            resolved = try await resolveAssignee(memberID: m.memberID, selection: nil, requestedMode: launch.runtimeMode, requireRunnable: true)
        case let .agent(sel, _, _):
            resolved = try await resolveAssignee(memberID: "", selection: VPMap.selection(sel), requestedMode: launch.runtimeMode, requireRunnable: true)
        }
        guard let resolved else {
            throw DomainError(VPErrorCode.taskAssigneeUnavailable)
        }
        await host.refreshGuardrails(projectID: task.projectID)
        let threadSpec = buildInitialThread(
            title: task.title,
            requirements: task.requirements,
            acceptanceCriteria: task.acceptanceCriteria,
            attachments: task.attachments,
            threadRefs: task.threadRefs,
            projectID: task.projectID,
            launch: launch,
            resolved: resolved
        )
        _ = try await host.submit(.task(.start(taskID: taskID, spec: threadSpec, assignee: resolved.assignee)),
                                  commandID: call.commandID, origin: .local)
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskResponse.with { $0.task = detail }
    }

    // MARK: task.update

    func update(_ request: VPTaskUpdateRequest, _ call: CallContext) async throws -> VPTaskResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        guard let existing = try host.store.task(taskID) else {
            throw DomainError(VPErrorCode.taskNotFound, ["task": taskID.rawValue])
        }
        let projectID: ProjectID? = request.setProject
            ? (request.projectID.isEmpty ? nil : try HostContext.id(request.projectID, "project_id"))
            : existing.projectID
        let project = try projectID.flatMap { try host.store.project($0) }
        let launch: TaskLaunchOptions? = request.hasLaunch ? resolveLaunchOptions(request.launch, project: project) : nil
        var assignee: TaskAssignee? = nil
        if request.setAssignee {
            let mode = launch?.runtimeMode ?? existing.launch.runtimeMode
            let resolved = try await resolveAssignee(
                memberID: request.assigneeMemberID,
                selection: request.hasAssigneeSelection ? request.assigneeSelection : nil,
                requestedMode: mode,
                requireRunnable: false
            )
            assignee = resolved?.assignee
        }
        _ = try await host.submit(.task(.update(
            taskID: taskID,
            title: request.hasTitle ? request.title : nil,
            requirements: request.hasRequirements ? request.requirements : nil,
            acceptanceCriteria: request.hasAcceptanceCriteria ? request.acceptanceCriteria : nil,
            setAssignee: request.setAssignee,
            assignee: assignee,
            setProject: request.setProject,
            projectID: projectID,
            launch: launch
        )), commandID: call.commandID, origin: .local)
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskResponse.with { $0.task = detail }
    }

    // MARK: task.deliver ("按当前内容交付", HS-06)

    func deliver(_ request: VPTaskDeliverRequest, _ call: CallContext) async throws -> VPTaskResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        guard let task = try host.store.task(taskID) else {
            throw DomainError(VPErrorCode.taskNotFound, ["task": taskID.rawValue])
        }
        guard let threadID = task.threadID, let thread = try host.store.thread(threadID) else {
            throw DomainError(VPErrorCode.taskInvalidTransition, ["task": taskID.rawValue, "stage": task.stage.rawValue])
        }
        var checkpoint = thread.lastCheckpoint
        var stats = thread.changeStats
        if case let .ready(path, _, true) = thread.workspace {
            let service = host.workspace()
            let ref = "refs/veil/checkpoints/\(threadID.rawValue)/deliver-\(Int64(Date().timeIntervalSince1970 * 1000))"
            checkpoint = try await service.captureCheckpoint(workspace: path, ref: ref, parent: thread.lastCheckpoint)
            if let base = thread.baseCheckpoint, let cp = checkpoint {
                let paths = thread.workspaceMode == .main ? thread.attributedPaths : nil
                let diff = try await service.diffStats(workspace: path, from: base, to: cp, paths: paths)
                stats = ChangeStats(files: diff.files, additions: diff.additions, deletions: diff.deletions)
            }
        }
        let evidence: (commands: [TaskCommandEvidence], finalReplyItemID: ItemID?, finalReplyText: String?) =
            (try? host.store.roundEvidence(
                threadID: threadID,
                startTurnID: task.currentRound?.startTurnID,
                endTurnID: thread.lastTurnID
            )) ?? (commands: [], finalReplyItemID: nil, finalReplyText: nil)
        let commandEvidence = await adjustedManualDeliveryCommandEvidence(
            evidence.commands,
            task: task,
            thread: thread,
            newCheckpoint: checkpoint
        )
        let summary = thread.completionSummary ?? evidence.finalReplyText.map { ThreadSummaryText.clean($0, limit: 240) }
        _ = try await host.submit(.task(.deliver(
            taskID: taskID,
            checkpoint: checkpoint,
            stats: stats,
            attributedPaths: thread.attributedPaths,
            summary: summary,
            finalReplyItemID: evidence.finalReplyItemID,
            finalReplyText: evidence.finalReplyText,
            commandEvidence: commandEvidence
        )), commandID: call.commandID, origin: .local)
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskResponse.with { $0.task = detail }
    }

    private func adjustedManualDeliveryCommandEvidence(
        _ commands: [TaskCommandEvidence],
        task: TaskRecord,
        thread: ThreadRecord,
        newCheckpoint: String?
    ) async -> [TaskCommandEvidence] {
        guard commands.contains(where: \.afterLastFileChange) else { return commands }
        let currentRoundNumber = task.currentRound?.number ?? max(1, task.roundCount)
        let previousDelivery = task.currentDelivery.flatMap { $0.roundNumber == currentRoundNumber ? $0 : nil }
        let previousCheckpoint: String? = if let previousDelivery {
            previousDelivery.checkpoint
        } else {
            thread.lastCheckpoint
        }
        let versionUnchanged = await sameFrozenVersion(
            previousCheckpoint: previousCheckpoint,
            newCheckpoint: newCheckpoint,
            thread: thread
        )
        if !versionUnchanged {
            return commands.map { cmd in
                var copy = cmd
                copy.afterLastFileChange = false
                return copy
            }
        }
        let previouslyDowngraded = Set(
            previousDelivery?.commandEvidence
                .filter { !$0.afterLastFileChange }
                .map(\.itemID) ?? []
        )
        guard !previouslyDowngraded.isEmpty else { return commands }
        return commands.map { cmd in
            var copy = cmd
            if previouslyDowngraded.contains(cmd.itemID) {
                copy.afterLastFileChange = false
            }
            return copy
        }
    }

    private func sameFrozenVersion(previousCheckpoint: String?, newCheckpoint: String?, thread: ThreadRecord) async -> Bool {
        guard case let .ready(path, _, true) = thread.workspace,
              let previousCheckpoint, !previousCheckpoint.isEmpty, !previousCheckpoint.hasPrefix("-"),
              let newCheckpoint, !newCheckpoint.isEmpty, !newCheckpoint.hasPrefix("-") else {
            return false
        }
        let service = host.workspace()
        let previousTree = await service.git.value(["rev-parse", "\(previousCheckpoint)^{tree}"], in: path)
        let newTree = await service.git.value(["rev-parse", "\(newCheckpoint)^{tree}"], in: path)
        guard let previousTree, !previousTree.isEmpty, let newTree, !newTree.isEmpty else {
            return false
        }
        return previousTree == newTree
    }

    // MARK: task.review (HS-06 version check + CAS accept/revise)

    func review(_ request: VPTaskReviewRequest, _ call: CallContext) async throws -> VPTaskReviewResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        let deliveryID: TaskDeliveryID = try HostContext.id(request.deliveryID, "delivery_id")
        let verdict: TaskReviewVerdict = switch request.verdict {
        case .accepted: .accepted
        case .changesRequested: .changesRequested
        default: throw DomainError(VPErrorCode.invalidArgument, ["field": "verdict"])
        }
        guard let task = try host.store.task(taskID) else {
            throw DomainError(VPErrorCode.taskNotFound, ["task": taskID.rawValue])
        }
        // Only run filesystem version check if this isn't already an idempotent replay of an accepted review.
        let isIdempotentReplay = task.latestReview.map { !$0.reverted && $0.deliveryID == deliveryID && $0.verdict == verdict } ?? false
        if verdict == .accepted, !isIdempotentReplay, task.stage == .awaitingReview,
           let delivery = task.currentDelivery, delivery.id == deliveryID, !delivery.superseded,
           let threadID = task.threadID, let thread = try host.store.thread(threadID) {
            try await verifyDeliveryVersion(delivery: delivery, thread: thread, taskID: taskID)
        }

        var followUp: MessageInput?
        if verdict == .changesRequested {
            let attachments = try host.blobs.resolve(request.attachments, dataDirectory: DataDirectory(host.dataDirectory))
            let refs = try request.threadRefs.map { try HostContext.id($0, "thread_refs") as ThreadID }
            var msg = MessageInput(text: request.comment, attachments: attachments, threadRefs: refs)
            if case let .member(m) = task.assignee,
               let refreshed = try? await resolveAssignee(memberID: m.memberID, selection: nil, requestedMode: task.launch.runtimeMode, requireRunnable: true) {
                msg.role = refreshed.role
            }
            followUp = msg
        }

        let receipt = try await host.submit(.task(.review(
            taskID: taskID, deliveryID: deliveryID, verdict: verdict,
            comment: request.comment.isEmpty ? nil : request.comment, followUp: followUp
        )), commandID: call.commandID, origin: .local)
        let alreadyApplied: Bool
        if case let .task(_, _, applied) = receipt.result { alreadyApplied = applied } else { alreadyApplied = false }
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskReviewResponse.with {
            $0.task = detail
            $0.alreadyApplied = alreadyApplied
        }
    }

    // MARK: Cancel / Reopen / Untrack / Archive / Get / List / Verify / Integration

    func action(_ kind: ActionKind, _ request: VPTaskActionRequest, _ call: CallContext) async throws -> VPTaskResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        let cmd: TaskCommand = switch kind {
        case .cancel: .cancel(taskID: taskID)
        case .reopen: .reopen(taskID: taskID)
        case .untrack: .untrack(taskID: taskID)
        case .archive: .archive(taskID: taskID)
        }
        _ = try await host.submit(.task(cmd), commandID: call.commandID, origin: .local)
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskResponse.with { $0.task = detail }
    }

    func get(_ request: VPTaskGetRequest) async throws -> VPTaskResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskResponse.with { $0.task = detail }
    }

    func list(_ request: VPTaskListRequest) async throws -> VPTaskListResponse {
        let projectID: ProjectID? = request.projectID.isEmpty ? nil : try HostContext.id(request.projectID, "project_id")
        let parentID: TaskID? = request.parentTaskID.isEmpty ? nil : try HostContext.id(request.parentTaskID, "parent_task_id")
        let page = try host.store.listTasks(
            projectID: projectID,
            assigneeMemberID: request.assigneeMemberID.isEmpty ? nil : request.assigneeMemberID,
            parentTaskID: parentID,
            stage: VPMap.taskStage(request.stage),
            includeTerminal: request.includeTerminal,
            onlyTerminal: request.onlyTerminal,
            includeArchived: request.includeArchived,
            search: request.search.isEmpty ? nil : request.search,
            limit: request.limit == 0 ? 50 : Int(request.limit),
            pageToken: request.pageToken.isEmpty ? nil : request.pageToken
        )
        let threads = await host.processor.read { $0.threads }
        let counts = (try? host.store.subtaskCounts(for: page.tasks.map(\.id))) ?? [:]
        return VPTaskListResponse.with {
            $0.tasks = page.tasks.map { task in
                VPMap.taskSummary(task, thread: task.threadID.flatMap { threads[$0] }, subtasks: counts[task.id] ?? .init())
            }
            $0.nextPageToken = page.nextPageToken ?? ""
        }
    }

    func verify(_ request: VPTaskVerifyRequest) async throws -> VPTaskVerifyResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        let deliveryID: TaskDeliveryID? = request.deliveryID.isEmpty ? nil : try HostContext.id(request.deliveryID, "delivery_id")
        return try await host.runTaskVerification(
            taskID: taskID, deliveryID: deliveryID,
            trustDigest: request.trustDigest.isEmpty ? nil : request.trustDigest,
            autoTriggered: false
        )
    }

    func setIntegration(_ request: VPTaskSetIntegrationRequest, _ call: CallContext) async throws -> VPTaskResponse {
        let taskID: TaskID = try HostContext.id(request.taskID, "task_id")
        guard let integration = VPMap.taskIntegration(request.integration) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "integration"])
        }
        _ = try await host.submit(.task(.recordIntegration(
            taskID: taskID, integration: integration,
            prURL: request.prURL.isEmpty ? nil : request.prURL,
            prNumber: request.prNumber == 0 ? nil : request.prNumber
        )), commandID: call.commandID, origin: .local)
        let detail = try await host.loadTaskDetail(taskID)
        return VPTaskResponse.with { $0.task = detail }
    }

    // MARK: Resolution & Verification Helpers

    private struct ResolvedAssignee {
        var assignee: TaskAssignee
        var selection: ModelSelection
        var effectiveMode: RuntimeMode
        var role: RoleAssignment?
    }

    /// HS-05: Git project defaults to worktree (overridable to main); non-Git uses main; no project uses scratch.
    private func resolveLaunchOptions(_ raw: VPTaskLaunchOptions, project: ProjectRecord?) -> TaskLaunchOptions {
        let mode = VPMap.mode(raw.runtimeMode) ?? project?.defaults?.runtimeMode ?? .autoAcceptEdits
        let workMode: WorkMode = raw.workMode == .orchestrated ? .orchestrated : .direct
        let workspace: WorkspaceMode
        if let project {
            if project.git?.isRepository == true {
                workspace = raw.workspaceMode == .main ? .main : .worktree
            } else {
                workspace = .main
            }
        } else {
            workspace = .scratch
        }
        return TaskLaunchOptions(
            workspaceMode: workspace,
            baseBranch: raw.baseBranch.isEmpty ? nil : raw.baseBranch,
            runtimeMode: mode,
            workMode: workMode
        )
    }

    /// HS-03 & HS-04: resolve member (with fallbacks & ceiling) or agent, clamping permission mode.
    private func resolveAssignee(memberID: String, selection: VPModelSelection?, requestedMode: RuntimeMode,
                                 requireRunnable: Bool) async throws -> ResolvedAssignee? {
        let instances = await host.instanceMap()
        if !memberID.isEmpty {
            guard let member = try await host.team.member(id: memberID) else {
                throw DomainError(VPErrorCode.taskAssigneeUnavailable, ["member": memberID, "reason": "member_deleted"])
            }
            let primaryDriver = InstanceID(validating: member.selection.instanceID).flatMap { instances[$0]?.driver }
            do {
                let role = try TeamService.assign(member, instances: instances, now: Date(), parentCeiling: requestedMode)
                let inst = instances[role.selection.instance]
                let assignee = TaskAssignee.member(TaskMemberAssignee(
                    memberID: member.id,
                    memberName: member.name,
                    memberRevision: Int(member.revision),
                    selection: role.selection,
                    ceiling: role.ceiling,
                    canDelegate: member.canDelegate,
                    usedFallback: role.fallback,
                    fallbackFrom: role.fallback ? (primaryDriver ?? member.selection.model) : nil,
                    driver: inst?.driver,
                    model: role.selection.model ?? inst?.models.first?.id
                ))
                return ResolvedAssignee(assignee: assignee, selection: role.selection, effectiveMode: role.ceiling, role: role)
            } catch let error as DomainError {
                if requireRunnable {
                    var recovery = error.recovery
                    if recovery.isEmpty, let primaryID = InstanceID(validating: member.selection.instanceID),
                       let primary = instances[primaryID] {
                        recovery.append(.runSetup(instance: primary.id, driver: primary.driver))
                    }
                    throw DomainError(VPErrorCode.taskAssigneeUnavailable,
                                      ["member": member.name, "cause": error.code],
                                      recovery: recovery)
                }
                let sel = try? VPMap.selection(member.selection)
                let inst = sel.flatMap { instances[$0.instance] }
                let ceiling = min(VPMap.mode(member.ceiling) ?? .auto, requestedMode)
                let assignee = TaskAssignee.member(TaskMemberAssignee(
                    memberID: member.id, memberName: member.name, memberRevision: Int(member.revision),
                    selection: sel, ceiling: ceiling, canDelegate: member.canDelegate,
                    usedFallback: false, fallbackFrom: nil, driver: inst?.driver, model: sel?.model
                ))
                return ResolvedAssignee(assignee: assignee, selection: sel ?? ModelSelection(instance: InstanceID("")),
                                        effectiveMode: ceiling, role: nil)
            }
        }
        if let selection, !selection.instanceID.isEmpty {
            let sel = try VPMap.selection(selection)
            guard let inst = instances[sel.instance] else {
                throw DomainError(VPErrorCode.taskAssigneeUnavailable, ["instance": sel.instance.rawValue])
            }
            if requireRunnable, !inst.state.isRunnable {
                throw DomainError(VPErrorCode.taskAssigneeUnavailable,
                                  ["driver": inst.driver],
                                  recovery: [.runSetup(instance: inst.id, driver: inst.driver)])
            }
            let effective = inst.supportedMode(atMost: requestedMode) ?? inst.capabilities.effectiveMode(requestedMode)
            let clamped = min(effective, requestedMode)
            let assignee = TaskAssignee.agent(selection: sel, driver: inst.driver, model: sel.model ?? inst.models.first?.id)
            return ResolvedAssignee(assignee: assignee, selection: sel, effectiveMode: clamped, role: nil)
        }
        return nil
    }

    private func buildInitialThread(title: String, requirements: String, acceptanceCriteria: String,
                                    attachments: [AttachmentRef], threadRefs: [ThreadID],
                                    projectID: ProjectID?, launch: TaskLaunchOptions,
                                    resolved: ResolvedAssignee) -> NewThread {
        var sections: [String] = []
        if !title.isEmpty && title != requirements {
            sections.append("# \(title)")
        }
        if !requirements.isEmpty {
            sections.append(requirements)
        }
        let criteria = acceptanceCriteria.trimmingCharacters(in: .whitespacesAndNewlines)
        if !criteria.isEmpty {
            sections.append("Acceptance criteria:\n\(criteria)")
        }
        var message = MessageInput(text: sections.joined(separator: "\n\n"), attachments: attachments, threadRefs: threadRefs)
        message.role = resolved.role
        var spec = NewThread(
            projectID: projectID,
            title: title,
            workMode: resolved.role != nil ? .direct : launch.workMode,
            workspaceMode: launch.workspaceMode,
            selection: resolved.selection,
            runtimeMode: resolved.effectiveMode,
            initialMessage: message
        )
        spec.baseBranch = launch.baseBranch
        return spec
    }

    /// HS-06: verify workspace contents still match the frozen delivery checkpoint before acceptance.
    private func verifyDeliveryVersion(delivery: TaskDeliveryRecord, thread: ThreadRecord, taskID: TaskID) async throws {
        guard case let .ready(path, _, true) = thread.workspace,
              let checkpoint = delivery.checkpoint, !checkpoint.isEmpty else {
            return
        }
        let service = host.workspace()
        switch thread.workspaceMode {
        case .worktree:
            let currentTree = try await service.snapshotTree(workspace: path)
            let deliveredTree = await service.git.value(["rev-parse", "\(checkpoint)^{tree}"], in: path)
            if deliveredTree != currentTree {
                throw DomainError(VPErrorCode.taskDeliveryStale, ["task": taskID.rawValue])
            }
        case .main:
            let paths = delivery.attributedPaths ?? thread.attributedPaths ?? []
            guard !paths.isEmpty else { return }
            let currentTree = try await service.snapshotTree(workspace: path)
            let drift = try await service.diffStats(workspace: path, from: checkpoint, to: currentTree, paths: paths)
            if drift.files > 0 {
                throw DomainError(VPErrorCode.taskDeliveryStale, ["task": taskID.rawValue])
            }
        case .scratch:
            return
        }
    }
}

extension HostContext {
    func loadTaskDetail(_ taskID: TaskID) async throws -> VPTaskDetail {
        guard let snapshot = try store.taskDetail(taskID) else {
            throw DomainError(VPErrorCode.taskNotFound, ["task": taskID.rawValue])
        }
        let threads = await processor.read { $0.threads }
        let thread = snapshot.task.threadID.flatMap { threads[$0] } ?? (try? snapshot.task.threadID.flatMap { try store.thread($0) })
        let subIDs = [taskID] + snapshot.subtasks.map(\.id)
        let counts = (try? store.subtaskCounts(for: subIDs)) ?? [:]
        return VPMap.taskDetail(snapshot, thread: thread, subtaskCounts: counts,
                                verifyInfo: projectVerifyInfo(snapshot.task.projectID))
    }
}
