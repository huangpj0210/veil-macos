import Darwin
import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilWorkspace

/// What the executor needs from the team to brief a member's turn (MA-50):
/// the brief, the team state the session was told before, and a way to note
/// what it has now been told. The engine keeps that on the session record,
/// so it survives a restart and is only noted once the turn went out.
struct MemberBriefing: Sendable {
    var brief: @Sendable (StartTurnEffect) async throws -> MemberBrief?
    var heard: @Sendable (SessionID) async -> String?
    var record: @Sendable (SessionID, String) async -> Void
}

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
    let summarize: @Sendable (ThreadID, TurnID) async -> Command
    let generateTitle: @Sendable (ThreadID, TaskID?, String) async -> Command
    let taskDelivered: @Sendable (TaskID, TaskDeliveryID) async -> Command
    let verifyPipeline: @Sendable (ThreadID, ItemID) async -> Command
    let setupWorktree: @Sendable (String, String, ThreadID) async throws -> Void
    let onTurnBaseline: @Sendable (ThreadID, String) async -> Void
    let resolveAttributedPaths: @Sendable (ThreadID, TurnID) async -> (thread: [String]?, turn: [String]?)
    let workspaceAccess: @Sendable (String) async -> WorkspaceAccess
    /// What a team member is told when its turn starts (MA-50).
    let briefing: MemberBriefing?
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "effects")

    init(sessions: SessionManager, workspace: @escaping @Sendable () async -> WorkspaceService, handoffs: HandoffReader,
         threadRefs: ThreadRefReader? = nil, promptSummary: @escaping @Sendable (ItemID) -> String? = { _ in nil },
         briefing: MemberBriefing? = nil,
         summarize: @escaping @Sendable (ThreadID, TurnID) async -> Command = { _, _ in .effectCompleted },
         generateTitle: @escaping @Sendable (ThreadID, TaskID?, String) async -> Command = { _, _, _ in .effectCompleted },
         taskDelivered: @escaping @Sendable (TaskID, TaskDeliveryID) async -> Command = { _, _ in .effectCompleted },
         verifyPipeline: @escaping @Sendable (ThreadID, ItemID) async -> Command = { .pipelineVerified($0, $1, nil) },
         setupWorktree: @escaping @Sendable (String, String, ThreadID) async throws -> Void,
         onTurnBaseline: @escaping @Sendable (ThreadID, String) async -> Void = { _, _ in },
         resolveAttributedPaths: @escaping @Sendable (ThreadID, TurnID) async -> (thread: [String]?, turn: [String]?) = { _, _ in (nil, nil) },
         workspaceAccess: @escaping @Sendable (String) async -> WorkspaceAccess = { await WorkspaceAccess.check($0) }) {
        self.sessions = sessions
        self.workspace = workspace
        self.workspaceAccess = workspaceAccess
        self.handoffs = handoffs
        self.threadRefs = threadRefs
        self.promptSummary = promptSummary
        self.briefing = briefing
        self.summarize = summarize
        self.generateTitle = generateTitle
        self.taskDelivered = taskDelivered
        self.verifyPipeline = verifyPipeline
        self.setupWorktree = setupWorktree
        self.onTurnBaseline = onTurnBaseline
        self.resolveAttributedPaths = resolveAttributedPaths
    }

    func execute(_ entry: OutboxEntry) async -> Command {
        switch entry.effect {
        case let .summarize(id, turn): return await summarize(id, turn)
        case let .generateTitle(threadID, taskID, prompt): return await generateTitle(threadID, taskID, prompt)
        case let .taskDelivered(taskID, deliveryID): return await taskDelivered(taskID, deliveryID)
        case let .verifyPipeline(id, attempt):
            return await verifyPipeline(id, attempt)
        case let .prepareWorkspace(effect):
            return await prepare(effect)
        case let .captureCheckpoint(effect):
            return await checkpoint(effect)
        case let .preserveWorktreeRecovery(effect):
            return await preserveRecovery(effect)
        case let .startTurn(effect):
            return await startTurn(effect)
        case let .steerTurn(sessionID, _, input):
            return await sessions.steer(sessionID: sessionID, input: await expanded(input, in: nil))
        case let .interruptTurn(threadID, sessionID, turnID):
            return await sessions.interrupt(threadID: threadID, sessionID: sessionID, turnID: turnID)
        case let .deliverDecision(sessionID, requestID, nativeRequestID, kind, decision):
            return await sessions.deliver(sessionID: sessionID, requestID: requestID, nativeRequestID: nativeRequestID,
                                          kind: kind, decision: decision)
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
    /// `thread` is the thread of the message, when the host sent it there.
    private func expanded(_ input: TurnInput, in thread: ThreadID?) async -> TurnInput {
        guard !input.threadRefs.isEmpty, let threadRefs else { return input }
        do {
            let brief = try await threadRefs.briefs(for: input.threadRefs, from: thread)
            guard !brief.isEmpty else { return input }
            var copy = input
            copy.text = input.text.isEmpty ? brief : brief + "\n\n" + input.text
            return copy
        } catch {
            log.error("thread references unreadable: \(String(describing: error), privacy: .public)")
            return input
        }
    }

    /// A turn whose stored session could not be resumed goes back to the
    /// engine with the input the engine issued, not with what was sent: the
    /// thread briefs and the handoff block are built again when it restarts.
    private func startTurn(_ effect: StartTurnEffect) async -> Command {
        let (result, outcome) = await send(effect)
        guard outcome == .resumeRefused, case let .turnStartFailed(turnID, error, sessionIsLive, _) = result else { return result }
        return .turnStartFailed(turnID: turnID, error: error, sessionIsLive: sessionIsLive, restartInput: effect.input)
    }

    /// If required context cannot be read, keep the gap open and fail before
    /// sending a context-free request to the provider (§8.3).
    private func send(_ effect: StartTurnEffect) async -> (Command, SessionManager.StartTurnOutcome) {
        guard await sessions.isTurnActive(effect.turnID) else { return (.effectCompleted, .skippedInactive) }
        var effect = effect
        if let failure = await workspaceAccess(effect.workspacePath).failure(path: effect.workspacePath) {
            return (.workspaceAccessFailed(threadID: effect.threadID, turnID: effect.turnID, error: failure), .skippedInactive)
        }
        let briefed = await applyMemberBrief(&effect)
        if let failure = briefed.failure {
            return (failure, .skippedInactive)
        }
        var inputs: [TurnInput] = []
        for input in effect.input { inputs.append(await expanded(input, in: effect.threadID)) }
        effect.input = inputs
        guard let spec = effect.handoff else {
            let (result, outcome) = await sessions.startTurn(effect)
            await note(briefed.told, on: effect.sessionID, outcome)
            return (result, outcome)
        }
        let material: Handoff.Material
        do { material = try await handoffs.material(for: effect, spec) } catch {
            log.error("handoff for \(effect.turnID.rawValue, privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
            return (.turnStartFailed(turnID: effect.turnID, error: DomainError(VPErrorCode.turnStartFailed, ["step": "handoff"]),
                                     sessionIsLive: await sessions.isLive(effect.sessionID)), .skippedInactive)
        }
        let handoff = Handoff.compose(material)
        var turn = effect
        turn.input.insert(TurnInput(itemID: spec.itemID, text: handoff.text, handoffFrom: spec.fromDriver), at: 0)
        let (result, outcome) = await sessions.startTurn(turn)
        await note(briefed.told, on: effect.sessionID, outcome)
        guard outcome == .delivered, case .effectCompleted = result else { return (result, outcome) }
        return (.handoffDelivered(itemID: spec.itemID, manifest: handoff.manifest, text: handoff.text), outcome)
    }

    /// The session now knows the team as it was told on this turn (MA-50).
    private func note(_ digest: String?, on session: SessionID, _ outcome: SessionManager.StartTurnOutcome) async {
        guard let digest, outcome == .delivered, let briefing else { return }
        await briefing.record(session, digest)
    }

    /// A team member is told who it is and who else is in the chat when its
    /// turn starts (MA-50). The handbook goes with the session's instructions.
    /// What changed since the session last heard (a member joined, a note was
    /// written) goes ahead of the message, because most agents only take
    /// instructions when a session opens. Returns the command that ends the
    /// turn when the member cannot be briefed, and the team state the session
    /// will know once the turn goes out.
    private func applyMemberBrief(_ effect: inout StartTurnEffect) async -> (failure: Command?, told: String?) {
        guard let member = effect.member, let briefing else { return (nil, nil) }
        let brief: MemberBrief?
        do {
            brief = try await briefing.brief(effect)
        } catch let error as DomainError {
            return (.turnStartFailed(turnID: effect.turnID, error: error, sessionIsLive: await sessions.isLive(effect.sessionID)), nil)
        } catch {
            log.error("brief for member \(member.id, privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
            return (.turnStartFailed(turnID: effect.turnID, error: DomainError(VPErrorCode.turnStartFailed, ["step": "team"]),
                                     sessionIsLive: await sessions.isLive(effect.sessionID)), nil)
        }
        guard let brief else {
            // The member left the team while its turn was waiting.
            return (.turnStartFailed(turnID: effect.turnID, error: DomainError(VPErrorCode.teamMemberNotFound, ["member": member.id]),
                                     sessionIsLive: await sessions.isLive(effect.sessionID)), nil)
        }
        effect.systemInstructions = [effect.systemInstructions, brief.instructions].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        // A task or an answer has no team state to follow.
        guard let update = brief.update else { return (nil, nil) }
        // A session this turn opens hears the team with its instructions.
        if effect.resumeNativeSessionID == nil, await !sessions.isLive(effect.sessionID) { return (nil, brief.digest) }
        guard await briefing.heard(effect.sessionID) != brief.digest else { return (nil, nil) }
        // A slash command or a compaction must reach the agent exactly as written
        // (MA-51); the change is told with the next message instead.
        guard effect.acceptsBackground else { return (nil, nil) }
        effect.input = effect.input.map { input in
            // Background blocks (a handoff) keep their place; the update leads the message itself.
            guard input.handoffFrom == nil else { return input }
            var copy = input
            copy.text = update + "\n\n" + input.text
            return copy
        }
        return (nil, brief.digest)
    }

    private func prepare(_ effect: PrepareWorkspaceEffect) async -> Command {
        guard let path = effect.path else {
            return .workspacePrepared(threadID: effect.threadID, result: .failure(DomainError(VPErrorCode.workspaceWorktreeFailed, ["reason": "no_path"])))
        }
        let service = await workspace()
        do {
            if effect.mode == .worktree, let source = effect.parentPath ?? effect.projectRoot,
               let failure = await workspaceAccess(source).failure(path: source) { throw failure }
            switch effect.mode {
            case .worktree:
                guard let root = effect.projectRoot, let branch = effect.branch else {
                    throw DomainError(VPErrorCode.workspaceWorktreeFailed, ["reason": "no_project"])
                }
                if let parent = effect.parentPath {
                    let checkpoint = try await service.createDelegatedWorktree(parent: parent, path: path, branch: branch,
                                                                               thread: effect.threadID.rawValue)
                    return .workspacePrepared(threadID: effect.threadID, result: .success(PreparedWorkspace(
                        path: path, branch: branch, isGit: true, baseCheckpoint: checkpoint)))
                }
                if let head = effect.restoreHead {
                    let parent = (path as NSString).deletingLastPathComponent
                    guard let target = effect.canonicalPath, let directory = PathTools.canonical(parent),
                          (directory as NSString).appendingPathComponent((path as NSString).lastPathComponent) == target
                    else { throw DomainError(VPErrorCode.workspaceFileConflict) }
                    guard try await service.restoreWorktree(root: root, path: target, branch: branch, head: head) else {
                        return .workspacePrepared(threadID: effect.threadID, result: .success(PreparedWorkspace(
                            path: path, branch: branch, isGit: true, baseCheckpoint: nil)))
                    }
                } else {
                    if FileManager.default.fileExists(atPath: path),
                       await service.currentBranch(workspace: path) == branch {
                        return .workspacePrepared(threadID: effect.threadID, result: .success(PreparedWorkspace(
                            path: path, branch: branch, isGit: true, baseCheckpoint: nil)))
                    }
                    try await service.createWorktree(projectRoot: root, path: path, branch: branch, baseBranch: effect.baseBranch)
                }
                do {
                    try await setupWorktree(root, path, effect.threadID)
                } catch {
                    let recoveryLabel = "setup-failed-\(effect.threadID.rawValue)"
                    _ = try? await service.removeWorktree(projectRoot: root, path: path, recoveryLabel: recoveryLabel,
                                                          forceIfDirty: true, deleteBranch: true)
                    throw error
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
        if let failure = await workspaceAccess(effect.workspacePath).failure(path: effect.workspacePath) {
            if effect.phase == .before {
                return .workspaceAccessFailed(threadID: effect.threadID, turnID: effect.turnID, error: failure)
            }
            return .workspaceCheckpointFailed(threadID: effect.threadID, turnID: effect.turnID, error: failure)
        }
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
            func overview(from base: String?, paths: [String]?) async -> (stats: ChangeStats, paths: [String])? {
                guard let base else { return nil }
                if base == commit || paths?.isEmpty == true { return (ChangeStats(), []) }
                guard let diff = try? await service.diffOverview(workspace: effect.workspacePath, from: base, to: commit, paths: paths)
                else { return nil }
                return (ChangeStats(files: diff.stats.files, additions: diff.stats.additions, deletions: diff.stats.deletions), diff.paths)
            }
            let thread = await overview(from: effect.statsBase, paths: scoped.thread)
            let turn = await overview(from: effect.turnBase, paths: scoped.turn)
            // WS-01's detective layer: "HEAD" is what a detached head reports.
            let branch = await service.currentBranch(workspace: effect.workspacePath)
            return .checkpointCaptured(threadID: effect.threadID, turnID: effect.turnID, phase: effect.phase, ref: commit,
                                       stats: thread?.stats, turnStats: turn?.stats,
                                       branch: branch, head: head, changedPaths: thread?.paths)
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
    private let active = OSAllocatedUnfairLock(initialState: [ProcessStamp: String]())

    init(store: EngineStore, bootID: String) {
        self.store = store
        self.bootID = bootID
    }

    func started(_ stamp: ProcessStamp, kind: String, owner: String) {
        active.withLock { $0[stamp] = owner }
        try? store.recordProcess(.init(pid: stamp.pid, startSeconds: stamp.startSeconds, startMicros: stamp.startMicros), kind: kind, owner: owner,
                                 bootID: bootID)
    }

    func exited(_ stamp: ProcessStamp) {
        _ = active.withLock { $0.removeValue(forKey: stamp) }
        try? store.removeProcess(.init(pid: stamp.pid, startSeconds: stamp.startSeconds, startMicros: stamp.startMicros))
    }

    func roots(ownedBy owners: Set<String>) -> Set<ProcessStamp> {
        active.withLock { entries in Set(entries.compactMap { owners.contains($0.value) ? $0.key : nil }) }
    }

    /// True if `pid` matches a live host-spawned subprocess, shares its process
    /// group, or descends from one.
    func isTrackedSubprocess(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        let stamps = active.withLock { Set($0.keys) }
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
