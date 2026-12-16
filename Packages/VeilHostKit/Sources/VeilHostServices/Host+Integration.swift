import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

extension HostContext {
    /// MA-04. Only a local user can select these commits and this digest.
    /// Reserve every checkout before touching the first branch. Stop at the
    /// first failure, keeping completed entries, the recovery ref and conflicts.
    func integrate(_ input: VPWorkspaceIntegrateRequest) async throws -> VPWorkspaceIntegrateResponse {
        let projectID: ProjectID = try Self.id(input.projectID, "project_id")
        guard let project = try store.project(projectID), let root = PathTools.canonical(project.rootPath),
              !input.baseline.isEmpty, !input.baselineHead.isEmpty, (1...32).contains(input.targets.count),
              Set(input.targets.map(\.threadID)).count == input.targets.count,
              try verification(projectID, digest: input.verifyDigest) != nil else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "integration"])
        }
        let service = workspace()
        var queue = [OwnedCheckout]()
        var paths: Set<String> = [root]
        for target in input.targets {
            let id: ThreadID = try Self.id(target.threadID, "thread_id")
            guard let row = try store.thread(id) else { throw DomainError(VPErrorCode.threadNotFound) }
            let checkout = try await ownedCheckout(row, project: project)
            guard paths.insert(checkout.path).inserted, checkout.branch != input.baseline,
                  try await service.cleanHead(checkout.path, branch: checkout.branch) == target.head else {
                throw DomainError(VPErrorCode.workspaceFileConflict)
            }
            queue.append(checkout)
        }
        let reserved = paths
        try reserveWorkspaces(reserved)
        defer { activeRollbacks.withLock { $0.workspaces.subtract(reserved) } }
        try await requireIdle(paths)
        guard await service.inspect(root).defaultBranch == input.baseline,
              try await service.cleanHead(root, branch: input.baseline) == input.baselineHead else {
            throw DomainError(VPErrorCode.workspaceFileConflict)
        }

        var base = input.baselineHead
        var response = VPWorkspaceIntegrateResponse()
        for (index, entry) in queue.enumerated() {
            let row = entry.thread
            var result = VPIntegrationResult()
            result.threadID = row.id.rawValue
            result.step = "rebase"
            do {
                try Task.checkCancellation()
                try await requireIdle(paths)
                guard try await service.cleanHead(root, branch: input.baseline) == base else {
                    throw DomainError(VPErrorCode.workspaceFileConflict)
                }
                let recovery = "refs/veil/recovery/\(row.id.rawValue)/\(TypeID.make("integration"))"
                result.recoveryRef = recovery
                let tip = try await service.rebaseForIntegration(path: entry.path, branch: entry.branch,
                    expected: input.targets[index].head, base: base, recovery: recovery)
                result.step = "verify"
                guard let action = try verification(projectID, digest: input.verifyDigest) else {
                    throw DomainError(VPErrorCode.workspaceFileConflict)
                }
                let info = try await terminals.open(threadID: row.id.rawValue, cwd: entry.path, shell: nil, action: action,
                    rows: 30, cols: 100, environment: environment.current, appVersion: appVersion, observer: observer)
                result.terminalID = info.terminalID
                let exit = try await awaitVerification(info)
                result.exitCode = exit
                guard exit == 0 else { throw DomainError(VPErrorCode.workspaceGitFailed) }
                result.step = "changed"
                try await requireIdle(paths)
                guard try await service.cleanHead(entry.path, branch: entry.branch) == tip,
                      try await service.cleanHead(root, branch: input.baseline) == base else {
                    throw DomainError(VPErrorCode.workspaceFileConflict)
                }
                if input.draftPullRequests {
                    result.step = "push"
                    _ = try await service.gitPush(workspace: entry.path, setUpstream: true, noVerify: true)
                    result.step = "pr"
                    let pr = try await service.gitCreatePR(workspace: entry.path, title: entry.branch,
                        body: "", base: input.baseline, draft: true, noVerify: true, environment: environment.current)
                    result.pullRequestURL = pr.url
                    try? store.indexPullRequest(thread: row.id, label: "#\(pr.number) \(pr.title) \(pr.url)")
                } else {
                    result.step = "merge"
                    try await service.fastForward(root: root, baseline: input.baseline, expected: base, target: tip)
                    base = tip
                }
                result.step = "done"
            } catch {
                let files = try? await service.git.run(["diff", "--name-only", "--diff-filter=U", "-z"], in: entry.path, readOnly: true)
                result.conflicts = (files ?? "").split(separator: "\0").prefix(50).map { String($0.prefix(512)) }
            }
            response.results.append(result)
            _ = try? await processor.submit(.integrationResult(row.id, step: result.step, conflicts: result.conflicts))
            if result.step == "done", let taskID = row.taskID {
                let state: TaskIntegrationState = input.draftPullRequests ? .prOpened : .merged
                _ = try? await processor.submit(.task(.recordIntegration(
                    taskID: taskID, integration: state,
                    prURL: result.pullRequestURL.isEmpty ? nil : result.pullRequestURL, prNumber: nil
                )), origin: .system)
            }
            if result.step != "done" { break }
        }
        return response
    }

    private func verification(_ id: ProjectID, digest: String) throws -> VPProjectAction? {
        try automation(id).actions.first { $0.id == "verify" && $0.digest == digest }
    }

    private func awaitVerification(_ info: VPTerminalSessionInfo) async throws -> Int32 {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1800))
        do {
            while clock.now < deadline {
                let sessions = await terminals.list(threadID: info.threadID)
                guard let session = sessions.first(where: { $0.terminalID == info.terminalID }) else { break }
                if !session.running { return session.exitCode }
                try await Task.sleep(for: .milliseconds(200))
            }
        } catch {
            try? await terminals.close(terminalID: info.terminalID)
            throw error
        }
        try? await terminals.close(terminalID: info.terminalID)
        throw DomainError(VPErrorCode.workspaceGitFailed)
    }
}
