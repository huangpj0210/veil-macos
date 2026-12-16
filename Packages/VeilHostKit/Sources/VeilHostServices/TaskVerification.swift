import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

/// Serializes host-side task verification per project (HS-07) and handles
/// post-delivery command evidence extraction + auto-verification (HS-08).
actor TaskVerificationCoordinator {
    private var projectQueues: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var busyProjects: Set<String> = []

    func withProjectLock<T: Sendable>(_ projectKey: String, _ body: () async throws -> T) async rethrows -> T {
        if busyProjects.contains(projectKey) {
            await withCheckedContinuation { cont in
                projectQueues[projectKey, default: []].append(cont)
            }
        } else {
            busyProjects.insert(projectKey)
        }
        defer {
            if var queue = projectQueues[projectKey], !queue.isEmpty {
                let next = queue.removeFirst()
                projectQueues[projectKey] = queue
                next.resume()
            } else {
                projectQueues.removeValue(forKey: projectKey)
                busyProjects.remove(projectKey)
            }
        }
        return try await body()
    }
}

extension HostContext {
    private static let taskVerificationLock = TaskVerificationCoordinator()

    static func verifyTrustKey(projectRoot: String) -> String {
        let canonical = PathTools.canonical(projectRoot) ?? projectRoot
        return "task.trusted_verify." + workspaceDigest(canonical)
    }

    func projectVerifyInfo(_ projectID: ProjectID?) -> (hasVerify: Bool, command: String, digest: String, trusted: Bool) {
        guard let projectID, let project = try? store.project(projectID),
              let auto = try? automation(projectID),
              let action = auto.actions.first(where: { $0.id == "verify" }),
              !action.command.isEmpty else {
            return (false, "", "", false)
        }
        let trustedDigest = (try? store.setting(Self.verifyTrustKey(projectRoot: project.rootPath), as: String.self)) ?? ""
        return (true, action.command, action.digest, !action.digest.isEmpty && trustedDigest == action.digest)
    }

    func trustVerifyCommand(projectID: ProjectID, digest: String) throws {
        guard let project = try store.project(projectID) else {
            throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
        }
        let auto = try automation(projectID)
        guard let action = auto.actions.first(where: { $0.id == "verify" }), action.digest == digest else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "trust_digest"])
        }
        try store.setSetting(Self.verifyTrustKey(projectRoot: project.rootPath), digest)
    }

    /// Runs post-delivery evidence extraction (HS-08) and automatic trusted verification (HS-07).
    func handleTaskDelivered(taskID: TaskID, deliveryID: TaskDeliveryID) async -> Command {
        guard let task = try? store.task(taskID),
              let delivery = task.currentDelivery, delivery.id == deliveryID, !delivery.superseded,
              let threadID = task.threadID else {
            return .effectCompleted
        }
        // Extract turn command evidence and final assistant reply text (HS-08).
        if let evidence = try? store.roundEvidence(
            threadID: threadID,
            startTurnID: task.currentRound?.startTurnID,
            endTurnID: delivery.turnID ?? task.currentRound?.endTurnID
        ) {
            let summary = (delivery.summary ?? "").isEmpty
                ? evidence.finalReplyText.map { ThreadSummaryText.clean($0, limit: 240) }
                : nil
            _ = try? await processor.submit(
                .task(.enrichDelivery(
                    taskID: taskID, deliveryID: deliveryID,
                    summary: summary, finalReplyItemID: evidence.finalReplyItemID,
                    finalReplyText: evidence.finalReplyText, commandEvidence: evidence.commands
                )),
                origin: .system
            )
        }
        // Auto-run trusted project verify command asynchronously (serialized per project).
        if let projectID = task.projectID {
            let info = projectVerifyInfo(projectID)
            if info.hasVerify && info.trusted {
                _ = try? await runTaskVerification(taskID: taskID, deliveryID: deliveryID, trustDigest: nil, autoTriggered: true)
            }
        }
        return .effectCompleted
    }

    /// Executes `verify` in the task workspace under per-project serialization (HS-07).
    func runTaskVerification(taskID: TaskID, deliveryID: TaskDeliveryID?, trustDigest: String?,
                             autoTriggered: Bool) async throws -> VPTaskVerifyResponse {
        guard let task = try store.task(taskID) else {
            throw DomainError(VPErrorCode.taskNotFound, ["task": taskID.rawValue])
        }
        guard let projectID = task.projectID, let project = try store.project(projectID) else {
            throw DomainError(VPErrorCode.taskVerifyNotConfigured)
        }
        let info = projectVerifyInfo(projectID)
        guard info.hasVerify else {
            throw DomainError(VPErrorCode.taskVerifyNotConfigured)
        }
        guard let delivery = task.currentDelivery, !delivery.superseded else {
            throw DomainError(VPErrorCode.taskNotAwaitingReview, ["task": taskID.rawValue])
        }
        if let deliveryID, delivery.id != deliveryID {
            throw DomainError(VPErrorCode.taskDeliveryStale, ["task": taskID.rawValue])
        }
        if let trustDigest, !trustDigest.isEmpty {
            try trustVerifyCommand(projectID: projectID, digest: trustDigest)
        } else if !info.trusted {
            let detail = try await loadTaskDetail(taskID)
            return VPTaskVerifyResponse.with {
                $0.task = detail
                $0.requiresTrust = true
                $0.commandName = "verify"
                $0.commandText = info.command
                $0.commandDigest = info.digest
            }
        }
        guard let threadID = task.threadID, let thread = try store.thread(threadID),
              case let .ready(workspacePath, _, isGit) = thread.workspace else {
            throw DomainError(VPErrorCode.threadWorkspaceNotReady)
        }
        let projectKey = PathTools.canonical(project.rootPath) ?? project.rootPath
        let targetDeliveryID = delivery.id
        let expectedCheckpoint = delivery.checkpoint

        try await Self.taskVerificationLock.withProjectLock(projectKey) {
            // Re-check that delivery wasn't superseded while waiting in queue.
            guard let currentTask = try store.task(taskID),
                  let currentDel = currentTask.currentDelivery,
                  currentDel.id == targetDeliveryID, !currentDel.superseded else {
                if autoTriggered { return }
                throw DomainError(VPErrorCode.taskDeliveryStale, ["task": taskID.rawValue])
            }
            let service = workspace()
            let beforeTree: String? = isGit ? (try? await service.snapshotTree(workspace: workspacePath)) : nil
            let start = ContinuousClock.now
            let terminal = try await terminals.open(
                threadID: threadID.rawValue,
                cwd: workspacePath,
                shell: nil,
                action: VPProjectAction.with {
                    $0.id = "verify"
                    $0.name = "verify"
                    $0.command = info.command
                    $0.digest = info.digest
                },
                rows: 30,
                cols: 120,
                environment: environment.current,
                appVersion: appVersion,
                observer: observer
            )
            var exitCode: Int32 = -1
            let deadline = ContinuousClock.now.advanced(by: .seconds(600))
            while ContinuousClock.now < deadline {
                if Task.isCancelled {
                    try? await terminals.close(terminalID: terminal.terminalID)
                    return
                }
                let list = await terminals.list(threadID: threadID.rawValue)
                guard let session = list.first(where: { $0.terminalID == terminal.terminalID }) else { break }
                if !session.running {
                    exitCode = session.exitCode
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let elapsed = start.duration(to: .now)
            let durationMs = Int64(elapsed.components.seconds) * 1000 + Int64(elapsed.components.attoseconds / 1_000_000_000_000_000)
            let afterTree: String? = isGit ? (try? await service.snapshotTree(workspace: workspacePath)) : nil
            let workspaceMutated = isGit && beforeTree != nil && afterTree != nil && beforeTree != afterTree
            let result = TaskHostVerification(
                actionID: "verify",
                commandName: "verify",
                commandDigest: info.digest,
                exitCode: exitCode,
                durationMs: max(0, durationMs),
                checkpoint: expectedCheckpoint,
                ranAt: Date(),
                invalidated: workspaceMutated
            )
            _ = try await processor.submit(
                .task(.recordVerification(taskID: taskID, deliveryID: targetDeliveryID, result: result)),
                origin: autoTriggered ? .system : .local
            )
        }

        let detail = try await loadTaskDetail(taskID)
        return VPTaskVerifyResponse.with {
            $0.task = detail
            $0.requiresTrust = false
            $0.commandName = "verify"
            $0.commandText = info.command
            $0.commandDigest = info.digest
        }
    }
}
