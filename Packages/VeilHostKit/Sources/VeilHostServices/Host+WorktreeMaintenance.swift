import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

extension HostContext {
    struct OwnedCheckout {
        let thread: ThreadRecord
        let path: String
        let branch: String
    }

    /// A matching branch prefix alone never proves ownership. Require the
    /// recorded location, current branch, owning project, and linked Git dir.
    func ownedCheckout(_ thread: ThreadRecord, project: ProjectRecord) async throws -> OwnedCheckout {
        let directory = await processor.read { $0.config.worktreesRoot }
        guard thread.projectID == project.id, thread.workspaceMode == .worktree, thread.delegation == nil,
              case let .ready(path, branch?, true) = thread.workspace, let canonical = PathTools.canonical(path),
              let base = PathTools.canonical(directory), canonical.hasPrefix(base + "/"),
              branch.hasSuffix("-" + thread.id.rawValue.suffix(6)),
              await workspace().managedCheckout(root: project.rootPath, path: canonical, branch: branch) else {
            throw DomainError(VPErrorCode.workspaceFileConflict)
        }
        return OwnedCheckout(thread: thread, path: canonical, branch: branch)
    }

    func maintenanceDetails(_ input: VPWorkspaceWorktreesResponse, root: String, threads: [ThreadRecord]) async -> VPWorkspaceWorktreesResponse {
        var response = input
        let service = workspace()
        let info = await service.inspect(root)
        let baseline = info.defaultBranch ?? ""
        response.baseline = baseline
        if let head = try? await service.cleanHead(root, branch: baseline) { response.baselineHead = head }
        let byID = Dictionary(uniqueKeysWithValues: threads.map { ($0.id.rawValue, $0) })
        for i in response.worktrees.indices where !response.worktrees[i].isMain {
            let row = response.worktrees[i]
            guard let thread = byID[row.threadID], thread.workspaceMode == .worktree, !Task.isCancelled else { continue }
            if let bytes = WorkspaceService.allocatedBytes(at: row.path) { response.worktrees[i].allocatedBytes = bytes }
            guard let project = try? thread.projectID.flatMap({ try store.project($0) }), project.rootPath == root,
                  let checkout = try? await ownedCheckout(thread, project: project), !row.dirty, !baseline.isEmpty,
                  thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty else { continue }
            if thread.lifecycle == .done || thread.lifecycle == .archived {
                response.worktrees[i].mergedAndClean = await service.mergedAndClean(root: root, path: checkout.path,
                                                                                   branch: checkout.branch, baseline: baseline)
            }
            if !response.baselineHead.isEmpty, !row.head.isEmpty, row.branch != baseline {
                let ahead = await service.git.value(["rev-list", "--count", response.baselineHead + "..HEAD"], in: checkout.path)
                response.worktrees[i].canIntegrate = (ahead.flatMap(Int.init) ?? 0) > 0
            }
        }
        return response
    }

    func reserveWorkspaces(_ paths: Set<String>) throws {
        guard activeRollbacks.withLock({ state in
            guard state.workspaces.isDisjoint(with: paths) else { return false }
            state.workspaces.formUnion(paths)
            return true
        }) else { throw DomainError(VPErrorCode.threadBusy) }
    }

    func requireIdle(_ paths: Set<String>) async throws {
        let rows = await processor.read { Array($0.threads.values) }
        for row in rows where row.workspace.path.flatMap(PathTools.canonical).map(paths.contains) == true {
            if row.activeTurnID != nil || row.settlingTurnID != nil || !row.queuedTurnIDs.isEmpty || row.pipeline?.isRunning == true {
                throw DomainError(VPErrorCode.threadBusy)
            }
        }
        let active = await terminals.list(threadID: nil).filter(\.running)
        for session in active {
            if let cwd = PathTools.canonical(session.cwd), paths.contains(where: { cwd == $0 || cwd.hasPrefix($0 + "/") }) {
                throw DomainError(VPErrorCode.threadBusy)
            }
        }
    }

    func cleanMergedWorktree(_ id: ThreadID) async throws -> VPWorkspaceCleanupResponse {
        guard let row = try store.thread(id), let projectID = row.projectID, let project = try store.project(projectID),
              row.lifecycle == .done || row.lifecycle == .archived else { throw DomainError(VPErrorCode.threadBusy) }
        let checkout = try await ownedCheckout(row, project: project)
        let paths: Set<String> = [checkout.path, PathTools.canonical(project.rootPath) ?? project.rootPath]
        try reserveWorkspaces(paths)
        defer { activeRollbacks.withLock { $0.workspaces.subtract(paths) } }
        try await requireIdle([checkout.path])
        let service = workspace()
        guard let base = await service.inspect(project.rootPath).defaultBranch,
              let head = await service.mergedCleanHead(root: project.rootPath, path: checkout.path, branch: checkout.branch, baseline: base),
              let current = try store.thread(id), current.workspace == row.workspace, current.lifecycle == row.lifecycle else {
            throw DomainError(VPErrorCode.workspaceFileConflict)
        }
        try await processor.submit(.beginWorktreeCleanup(threadID: id, workspace: row.workspace, path: checkout.path, head: head))
        let removed: WorktreeCleanupResult
        do {
            removed = try await service.removeWorktree(projectRoot: project.rootPath, path: checkout.path,
                                                       recoveryLabel: id.rawValue, forceIfDirty: false, deleteBranch: true)
        } catch {
            let intact = await service.managedCheckout(root: project.rootPath, path: checkout.path, branch: checkout.branch)
            try await processor.submit(.finishWorktreeCleanup(threadID: id, removed: !intact))
            throw error
        }
        try await processor.submit(.finishWorktreeCleanup(threadID: id, removed: true))
        return .with {
            $0.removedPath = removed.removedPath
            $0.removedBranch = removed.removedBranch
        }
    }
}
