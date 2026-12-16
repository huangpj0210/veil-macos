import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

extension HostContext {
    static func reviewKey(_ child: ThreadID) -> String { "delegation.applied." + child.rawValue }

    /// Only called from the local human review operation, never from agent tools.
    func applyDelegation(_ request: VPDelegationApplyRequest, commandID: String) async throws -> VPDelegationApplyResponse {
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        let parentID: ThreadID = try Self.id(request.parentThreadID, "parent_thread_id")
        guard let child = try store.thread(id), child.parentThreadID == parentID, child.delegation?.role.isolated == true,
              let parent = try store.thread(parentID), child.projectID == parent.projectID,
              let parentPath = parent.workspace.path.flatMap(PathTools.canonical),
              let childPath = child.workspace.path.flatMap(PathTools.canonical), parentPath != childPath,
              let base = child.baseCheckpoint, let target = child.lastCheckpoint, target == request.checkpoint else {
            throw DomainError(VPErrorCode.workspaceFileConflict)
        }
        let ids: Set<ThreadID> = [id, parentID]
        let paths: Set<String> = [childPath, parentPath]
        let reserved = activeRollbacks.withLock { state in
            guard state.threads.isDisjoint(with: ids), state.workspaces.isDisjoint(with: paths) else { return false }
            state.threads.formUnion(ids)
            state.workspaces.formUnion(paths)
            return true
        }
        guard reserved else { throw DomainError(VPErrorCode.threadBusy) }
        defer {
            activeRollbacks.withLock { state in
                state.threads.subtract(ids)
                state.workspaces.subtract(paths)
            }
        }
        let threads = await processor.read { $0.threads }
        guard let current = threads[id], current.lastCheckpoint == target, current.delegation?.returned == true,
              current.pipeline == nil || current.pipeline?.status == .completed,
              current.workspace == child.workspace, threads[parentID]?.workspace == parent.workspace,
              try store.setting(Self.reviewKey(id), as: String.self) == nil else {
            throw DomainError(VPErrorCode.workspaceFileConflict)
        }
        for row in threads.values where row.activeTurnID != nil || row.settlingTurnID != nil || !row.queuedTurnIDs.isEmpty {
            if ids.contains(row.id) || row.workspace.path.flatMap(PathTools.canonical).map(paths.contains) == true {
                throw DomainError(VPErrorCode.threadBusy, ["thread": row.id.rawValue])
            }
        }
        do {
            let service = workspace()
            // Both worktrees must still belong to the same repository.
            guard let root = await service.git.value(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: parentPath),
                  let linked = await service.git.value(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: childPath),
                  let common = PathTools.canonical(root), common == PathTools.canonical(linked) else {
                throw DomainError(VPErrorCode.workspaceFileConflict)
            }
            let backup = try await service.applyDelegation(
                in: parentPath, base: base, reviewed: target,
                recoveryRef: "refs/veil/checkpoints/\(parentID.rawValue)/before-apply-\(commandID)")
            try store.setSetting(Self.reviewKey(id), target)
            if let taskID = current.taskID {
                _ = try? await processor.submit(.task(.recordIntegration(
                    taskID: taskID, integration: .applied, prURL: nil, prNumber: nil
                )), origin: .system)
            }
            return .with { $0.recoveryCheckpoint = backup }
        } catch let error as GitError {
            if ["apply", "conflict"].contains(error.step) { throw DomainError(VPErrorCode.workspaceFileConflict) }
            throw DomainError(VPErrorCode.workspaceGitFailed, ["step": error.step])
        }
    }
}
