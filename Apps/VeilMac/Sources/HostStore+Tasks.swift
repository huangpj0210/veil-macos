import Foundation
import VeilClientRuntime
import VeilProtocol

/// Captures a task acceptance so the user gets an 8-second Undo toast without a confirmation modal (MA-73).
struct UndoableTaskAccept: Identifiable, Equatable {
    let id = UUID()
    let taskID: String
    let title: String
}

/// Typed, idempotent VP task calls and task-detail loaders on `HostStore` (RT-02, RT-04, MA-73).
extension HostStore {
    @discardableResult
    func createTask(_ request: VPTaskCreateRequest, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskCreate, request, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    @discardableResult
    func createTaskOrThrow(_ request: VPTaskCreateRequest, commandID: String? = nil) async throws -> VPTaskDetail {
        let response: VPTaskResponse = try await self.request(.taskCreate, request, commandID: commandID)
        taskRevision &+= 1
        return response.task
    }

    @discardableResult
    func startTask(id: String, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskStart, VPTaskStartRequest.with { $0.taskID = id }, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    @discardableResult
    func updateTask(_ request: VPTaskUpdateRequest, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskUpdate, request, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    @discardableResult
    func deliverTask(id: String, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskDeliver, VPTaskDeliverRequest.with { $0.taskID = id }, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    /// Submits a task review verdict. Accepting presents an 8-second Undo toast (MA-73).
    /// Throws remote errors (such as `task.delivery_stale`) so callers can render inline recovery UI (MA-74).
    func reviewTask(
        taskID: String,
        deliveryID: String,
        verdict: VPTaskReviewVerdict,
        comment: String = "",
        attachments: [VPAttachment] = [],
        threadRefs: [String] = [],
        commandID: String? = nil
    ) async throws -> VPTaskReviewResponse {
        let req = VPTaskReviewRequest.with {
            $0.taskID = taskID
            $0.deliveryID = deliveryID
            $0.verdict = verdict
            $0.comment = comment
            $0.attachments = attachments
            $0.threadRefs = threadRefs
        }
        let response: VPTaskReviewResponse = try await request(.taskReview, req, commandID: commandID)
        taskRevision &+= 1
        if verdict == .accepted, response.task.summary.assignee.kind == .member,
           response.task.summary.parentTaskID.isEmpty,
           UserDefaults.standard.string(forKey: MemberGuideProgress.acceptedKey)?.isEmpty != false {
            UserDefaults.standard.set(taskID, forKey: MemberGuideProgress.acceptedKey)
        }
        if verdict == .accepted && !response.alreadyApplied {
            showTaskAcceptUndo(taskID: taskID, title: response.task.summary.title)
        }
        return response
    }

    @discardableResult
    func cancelTask(id: String, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskCancel, VPTaskActionRequest.with { $0.taskID = id }, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    @discardableResult
    func reopenTask(id: String, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskReopen, VPTaskActionRequest.with { $0.taskID = id }, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    @discardableResult
    func untrackTask(id: String, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskUntrack, VPTaskActionRequest.with { $0.taskID = id }, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    @discardableResult
    func archiveTask(id: String, commandID: String? = nil) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskArchive, VPTaskActionRequest.with { $0.taskID = id }, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    func getTask(id: String) async throws -> VPTaskDetail {
        let response: VPTaskResponse = try await request(.taskGet, VPTaskGetRequest.with { $0.taskID = id })
        return response.task
    }

    func listTasks(_ req: VPTaskListRequest) async -> VPTaskListResponse? {
        try? await request(.taskList, req)
    }

    func verifyTask(taskID: String, deliveryID: String = "", trustDigest: String = "") async throws -> VPTaskVerifyResponse {
        let response: VPTaskVerifyResponse = try await request(.taskVerify, VPTaskVerifyRequest.with {
            $0.taskID = taskID
            $0.deliveryID = deliveryID
            $0.trustDigest = trustDigest
        })
        taskRevision &+= 1
        return response
    }

    @discardableResult
    func setTaskIntegration(
        taskID: String,
        integration: VPTaskIntegrationState,
        prURL: String = "",
        prNumber: UInt32 = 0,
        commandID: String? = nil
    ) async -> VPTaskDetail? {
        let response: VPTaskResponse? = await call(.taskSetIntegration, VPTaskSetIntegrationRequest.with {
            $0.taskID = taskID
            $0.integration = integration
            $0.prURL = prURL
            $0.prNumber = prNumber
        }, commandID: commandID)
        if response != nil { taskRevision &+= 1 }
        return response?.task
    }

    @discardableResult
    func renameThread(id: String, title: String, commandID: String? = nil) async -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let res: VPEmpty? = await call(.threadRename, VPThreadRenameRequest.with {
            $0.threadID = id
            $0.title = trimmed
        }, commandID: commandID)
        if res != nil { taskRevision &+= 1 }
        return res != nil
    }

    /// Creates a `TaskDetailStore` attached to this host's `task.get` RPC (RT-04).
    func makeTaskDetailStore(for taskID: String) -> TaskDetailStore {
        let store = TaskDetailStore(taskID: taskID)
        store.attach { [weak self] id in
            guard let self else { throw VPRemoteError(code: VPErrorCode.connectionClosed) }
            return try await self.getTask(id: id)
        }
        return store
    }

    /// Applies a completed delegated subtask's worktree changes onto its parent workspace (MA-77).
    @discardableResult
    func applySubtaskToParent(childThreadID: String, parentThreadID: String = "", checkpoint: String = "") async -> Bool {
        let resolvedParent = parentThreadID.isEmpty ? (shell.threads[childThreadID]?.parentThreadID ?? "") : parentThreadID
        let response: VPDelegationApplyResponse? = await call(.delegationApply, VPDelegationApplyRequest.with {
            $0.threadID = childThreadID
            $0.parentThreadID = resolvedParent
            $0.checkpoint = checkpoint
        })
        if response != nil { taskRevision &+= 1 }
        return response != nil
    }

    // MARK: 8-second Undo toast for Task Acceptance (MA-73)

    func showTaskAcceptUndo(taskID: String, title: String) {
        taskAcceptUndoTask?.cancel()
        let entry = UndoableTaskAccept(taskID: taskID, title: title)
        pendingTaskAcceptUndo = entry
        taskAcceptUndoTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, self?.pendingTaskAcceptUndo?.id == entry.id else { return }
            self?.pendingTaskAcceptUndo = nil
        }
    }

    func dismissTaskAcceptUndo() {
        taskAcceptUndoTask?.cancel()
        taskAcceptUndoTask = nil
        pendingTaskAcceptUndo = nil
    }

    @discardableResult
    func undoTaskAccept() async -> Bool {
        guard let entry = pendingTaskAcceptUndo else { return false }
        dismissTaskAcceptUndo()
        guard await reopenTask(id: entry.taskID) != nil else { return false }
        if UserDefaults.standard.string(forKey: MemberGuideProgress.acceptedKey) == entry.taskID {
            UserDefaults.standard.removeObject(forKey: MemberGuideProgress.acceptedKey)
        }
        return true
    }
}
