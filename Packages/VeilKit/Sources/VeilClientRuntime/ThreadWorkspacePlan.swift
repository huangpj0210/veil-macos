import VeilProtocol

/// Where a thread actually edits files. A Git branch can belong to either checkout.
public struct ThreadWorkspacePlan: Equatable, Sendable {
    public enum Kind: Sendable { case main, worktree, scratch }
    public enum Availability: Sendable { case preparing, available, unavailable }

    public let kind: Kind
    public let sharesParent: Bool
    public let availability: Availability

    public init(thread: VPThreadSummary, project: VPProject?, parent: VPThreadSummary? = nil,
                directoryMissing: Bool = false) {
        // A non-isolated delegation is stored as .main even when the parent
        // itself runs in a linked worktree or a scratch folder.
        let samePath = parent?.id == thread.parentThreadID && !thread.workspacePath.isEmpty
            && thread.workspacePath == parent?.workspacePath
        sharesParent = thread.workspaceMode == .main && !thread.parentThreadID.isEmpty
            && (!thread.roleID.isEmpty || samePath)
        let outsideRoot = project?.isGitRepo == true && project?.rootPath.isEmpty == false
            && !thread.workspacePath.isEmpty && thread.workspacePath != project?.rootPath
        let sharedWorktree = sharesParent && (outsideRoot || (samePath && parent?.workspaceMode == .worktree))
        if thread.workspaceMode == .worktree || sharedWorktree {
            kind = .worktree
        } else if thread.workspaceMode == .scratch || thread.projectID.isEmpty {
            kind = .scratch
        } else {
            kind = .main
        }

        if thread.status == .preparing {
            availability = .preparing
        } else if thread.workspacePath.isEmpty || directoryMissing || project?.status == .unavailable
                    || Self.folderErrors.contains(thread.statusError.code) {
            availability = .unavailable
        } else {
            availability = .available
        }
    }

    private static let folderErrors: Set<String> = [
        VPErrorCode.workspaceFolderUnavailable, VPErrorCode.workspaceFolderDenied, VPErrorCode.workspaceFolderTimeout,
        VPErrorCode.projectPathNotFound, VPErrorCode.projectNotDirectory, VPErrorCode.projectUnavailable
    ]
}

extension VPThreadSummary {
    /// Shared by the workspace popover and the thread context menu.
    public var canPromoteWorkspace: Bool {
        workspaceMode == .scratch && projectID.isEmpty && !workspacePath.isEmpty
            && taskID.isEmpty && !TeamPlan.isChat(self)
    }
}
