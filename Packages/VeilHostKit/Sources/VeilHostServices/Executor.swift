import CryptoKit
import Darwin
import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilWorkspace

/// Performs outbox effects; results return to the processor as commands.
struct HostEffectExecutor: EffectExecutor {
    let sessions: SessionManager
    let workspace: @Sendable () async -> WorkspaceService
    /// Builds what an agent switch carries (§8.3).
    let handoffs: HandoffReader
    /// Builds what an `@thread` reference carries (THR-04).
    let threadRefs: ThreadRefReader?
    /// Reads a prompt summary for post-turn commit provenance notes.
    let promptSummary: @Sendable (ItemID) -> String?
    /// Current login-shell environment for trusted worktree setup scripts.
    let environment: @Sendable () -> [String: String]
    /// Verifies that a project's `worktree.setupScript` digest was explicitly trusted by the user.
    let isTrustedSetupScript: @Sendable (String, String) -> Bool
    let observer: (any ProcessObserver)?
    let onTurnBaseline: @Sendable (ThreadID, String) async -> Void
    let resolveAttributedPaths: @Sendable (ThreadID, TurnID) async -> (thread: [String]?, turn: [String]?)
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "effects")

    init(sessions: SessionManager, workspace: @escaping @Sendable () async -> WorkspaceService, handoffs: HandoffReader,
         threadRefs: ThreadRefReader? = nil, promptSummary: @escaping @Sendable (ItemID) -> String? = { _ in nil },
         environment: @escaping @Sendable () -> [String: String] = { [:] },
         isTrustedSetupScript: @escaping @Sendable (String, String) -> Bool = { _, _ in false },
         observer: (any ProcessObserver)? = nil,
         onTurnBaseline: @escaping @Sendable (ThreadID, String) async -> Void = { _, _ in },
         resolveAttributedPaths: @escaping @Sendable (ThreadID, TurnID) async -> (thread: [String]?, turn: [String]?) = { _, _ in (nil, nil) }) {
        self.sessions = sessions
        self.workspace = workspace
        self.handoffs = handoffs
        self.threadRefs = threadRefs
        self.promptSummary = promptSummary
        self.environment = environment
        self.isTrustedSetupScript = isTrustedSetupScript
        self.observer = observer
        self.onTurnBaseline = onTurnBaseline
        self.resolveAttributedPaths = resolveAttributedPaths
    }

    func execute(_ entry: OutboxEntry) async -> Command {
        switch entry.effect {
        case let .prepareWorkspace(effect):
            return await prepare(effect)
        case let .captureCheckpoint(effect):
            return await checkpoint(effect)
        case let .preserveWorktreeRecovery(effect):
            return await preserveRecovery(effect)
        case let .startTurn(effect):
            return await startTurn(effect)
        case let .steerTurn(sessionID, _, input):
            return await sessions.steer(sessionID: sessionID, input: expanded(input))
        case let .interruptTurn(threadID, sessionID, turnID):
            return await sessions.interrupt(threadID: threadID, sessionID: sessionID, turnID: turnID)
        case let .deliverDecision(sessionID, _, nativeRequestID, kind, decision):
            return await sessions.deliver(sessionID: sessionID, nativeRequestID: nativeRequestID, kind: kind, decision: decision)
        case let .setRuntimeMode(sessionID, runtimeMode):
            return await sessions.setRuntimeMode(sessionID: sessionID, runtimeMode: runtimeMode)
        case let .closeSession(sessionID):
            return await sessions.close(sessionID: sessionID)
        }
    }

    /// Referenced threads become a brief block ahead of the message that
    /// carries them (THR-04): the input keeps its item id, so the agent still
    /// attributes the user message correctly. Inputs without references pass
    /// through unchanged, and so do all of them when the briefs are unreadable.
    private func expanded(_ input: TurnInput) -> TurnInput {
        guard !input.threadRefs.isEmpty, let threadRefs else { return input }
        do {
            let brief = try threadRefs.briefs(for: input.threadRefs)
            guard !brief.isEmpty else { return input }
            var copy = input
            copy.text = input.text.isEmpty ? brief : brief + "\n\n" + input.text
            return copy
        } catch {
            log.error("thread references unreadable: \(String(describing: error), privacy: .public)")
            return input
        }
    }

    /// If required context cannot be read, keep the gap open and fail before
    /// sending a context-free request to the provider (§8.3).
    private func startTurn(_ effect: StartTurnEffect) async -> Command {
        var effect = effect
        effect.input = effect.input.map(expanded)
        guard let spec = effect.handoff else { return await sessions.startTurn(effect).command }
        let material: Handoff.Material
        do { material = try handoffs.material(for: effect, spec) } catch {
            log.error("handoff for \(effect.turnID.rawValue, privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
            return .turnStartFailed(turnID: effect.turnID, error: DomainError(VPErrorCode.turnStartFailed, ["step": "handoff"]),
                                    sessionIsLive: await sessions.isLive(effect.sessionID))
        }
        let handoff = Handoff.compose(material)
        var turn = effect
        turn.input.insert(TurnInput(itemID: spec.itemID, text: handoff.text, handoffFrom: spec.fromDriver), at: 0)
        let (result, outcome) = await sessions.startTurn(turn)
        guard outcome == .delivered, case .effectCompleted = result else { return result }
        return .handoffDelivered(itemID: spec.itemID, manifest: handoff.manifest, text: handoff.text)
    }

    private func prepare(_ effect: PrepareWorkspaceEffect) async -> Command {
        guard let path = effect.path else {
            return .workspacePrepared(threadID: effect.threadID, result: .failure(DomainError(VPErrorCode.workspaceWorktreeFailed, ["reason": "no_path"])))
        }
        let service = await workspace()
        do {
            switch effect.mode {
            case .worktree:
                guard let root = effect.projectRoot, let branch = effect.branch else {
                    throw DomainError(VPErrorCode.workspaceWorktreeFailed, ["reason": "no_project"])
                }
                if FileManager.default.fileExists(atPath: path),
                   await service.currentBranch(workspace: path) == branch {
                    return .workspacePrepared(threadID: effect.threadID, result: .success(PreparedWorkspace(path: path, branch: branch, isGit: true, baseCheckpoint: nil)))
                }
                try await service.createWorktree(projectRoot: root, path: path, branch: branch)
                if let script = ProjectConfig.load(projectRoot: root)?.worktree?.setupScript?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !script.isEmpty {
                    let digest = SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
                    if isTrustedSetupScript(root, digest) {
                        do {
                            let obs = observer
                            let owner = effect.threadID.rawValue
                            let onStart: (@Sendable (ProcessStamp) -> Void)? = obs.map { o in
                                { @Sendable stamp in o.started(stamp, kind: "worktree.setup", owner: owner) }
                            }
                            let onExit: (@Sendable (ProcessStamp) -> Void)? = obs.map { o in
                                { @Sendable stamp in o.exited(stamp) }
                            }
                            _ = try await service.runWorktreeSetupScript(
                                projectRoot: root, worktreePath: path, environment: environment(),
                                onStart: onStart,
                                onExit: onExit
                            )
                        } catch {
                            let recoveryLabel = "setup-failed-\(effect.threadID.rawValue)"
                            _ = try? await service.removeWorktree(projectRoot: root, path: path, recoveryLabel: recoveryLabel, forceIfDirty: true, deleteBranch: true)
                            throw error
                        }
                    } else {
                        log.warning("skipping untrusted worktree.setupScript in \(root, privacy: .public)")
                    }
                }
                return .workspacePrepared(threadID: effect.threadID, result: .success(PreparedWorkspace(path: path, branch: branch, isGit: true, baseCheckpoint: nil)))
            case .scratch, .main:
                try service.createScratch(path: path)
                return .workspacePrepared(threadID: effect.threadID, result: .success(PreparedWorkspace(path: path, branch: nil, isGit: false, baseCheckpoint: nil)))
            }
        } catch let error as DomainError {
            return .workspacePrepared(threadID: effect.threadID, result: .failure(error))
        } catch let error as GitError {
            return .workspacePrepared(threadID: effect.threadID, result: .failure(DomainError(VPErrorCode.workspaceWorktreeFailed, ["step": error.step])))
        } catch {
            return .workspacePrepared(threadID: effect.threadID, result: .failure(DomainError(VPErrorCode.workspaceWorktreeFailed)))
        }
    }

    private func preserveRecovery(_ effect: PreserveWorktreeRecoveryEffect) async -> Command {
        guard FileManager.default.fileExists(atPath: effect.workspacePath) else {
            return .worktreeRecoveryPreserved(threadID: effect.threadID, ref: nil)
        }
        let service = await workspace()
        do {
            guard try await service.hasUncommittedChanges(workspace: effect.workspacePath) else {
                return .worktreeRecoveryPreserved(threadID: effect.threadID, ref: nil)
            }
            let snapshot = try await service.preserveRecoverySnapshot(workspace: effect.workspacePath, label: effect.ref)
            return .worktreeRecoveryPreserved(threadID: effect.threadID, ref: snapshot.ref)
        } catch {
            log.error("recovery snapshot \(effect.ref, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return .worktreeRecoveryPreserved(threadID: effect.threadID, ref: nil)
        }
    }

    private func checkpoint(_ effect: CaptureCheckpointEffect) async -> Command {
        let service = await workspace()
        let head = await service.currentHead(workspace: effect.workspacePath)
        do {
            if effect.phase == .before {
                await onTurnBaseline(effect.threadID, effect.workspacePath)
            }
            let commit = try await service.captureCheckpoint(workspace: effect.workspacePath, ref: effect.ref, parent: effect.parent)
            if effect.phase == .after, let head, head != effect.headBefore, let driver = effect.driver {
                let commits = (try? await service.newCommits(workspace: effect.workspacePath, from: effect.headBefore, to: head)) ?? []
                if !commits.isEmpty {
                    let provenance = CommitProvenance(threadID: effect.threadID.rawValue, turnID: effect.turnID.rawValue,
                                                      driver: driver, model: effect.model,
                                                      prompt: effect.promptItemID.flatMap(promptSummary), recordedAt: Date())
                    _ = try? await service.recordProvenance(provenance, for: commits, in: effect.workspacePath)
                }
            }
            let scoped: (thread: [String]?, turn: [String]?) = effect.phase == .after
                ? await resolveAttributedPaths(effect.threadID, effect.turnID)
                : (nil, nil)
            func stats(from base: String?, paths: [String]?) async -> ChangeStats? {
                guard let base else { return nil }
                if base == commit || paths?.isEmpty == true { return ChangeStats() }
                guard let diff = try? await service.diffStats(workspace: effect.workspacePath, from: base, to: commit, paths: paths)
                else { return nil }
                return ChangeStats(files: diff.files, additions: diff.additions, deletions: diff.deletions)
            }
            // WS-01's detective layer: "HEAD" is what a detached head reports.
            let branch = await service.currentBranch(workspace: effect.workspacePath)
            return .checkpointCaptured(threadID: effect.threadID, turnID: effect.turnID, phase: effect.phase, ref: commit,
                                       stats: await stats(from: effect.statsBase, paths: scoped.thread),
                                       turnStats: await stats(from: effect.turnBase, paths: scoped.turn),
                                       branch: branch, head: head)
        } catch {
            log.error("checkpoint \(effect.ref, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            // A missing checkpoint must not wedge the thread: report it as settled.
            return .checkpointCaptured(threadID: effect.threadID, turnID: effect.turnID, phase: effect.phase, ref: nil, stats: nil, head: head)
        }
    }
}

/// Persists every child process the host starts (pid + start time) so a
/// restarted host cleans up exactly those (§6.6), and tracks live child
/// processes in memory so host-spawned subprocesses cannot access the local socket.
final class ProcessLedger: ProcessObserver, Sendable {
    let store: EngineStore
    let bootID: String
    private let active = OSAllocatedUnfairLock(initialState: Set<ProcessStamp>())

    init(store: EngineStore, bootID: String) {
        self.store = store
        self.bootID = bootID
    }

    func started(_ stamp: ProcessStamp, kind: String, owner: String) {
        _ = active.withLock { $0.insert(stamp) }
        try? store.recordProcess(.init(pid: stamp.pid, startSeconds: stamp.startSeconds, startMicros: stamp.startMicros), kind: kind, owner: owner,
                                 bootID: bootID)
    }

    func exited(_ stamp: ProcessStamp) {
        _ = active.withLock { $0.remove(stamp) }
        try? store.removeProcess(.init(pid: stamp.pid, startSeconds: stamp.startSeconds, startMicros: stamp.startMicros))
    }

    /// True if `pid` matches a live host-spawned subprocess, shares its process
    /// group, or descends from one.
    func isTrackedSubprocess(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        let stamps = active.withLock { $0 }
        if !stamps.isEmpty {
            var byPGID: [pid_t: [ProcessStamp]] = [:]
            for stamp in stamps { byPGID[stamp.pid, default: []].append(stamp) }
            var current = pid
            var visited: Set<pid_t> = []
            for _ in 0..<64 {
                guard current > 1, visited.insert(current).inserted else { break }
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
                let stamp = ProcessStamp(pid: current, startSeconds: info.pbi_start_tvsec, startMicros: info.pbi_start_tvusec)
                if stamps.contains(stamp) { return true }
                let pgid = pid_t(info.pbi_pgid)
                if let matches = byPGID[pgid], matches.contains(where: { $0.isAlive }) { return true }
                let parent = pid_t(info.pbi_ppid)
                if parent <= 1 || parent == current { break }
                current = parent
            }
        }
        return Self.hasTrackedEnvironmentMarker(pid: pid)
    }

    private static let trackedEnvMarkers = ["VEIL_AGENT_INSTANCE=", "VEIL_THREAD_ID=", "VEIL_MCP_URL=", "VEIL_WAIT_JOB=", "VEIL_SUBPROCESS=1"]

    private static func hasTrackedEnvironmentMarker(pid: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size, size <= 1_048_576 else {
            return false
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return false
        }
        var argc: Int32 = 0
        _ = withUnsafeMutableBytes(of: &argc) { dst in
            buffer.withUnsafeBytes { src in memcpy(dst.baseAddress!, src.baseAddress!, MemoryLayout<Int32>.size) }
        }
        var idx = MemoryLayout<Int32>.size
        // Skip exec_path and trailing NUL padding.
        while idx < size && buffer[idx] != 0 { idx += 1 }
        while idx < size && buffer[idx] == 0 { idx += 1 }
        // Skip argc argument strings.
        var skipped = 0
        while skipped < max(0, argc) && idx < size {
            while idx < size && buffer[idx] != 0 { idx += 1 }
            idx += 1
            skipped += 1
        }
        // Scan null-terminated environment entries.
        while idx < size {
            if buffer[idx] == 0 {
                idx += 1
                continue
            }
            var end = idx
            while end < size && buffer[end] != 0 { end += 1 }
            let entry = String(decoding: buffer[idx..<end], as: UTF8.self)
            if trackedEnvMarkers.contains(where: { entry.hasPrefix($0) }) {
                return true
            }
            idx = end + 1
        }
        return false
    }
}
