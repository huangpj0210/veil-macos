import Foundation
import VeilProtocol

/// Shared children use their owner's single linked checkout. Retain the exact
/// merged revision until restoration succeeds, including across a host restart.
public struct ReleasedWorktree: Codable, Sendable, Equatable {
    let owner: ThreadID
    let originalPath: String
    let path: String
    let branch: String
    let head: String
}

extension DecisionContext {
    func sharingWorktree(_ checkout: ReleasedWorktree) -> [ThreadID] {
        state.threads.values.filter { $0.releasedWorktree == checkout }.map(\.id).sorted()
    }

    /// Commit the restore point before Git removes anything. A crash on either
    /// side of removal can then be recovered by the same idempotent preparation.
    mutating func beginWorktreeCleanup(_ id: ThreadID, expected: WorkspaceState, path: String, head: String) throws {
        let owner = try thread(id)
        guard envelope.origin == .system, owner.workspaceMode == .worktree, owner.delegation == nil,
              owner.lifecycle == .done || owner.lifecycle == .archived, owner.workspace == expected,
              case let .ready(original, branch?, true) = expected, !head.isEmpty,
              !state.cleaningWorktrees.contains(id) else { throw DomainError(VPErrorCode.threadBusy) }
        let checkout = ReleasedWorktree(owner: id, originalPath: original, path: path, branch: branch, head: head)
        for var row in state.threads.values.filter({ $0.workspace.path == original }).sorted(by: { $0.id < $1.id }) {
            guard row.projectID == owner.projectID, row.activeTurnID == nil, row.settlingTurnID == nil,
                  row.queuedTurnIDs.isEmpty, row.pipeline?.isRunning != true, !hasPendingChildren(row.id),
                  row.id == id || row.delegation?.returned == true else { throw DomainError(VPErrorCode.threadBusy) }
            row.releasedWorktree = checkout
            row.workspace = .released
            put(row, bump: false)
        }
        state.cleaningWorktrees.insert(id)
    }

    mutating func finishWorktreeCleanup(_ id: ThreadID, removed: Bool) throws {
        guard envelope.origin == .system, state.cleaningWorktrees.remove(id) != nil,
              let checkout = state.threads[id]?.releasedWorktree else { throw DomainError(VPErrorCode.threadBusy) }
        guard !removed else { return }
        for shared in sharingWorktree(checkout) {
            var row = try thread(shared)
            row.workspace = .ready(path: checkout.originalPath, branch: checkout.branch, isGit: true)
            row.releasedWorktree = nil
            put(row, bump: false)
        }
    }

    mutating func restoreReleasedWorktree(_ row: inout ThreadRecord) throws {
        guard let checkout = row.releasedWorktree, row.workspace != .preparing else { return }
        guard !state.cleaningWorktrees.contains(checkout.owner) else { throw DomainError(VPErrorCode.threadBusy) }
        guard let project = row.projectID.flatMap({ state.projects[$0] }) else { throw DomainError(VPErrorCode.projectNotFound) }
        row.workspace = .preparing
        for shared in sharingWorktree(checkout) where shared != row.id {
            var peer = try thread(shared)
            peer.workspace = .preparing
            put(peer, bump: false)
        }
        let effect = PrepareWorkspaceEffect(threadID: checkout.owner, mode: .worktree, projectRoot: project.rootPath,
                                            path: checkout.originalPath, branch: checkout.branch, restoreHead: checkout.head,
                                            canonicalPath: checkout.path)
        enqueue(.prepareWorkspace(effect), lane: checkout.owner)
    }
}
