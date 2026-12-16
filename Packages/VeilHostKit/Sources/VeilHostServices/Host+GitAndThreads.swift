import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilWorkspace

actor RollbackCoordinator {
    private var inFlightByCommand: [CommandID: Task<VPThreadRollbackResponse, any Error>] = [:]
    private var activeThreads: Set<ThreadID> = []

    func run(
        commandID: CommandID,
        threadID: ThreadID,
        operation: @Sendable @escaping () async throws -> VPThreadRollbackResponse
    ) async throws -> VPThreadRollbackResponse {
        if let existing = inFlightByCommand[commandID] {
            return try await existing.value
        }
        guard !activeThreads.contains(threadID) else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }
        activeThreads.insert(threadID)
        let task = Task<VPThreadRollbackResponse, any Error> {
            try await operation()
        }
        inFlightByCommand[commandID] = task
        do {
            let response = try await task.value
            inFlightByCommand.removeValue(forKey: commandID)
            activeThreads.remove(threadID)
            return response
        } catch {
            inFlightByCommand.removeValue(forKey: commandID)
            activeThreads.remove(threadID)
            throw error
        }
    }
}

extension HostContext {
    // MARK: Git, Source Control, Fork & Rollback

    func gitWhy(_ request: VPGitWhyRequest, origin: Origin) async throws -> VPGitWhyResponse {
        let directory: String
        if !request.path.isEmpty {
            guard let canonical = PathTools.canonical(request.path) else {
                throw DomainError(VPErrorCode.projectPathNotFound, ["path": request.path])
            }
            directory = canonical
        } else if !request.threadID.isEmpty {
            let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
            guard let thread = try store.thread(threadID) else { throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue]) }
            if let ready = thread.workspace.path {
                directory = ready
            } else if let projectID = thread.projectID, let project = try store.project(projectID) {
                directory = project.rootPath
            } else {
                throw DomainError(VPErrorCode.threadWorkspaceNotReady, ["thread": threadID.rawValue])
            }
        } else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "path"])
        }
        let service = workspace()
        let info = await service.inspect(directory)
        guard info.isRepository else { throw DomainError(VPErrorCode.workspaceNotGitRepo, ["path": directory]) }

        let attributions: [CommitAttribution]
        do {
            if !request.file.isEmpty, request.line > 0 {
                attributions = [try await service.whyLine(file: request.file, line: Int(request.line), in: directory)]
            } else if !request.commit.isEmpty {
                attributions = [try await service.readProvenance(commit: request.commit, in: directory)]
            } else if !request.threadID.isEmpty {
                let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
                attributions = try await service.commitsAttributed(to: threadID.rawValue, in: directory)
            } else {
                attributions = [try await service.readProvenance(commit: "HEAD", in: directory)]
            }
        } catch let error as GitError {
            throw DomainError(VPErrorCode.workspaceGitFailed, ["step": error.step])
        }

        return .with {
            $0.attributions = attributions.map { attr in
                VPCommitAttribution.with {
                    $0.sha = attr.sha
                    $0.subject = attr.subject
                    $0.author = attr.author
                    $0.committedAtMs = VPMap.millis(attr.committedAt)
                    if let prov = attr.provenance {
                        $0.provenance = .with {
                            $0.threadID = prov.threadID
                            $0.turnID = prov.turnID ?? ""
                            $0.driver = prov.driver
                            $0.model = prov.model ?? ""
                            $0.prompt = prov.prompt ?? ""
                            $0.recordedAtMs = VPMap.millis(prov.recordedAt)
                        }
                    }
                    $0.file = attr.file ?? ""
                    $0.line = UInt32(attr.line ?? 0)
                    $0.lineText = attr.lineText ?? ""
                }
            }
        }
    }

    private func gitThreadWorkspace(_ rawThreadID: String) async throws -> (thread: ThreadRecord, path: String, baseBranch: String?) {
        let threadID: ThreadID = try Self.id(rawThreadID, "thread_id")
        guard let thread = try store.thread(threadID) else {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue])
        }
        guard case let .ready(path, _, isGit) = thread.workspace else {
            throw DomainError(VPErrorCode.threadWorkspaceNotReady, ["thread": threadID.rawValue])
        }
        let actualPath = PathTools.canonical(path) ?? path
        guard !activeRollbacks.withLock({ $0.workspaces.contains(actualPath) }) else { throw DomainError(VPErrorCode.threadBusy) }
        let info = await workspace().inspect(path)
        guard isGit || info.isRepository else {
            throw DomainError(VPErrorCode.workspaceNotGitRepo, ["path": path])
        }
        let project = try thread.projectID.flatMap { try store.project($0) }
        return (thread, path, project?.git?.defaultBranch ?? info.defaultBranch)
    }

    private func mapSourceControlError(_ error: Error) -> DomainError {
        if let domain = error as? DomainError { return domain }
        if let sc = error as? SourceControlError {
            switch sc {
            case .emptyCommitMessage:
                return DomainError(VPErrorCode.invalidArgument, ["field": "message"])
            case .nothingToCommit:
                return DomainError(VPErrorCode.workspaceNothingToCommit)
            case .noRemote:
                return DomainError(VPErrorCode.workspaceGitFailed, ["step": "push"])
            case .ghUnavailable:
                return DomainError(VPErrorCode.workspaceGHUnavailable)
            case .prFailed:
                return DomainError(VPErrorCode.workspaceGitFailed, ["step": "pr"])
            }
        }
        if let git = error as? GitError {
            return DomainError(VPErrorCode.workspaceGitFailed, ["step": git.step])
        }
        return DomainError(VPErrorCode.workspaceGitFailed, ["step": "git"])
    }

    func gitStatus(_ request: VPGitStatusRequest) async throws -> VPGitStatusResponse {
        let (thread, path, baseBranch) = try await gitThreadWorkspace(request.threadID)
        do {
            let status = try await workspace().gitStatus(
                workspace: path,
                baseBranch: baseBranch,
                includePR: request.includePr,
                environment: environment.current
            )
            if request.includePr, status.hasGH {
                try? store.indexPullRequest(thread: thread.id, label: status.pr.map { "#\($0.number) \($0.title) \($0.url)" })
            }
            return .with {
                $0.branch = status.branch
                $0.baseBranch = status.baseBranch
                $0.ahead = status.ahead
                $0.behind = status.behind
                $0.staged = status.staged
                $0.unstaged = status.unstaged
                $0.untracked = status.untracked
                $0.hasUpstream_p = status.hasUpstream
                $0.hasRemote_p = status.hasRemote
                $0.hasGh_p = status.hasGH
                if let pr = status.pr { $0.pr = Self.vpPullRequest(pr) }
            }
        } catch {
            throw mapSourceControlError(error)
        }
    }

    func gitCommit(_ request: VPGitCommitRequest) async throws -> VPGitCommitResponse {
        let (thread, path, _) = try await gitThreadWorkspace(request.threadID)
        // Architecture §9.1: non-fullAccess threads skip repository hooks unless explicitly allowed.
        let noVerify = !(request.allowHooks && thread.runtimeMode == .fullAccess)
        do {
            let committed = try await workspace().gitCommit(
                workspace: path,
                message: request.message,
                stageAll: request.stageAll,
                noVerify: noVerify
            )
            return .with {
                $0.sha = committed.sha
                $0.subject = committed.subject
            }
        } catch {
            throw mapSourceControlError(error)
        }
    }

    func gitPush(_ request: VPGitPushRequest) async throws -> VPGitPushResponse {
        let (thread, path, _) = try await gitThreadWorkspace(request.threadID)
        let noVerify = !(request.allowHooks && thread.runtimeMode == .fullAccess)
        do {
            let pushed = try await workspace().gitPush(
                workspace: path,
                setUpstream: request.setUpstream,
                noVerify: noVerify
            )
            return .with {
                $0.remote = pushed.remote
                $0.branch = pushed.branch
            }
        } catch {
            throw mapSourceControlError(error)
        }
    }

    func gitCreatePR(_ request: VPGitPRCreateRequest) async throws -> VPGitPRCreateResponse {
        let (thread, path, baseBranch) = try await gitThreadWorkspace(request.threadID)
        let noVerify = !(request.allowHooks && thread.runtimeMode == .fullAccess)
        let targetBase = request.base.isEmpty ? (baseBranch ?? "") : request.base
        do {
            let pr = try await workspace().gitCreatePR(
                workspace: path,
                title: request.title,
                body: request.body,
                base: targetBase,
                draft: request.draft,
                noVerify: noVerify,
                environment: environment.current
            )
            try? store.indexPullRequest(thread: thread.id, label: "#\(pr.number) \(pr.title) \(pr.url)")
            if let taskID = thread.taskID {
                _ = try? await processor.submit(.task(.recordIntegration(
                    taskID: taskID, integration: .prOpened, prURL: pr.url, prNumber: UInt32(clamping: pr.number)
                )), origin: .system)
            }
            return .with { $0.pr = Self.vpPullRequest(pr) }
        } catch {
            throw mapSourceControlError(error)
        }
    }

    private static func vpPullRequest(_ pr: PullRequestInfo) -> VPPullRequestInfo {
        .with {
            $0.number = pr.number
            $0.title = pr.title
            $0.url = pr.url
            $0.state = pr.state
            $0.checksState = pr.checksState
        }
    }

    func forkThread(_ request: VPThreadForkRequest, commandID: String, origin: Origin) async throws -> VPThreadCreateResponse {
        let sourceID: ThreadID = try Self.id(request.sourceThreadID, "source_thread_id")
        guard let source = try store.thread(sourceID) else {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": sourceID.rawValue])
        }
        let mode: WorkspaceMode = switch request.workspaceMode {
        case .worktree: .worktree
        case .main: .main
        case .scratch: .scratch
        default: source.workspaceMode
        }
        let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String? = if !title.isEmpty {
            title
        } else if let existing = source.title, !existing.isEmpty {
            existing
        } else {
            nil
        }
        let resolvedCutoff: UInt64? = if request.upToOrdinal > 0 {
            request.upToOrdinal
        } else if source.nextItemOrdinal > 1 {
            source.nextItemOrdinal - 1
        } else {
            nil
        }
        let spec = NewThread(
            projectID: source.projectID,
            title: resolvedTitle,
            workMode: source.workMode,
            workspaceMode: mode,
            selection: source.selection,
            runtimeMode: source.runtimeMode,
            initialMessage: nil,
            forkedFromThreadID: sourceID,
            forkedUpToOrdinal: resolvedCutoff
        )
        let receipt = try await submit(.createThread(spec), commandID: commandID, origin: origin)
        guard case let .thread(newThreadID, turnID) = receipt.result else {
            throw DomainError(VPErrorCode.hostInternal)
        }
        return .with {
            $0.threadID = newThreadID.rawValue
            $0.turnID = turnID?.rawValue ?? ""
        }
    }

    private static func rollbackResponse(from result: CommandResult) throws -> VPThreadRollbackResponse {
        guard case let .rolledBack(restoredCheckpoint, safetyCheckpoint, rolledBackTurns) = result else {
            throw DomainError(VPErrorCode.hostInternal)
        }
        return .with {
            $0.restoredCheckpoint = restoredCheckpoint ?? ""
            $0.safetyCheckpoint = safetyCheckpoint ?? ""
            $0.rolledBackTurns = UInt32(max(0, rolledBackTurns))
        }
    }

    func rollbackThread(_ request: VPThreadRollbackRequest, commandID: String, origin: Origin) async throws -> VPThreadRollbackResponse {
        guard let cmdID = CommandID(validating: commandID) else {
            throw DomainError(VPErrorCode.protocolMissingCommandID)
        }
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        let targetTurnID: TurnID = try Self.id(request.targetTurnID, "target_turn_id")
        if let existing = try store.receipt(for: cmdID) {
            return try Self.rollbackResponse(from: existing.result)
        }
        return try await rollbackCoordinator.run(commandID: cmdID, threadID: threadID) { [self] in
            if let existing = try store.receipt(for: cmdID) {
                return try Self.rollbackResponse(from: existing.result)
            }
            let snapshot = await processor.read { state -> (ThreadRecord?, [ThreadRecord], SessionRecord?, InstanceRecord?) in
                let thread = state.threads[threadID]
                let allThreads = Array(state.threads.values)
                let session = thread?.activeSessionID.flatMap { state.sessions[$0] }
                let instance = thread.flatMap { state.instances[$0.selection.instance] }
                return (thread, allThreads, session, instance)
            }
            guard let thread = snapshot.0 else {
                throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue])
            }
            let workspaceCanonical = thread.workspace.path.map { PathTools.canonical($0) ?? ($0 as NSString).standardizingPath }
            let reserved = activeRollbacks.withLock { state in
                guard !state.threads.contains(threadID), workspaceCanonical.map({ !state.workspaces.contains($0) }) ?? true else {
                    return false
                }
                state.threads.insert(threadID)
                if let workspaceCanonical { state.workspaces.insert(workspaceCanonical) }
                return true
            }
            guard reserved else { throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue]) }
            defer {
                activeRollbacks.withLock { state in
                    state.threads.remove(threadID)
                    if let workspaceCanonical { state.workspaces.remove(workspaceCanonical) }
                }
            }
            let freshThread = await processor.read { $0.threads[threadID] } ?? thread
            guard freshThread.activeTurnID == nil, freshThread.settlingTurnID == nil, freshThread.queuedTurnIDs.isEmpty else {
                throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
            }
            let allTurns = try store.turns(in: threadID)
            guard let targetTurn = allTurns.first(where: { $0.id == targetTurnID }) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "target_turn_id"])
            }
            guard let instance = snapshot.3, instance.capabilities.rollback,
                  let session = snapshot.2, let nativeID = session.nativeSessionID, !nativeID.isEmpty else {
                throw DomainError(VPErrorCode.turnRollbackUnsupported, ["driver": thread.selection.instance.rawValue])
            }
            let turnsToRollback = allTurns.filter { $0.ordinal >= targetTurn.ordinal && $0.sessionID == session.id && $0.startedAt != nil }
            guard !turnsToRollback.isEmpty else {
                throw DomainError(VPErrorCode.turnRollbackUnsupported, ["driver": instance.driver])
            }

            var restoredCheckpoint: String?
            var safetyCheckpoint: String?
            if request.restoreFiles {
                guard case let .ready(path, _, true) = thread.workspace,
                      let targetRef = targetTurn.checkpointBefore else {
                    throw DomainError(VPErrorCode.workspaceNotGitRepo, ["path": thread.workspace.path ?? ""])
                }
                let canonicalPath = PathTools.canonical(path) ?? (path as NSString).standardizingPath
                let hasOtherUser = snapshot.1.contains { other in
                    guard other.id != threadID,
                          other.lifecycle != .archived,
                          let otherPath = other.workspace.path else { return false }
                    let otherCanonical = PathTools.canonical(otherPath) ?? (otherPath as NSString).standardizingPath
                    return otherCanonical == canonicalPath && (other.activeTurnID != nil || other.settlingTurnID != nil || !other.queuedTurnIDs.isEmpty)
                }
                guard !hasOtherUser else {
                    throw DomainError(VPErrorCode.workspaceSharedCannotRestore)
                }
                do {
                    try await workspace().validateRestoreCheckpoint(workspace: path, targetRef: targetRef)
                } catch let error as GitError {
                    throw DomainError(VPErrorCode.workspaceGitFailed, ["step": error.step])
                }
                restoredCheckpoint = targetRef
            }

            // Verify provider rollback succeeds BEFORE modifying workspace files (THR-07).
            guard let performRollback = sessionRollback.withLock({ $0 }) else {
                throw DomainError(VPErrorCode.turnRollbackUnsupported, ["driver": instance.driver])
            }
            do {
                try await performRollback(
                    session.id,
                    threadID,
                    instance.id,
                    instance.driver,
                    thread.workspace.path ?? "",
                    thread.selection,
                    instance.capabilities.effectiveMode(thread.runtimeMode),
                    nativeID,
                    turnsToRollback.count
                )
            } catch let failure as ProviderFailure {
                throw failure.error
            } catch let domain as DomainError {
                throw domain
            } catch {
                throw DomainError(VPErrorCode.turnRollbackUnsupported, ["driver": instance.driver])
            }

            if request.restoreFiles, let targetRef = restoredCheckpoint, let path = thread.workspace.path {
                let undoRef = "refs/veil/checkpoints/\(threadID.rawValue)/pre-restore-\(Int64(Date().timeIntervalSince1970 * 1000))"
                do {
                    safetyCheckpoint = try await workspace().restoreCheckpoint(workspace: path, targetRef: targetRef, undoRef: undoRef)
                } catch let error as GitError {
                    // Provider rollback already dropped native turns; record the turn rollback so Veil state stays aligned.
                    _ = try? await submit(
                        .recordRollback(threadID: threadID, targetTurnID: targetTurnID, restoredCheckpoint: nil,
                                        safetyCheckpoint: nil, rolledBackTurns: turnsToRollback.count),
                        commandID: commandID,
                        origin: origin
                    )
                    throw DomainError(VPErrorCode.workspaceGitFailed, ["step": error.step])
                }
            }

            let receipt = try await submit(
                .recordRollback(threadID: threadID, targetTurnID: targetTurnID, restoredCheckpoint: restoredCheckpoint,
                                safetyCheckpoint: safetyCheckpoint, rolledBackTurns: turnsToRollback.count),
                commandID: commandID,
                origin: origin
            )
            return try Self.rollbackResponse(from: receipt.result)
        }
    }

    func workspaceWorktrees(_ request: VPWorkspaceWorktreesRequest, origin: Origin) async throws -> VPWorkspaceWorktreesResponse {
        let projectRoot: String
        if !request.projectID.isEmpty {
            let projectID: ProjectID = try Self.id(request.projectID, "project_id")
            guard let project = try store.project(projectID) else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
            }
            projectRoot = project.rootPath
        } else if !request.path.isEmpty {
            guard let canonical = PathTools.canonical(request.path) else {
                throw DomainError(VPErrorCode.projectPathNotFound, ["path": request.path])
            }
            let info = await workspace().inspect(canonical)
            guard info.isRepository, let root = info.root else {
                throw DomainError(VPErrorCode.workspaceNotGitRepo, ["path": canonical])
            }
            projectRoot = root
        } else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "project_id"])
        }

        let service = workspace()
        let drifts: [WorktreeDrift]
        let refs: [String]
        do {
            drifts = try await service.inspectWorktrees(projectRoot: projectRoot)
            refs = try await service.listRecoverySnapshots(workspace: projectRoot)
        } catch let error as GitError {
            throw DomainError(VPErrorCode.workspaceGitFailed, ["step": error.step])
        }
        let threads = await processor.read { Array($0.threads.values) }
        var threadByPath: [String: ThreadID] = [:]
        for thread in threads where thread.workspaceMode == .worktree || (thread.workspaceMode == .main && thread.parentThreadID == nil) {
            guard let path = thread.workspace.path else { continue }
            let canonical = PathTools.canonical(path) ?? (path as NSString).standardizingPath
            threadByPath[canonical] = thread.id
        }
        var response = VPWorkspaceWorktreesResponse.with {
            $0.worktrees = drifts.map { drift in
                let canonical = PathTools.canonical(drift.path) ?? (drift.path as NSString).standardizingPath
                return VPWorktreeInfo.with {
                    $0.path = drift.path
                    $0.branch = drift.branch ?? ""
                    $0.head = drift.head ?? ""
                    $0.dirty = drift.dirty
                    $0.unpushedCommits = UInt32(max(0, drift.unpushedCommits))
                    $0.isMain = drift.isMain
                    $0.threadID = threadByPath[canonical]?.rawValue ?? ""
                }
            }
            $0.recoveryRefs = refs
        }
        if request.includeMaintenance, !request.projectID.isEmpty {
            response = await maintenanceDetails(response, root: projectRoot, threads: threads)
        }
        return response
    }

    func workspaceCleanup(_ request: VPWorkspaceCleanupRequest, commandID: String, origin: Origin) async throws -> VPWorkspaceCleanupResponse {
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        if request.onlyMerged {
            return try await cleanMergedWorktree(threadID)
        }
        guard let thread = await processor.read({ $0.threads[threadID] }) else {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue])
        }
        guard thread.workspaceMode == .worktree,
              case let .ready(path, _, true) = thread.workspace,
              let projectID = thread.projectID,
              let project = try store.project(projectID) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
        }
        guard thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
        }
        let actualPath = PathTools.canonical(path) ?? path
        try reserveWorkspaces([actualPath])
        defer { _ = activeRollbacks.withLock { $0.workspaces.remove(actualPath) } }
        try await requireIdle([actualPath])
        let label = "refs/veil/recovery/\(thread.id.rawValue)/\(Int64(Date().timeIntervalSince1970))"
        let result: WorktreeCleanupResult
        do {
            result = try await workspace().removeWorktree(projectRoot: project.rootPath, path: path, recoveryLabel: label,
                                                          forceIfDirty: true, deleteBranch: request.deleteBranch)
        } catch let error as GitError {
            throw DomainError(VPErrorCode.workspaceWorktreeFailed, ["step": error.step])
        }
        if let recovery = result.recovery {
            _ = try? await processor.submit(.worktreeRecoveryPreserved(threadID: threadID, ref: recovery.ref))
        }
        if thread.lifecycle != .archived {
            _ = try? await submit(.setLifecycle(threadID: threadID, lifecycle: .archived, pinned: nil), commandID: commandID, origin: origin)
        }
        return .with {
            $0.removedPath = result.removedPath
            $0.recoveryRef = result.recovery?.ref ?? ""
            $0.recoveryCommit = result.recovery?.commit ?? ""
            $0.removedBranch = result.removedBranch
        }
    }
}
