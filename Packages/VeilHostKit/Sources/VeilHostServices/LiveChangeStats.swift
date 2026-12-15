import Foundation
import VeilEngine
import VeilWorkspace

/// Refreshes `thread.changeStats` for active Git threads without touching `.git/index`
/// or `.git/objects`, and tracks per-session attributed paths on shared (`.main`)
/// checkouts across `fileChange` items and mutating command/tool execution windows.
actor LiveChangeStatsTracker {
    private let processor: CommandProcessor
    private let workspace: @Sendable () -> WorkspaceService
    private let debounce: Duration
    private let minInterval: Duration
    private let pollInterval: Duration

    private var inFlight: Set<ThreadID> = []
    private var pending: Set<ThreadID> = []
    private var scheduled: [ThreadID: Task<Void, Never>] = [:]
    private var lastRun: [ThreadID: ContinuousClock.Instant] = [:]
    private var pollTask: Task<Void, Never>?
    private var pollGeneration: UInt64 = 0

    // Shared-checkout (`.main`) attribution state.
    private var baselines: [ThreadID: [String: FileFingerprint]] = [:]
    private var lastBaselineAt: [ThreadID: ContinuousClock.Instant] = [:]
    private var activeMutatingItems: [ThreadID: Set<ItemID>] = [:]
    private var pendingAttributionTurns: [ThreadID: TurnID] = [:]

    init(
        processor: CommandProcessor,
        workspace: @escaping @Sendable () -> WorkspaceService,
        debounce: Duration,
        minInterval: Duration,
        pollInterval: Duration
    ) {
        self.processor = processor
        self.workspace = workspace
        self.debounce = debounce
        self.minInterval = minInterval
        self.pollInterval = pollInterval
    }

    func seedBaseline(threadID: ThreadID, workspacePath: String) async {
        let isMainGit = await processor.read { state in
            guard let thread = state.threads[threadID],
                  thread.workspaceMode == .main,
                  case .ready(_, _, true) = thread.workspace else { return false }
            return true
        }
        guard isMainGit else { return }
        activeMutatingItems[threadID] = nil
        pendingAttributionTurns[threadID] = nil
        if let fp = try? await workspace().worktreeFingerprints(workspace: workspacePath) {
            baselines[threadID] = fp
            lastBaselineAt[threadID] = .now
        }
    }

    func flushAttribution(threadID: ThreadID, turnID: TurnID) async {
        let mainPath = await processor.read { state -> String? in
            guard let thread = state.threads[threadID],
                  thread.workspaceMode == .main,
                  case let .ready(path, _, true) = thread.workspace else { return nil }
            return path
        }
        if let mainPath,
           activeMutatingItems[threadID]?.isEmpty == false || pendingAttributionTurns[threadID] == turnID {
            await attributeWindowDelta(threadID: threadID, turnID: turnID, workspacePath: mainPath)
        }
        activeMutatingItems[threadID] = nil
        pendingAttributionTurns[threadID] = nil
        baselines[threadID] = nil
        lastBaselineAt[threadID] = nil
    }

    func run() async {
        let sub = processor.bus.subscribe()
        await ensurePolling()
        await withTaskCancellationHandler {
            for await notification in sub.stream {
                if Task.isCancelled { break }
                let mutatingThreadsInBatch: Set<ThreadID> = Set(notification.events.compactMap { event in
                    guard case let .item(record) = event.payload else { return nil }
                    switch record.kind {
                    case .command where CommandMutationClassifier.mayMutateWorkspace(record.command?.command ?? ""):
                        return record.threadID
                    case .toolCall where CommandMutationClassifier.toolMayMutateWorkspace(
                        server: record.toolCall?.server,
                        tool: record.toolCall?.tool ?? ""
                    ):
                        return record.threadID
                    default:
                        return nil
                    }
                })
                for event in notification.events {
                    switch event.payload {
                    case let .item(record):
                        await handleItem(record, deferBaselineRefresh: mutatingThreadsInBatch.contains(record.threadID))
                    case let .thread(record):
                        if record.activeTurnID != nil, record.settlingTurnID == nil {
                            await ensurePolling()
                            if record.baseCheckpoint != nil {
                                schedule(record.id)
                            }
                        } else {
                            clearPending(record.id)
                            if record.activeTurnID == nil, record.settlingTurnID == nil {
                                activeMutatingItems[record.id] = nil
                                pendingAttributionTurns[record.id] = nil
                                baselines[record.id] = nil
                                lastBaselineAt[record.id] = nil
                            }
                        }
                    default:
                        break
                    }
                }
            }
        } onCancel: {
            processor.bus.unsubscribe(sub.id)
        }
        processor.bus.unsubscribe(sub.id)
        cancelAll()
    }

    private func handleItem(_ record: ItemRecord, deferBaselineRefresh: Bool) async {
        let info = await processor.read { state -> (isMainGit: Bool, path: String, turnID: TurnID?)? in
            guard let thread = state.threads[record.threadID],
                  case let .ready(path, _, true) = thread.workspace else { return nil }
            return (thread.workspaceMode == .main, path, record.turnID ?? thread.activeTurnID)
        }
        guard let info else { return }

        if !info.isMainGit {
            if (record.kind == .fileChange || record.kind == .command || record.kind == .toolCall),
               record.status != .inProgress {
                schedule(record.threadID)
            }
            return
        }

        switch record.kind {
        case .fileChange:
            guard record.status != .inProgress else { return }
            if !deferBaselineRefresh, activeMutatingItems[record.threadID]?.isEmpty != false {
                await refreshBaseline(threadID: record.threadID, workspacePath: info.path, through: record.updatedAt)
            }
            schedule(record.threadID)

        case .command:
            let mutating = CommandMutationClassifier.mayMutateWorkspace(record.command?.command ?? "")
            await handleExecutableItem(
                record,
                mutating: mutating,
                workspacePath: info.path,
                turnID: info.turnID,
                deferBaselineRefresh: deferBaselineRefresh
            )

        case .toolCall:
            let mutating = CommandMutationClassifier.toolMayMutateWorkspace(
                server: record.toolCall?.server,
                tool: record.toolCall?.tool ?? ""
            )
            await handleExecutableItem(
                record,
                mutating: mutating,
                workspacePath: info.path,
                turnID: info.turnID,
                deferBaselineRefresh: deferBaselineRefresh
            )

        case .reasoning, .assistantMessage:
            guard !deferBaselineRefresh,
                  record.status != .inProgress,
                  activeMutatingItems[record.threadID]?.isEmpty != false else { return }
            let stale = lastBaselineAt[record.threadID].map { ContinuousClock.now - $0 >= .milliseconds(300) } ?? true
            if stale {
                await refreshBaseline(threadID: record.threadID, workspacePath: info.path, through: record.updatedAt)
            }

        default:
            break
        }
    }

    private func handleExecutableItem(
        _ record: ItemRecord,
        mutating: Bool,
        workspacePath: String,
        turnID: TurnID?,
        deferBaselineRefresh: Bool
    ) async {
        if mutating {
            if record.status == .inProgress {
                if !deferBaselineRefresh, baselines[record.threadID] == nil {
                    await refreshBaseline(threadID: record.threadID, workspacePath: workspacePath)
                }
                activeMutatingItems[record.threadID, default: []].insert(record.id)
                if let turnID {
                    pendingAttributionTurns[record.threadID] = turnID
                }
            } else {
                activeMutatingItems[record.threadID]?.remove(record.id)
                if let turnID {
                    await attributeWindowDelta(threadID: record.threadID, turnID: turnID, workspacePath: workspacePath)
                }
                schedule(record.threadID)
            }
        } else if !deferBaselineRefresh, record.status != .inProgress, activeMutatingItems[record.threadID]?.isEmpty != false {
            await refreshBaseline(threadID: record.threadID, workspacePath: workspacePath, through: record.updatedAt)
        }
    }

    /// A read-only command may finish before the next command writes a file,
    /// yet its asynchronous git scan may observe both. Never absorb that later
    /// write into the read-only baseline, including replacements of tracked files.
    static func baseline(_ scan: [String: FileFingerprint], previous: [String: FileFingerprint],
                         through cutoff: Date) -> [String: FileFingerprint] {
        var result = scan
        let seconds = cutoff.timeIntervalSince1970
        for (path, fingerprint) in scan {
            let modified = Double(fingerprint.mtimeSec) + Double(fingerprint.mtimeNsec) / 1_000_000_000
            if modified > seconds { result[path] = previous[path] }
        }
        return result
    }

    private func refreshBaseline(threadID: ThreadID, workspacePath: String, through cutoff: Date? = nil) async {
        if let fp = try? await workspace().worktreeFingerprints(workspace: workspacePath) {
            if let cutoff, let previous = baselines[threadID] {
                baselines[threadID] = Self.baseline(fp, previous: previous, through: cutoff)
            } else {
                baselines[threadID] = fp
            }
            lastBaselineAt[threadID] = .now
        }
    }

    private func attributeWindowDelta(threadID: ThreadID, turnID: TurnID, workspacePath: String) async {
        pendingAttributionTurns[threadID] = nil
        let stillActive = await processor.read { state in
            guard let thread = state.threads[threadID] else { return false }
            return thread.activeTurnID == turnID || thread.settlingTurnID == turnID
        }
        guard stillActive else { return }
        guard let after = try? await workspace().worktreeFingerprints(workspace: workspacePath) else { return }
        guard let before = baselines[threadID] else {
            baselines[threadID] = after
            lastBaselineAt[threadID] = .now
            return
        }
        baselines[threadID] = after
        lastBaselineAt[threadID] = .now

        var changed: Set<String> = []
        for (path, fp) in after where before[path] != fp {
            changed.insert(path)
        }
        for path in before.keys where after[path] == nil {
            changed.insert(path)
        }
        guard !changed.isEmpty else { return }

        let canonicalTarget = PathTools.canonical(workspacePath) ?? workspacePath
        let otherClaimed = await processor.read { state -> Set<String> in
            var claimed: Set<String> = []
            for other in state.threads.values where other.id != threadID {
                guard let peerTurnID = other.activeTurnID ?? other.settlingTurnID,
                      case let .ready(otherPath, _, true) = other.workspace else { continue }
                let canonicalOther = PathTools.canonical(otherPath) ?? otherPath
                guard canonicalOther == canonicalTarget else { continue }
                if let turnPaths = state.turns[peerTurnID]?.attributedPaths {
                    claimed.formUnion(turnPaths)
                }
                for item in state.items.values
                where item.threadID == other.id && item.turnID == peerTurnID && item.kind == .fileChange && item.status != .declined {
                    for change in item.fileChanges ?? [] {
                        if let rel = WorkspacePathNormalizer.relativePath(change.path, workspace: otherPath) {
                            claimed.insert(rel)
                        }
                        if let movedFrom = change.movedFrom,
                           let rel = WorkspacePathNormalizer.relativePath(movedFrom, workspace: otherPath) {
                            claimed.insert(rel)
                        }
                    }
                }
            }
            return claimed
        }

        let attributed = changed.subtracting(otherClaimed).sorted()
        guard !attributed.isEmpty else { return }
        _ = try? await processor.submit(
            .attributeChangedPaths(threadID: threadID, turnID: turnID, paths: attributed),
            origin: .system
        )
    }

    private func ensurePolling() async {
        guard pollTask == nil else { return }
        let hasActiveGitThread = await processor.read { state in
            state.threads.values.contains { thread in
                thread.activeTurnID != nil
                    && thread.settlingTurnID == nil
                    && thread.baseCheckpoint != nil
                    && {
                        if case .ready(_, _, true) = thread.workspace { return true }
                        return false
                    }()
            }
        }
        guard hasActiveGitThread, pollTask == nil else { return }
        pollGeneration &+= 1
        let generation = pollGeneration
        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { break }
                guard let self else { break }
                let shouldContinue = await self.pollOnce(generation: generation)
                if !shouldContinue { break }
            }
        }
    }

    private func pollOnce(generation: UInt64) async -> Bool {
        let active = await processor.read { state in
            state.threads.values.compactMap { thread -> ThreadID? in
                guard thread.activeTurnID != nil,
                      thread.settlingTurnID == nil,
                      thread.baseCheckpoint != nil,
                      case .ready(_, _, true) = thread.workspace else { return nil }
                return thread.id
            }
        }
        guard !active.isEmpty else {
            if pollGeneration == generation {
                pollTask = nil
            }
            return false
        }
        for threadID in active {
            schedule(threadID)
        }
        return true
    }

    private func schedule(_ threadID: ThreadID) {
        if inFlight.contains(threadID) {
            pending.insert(threadID)
            return
        }
        guard scheduled[threadID] == nil else { return }
        var delay = debounce
        if let prev = lastRun[threadID] {
            let throttle = (prev + minInterval) - ContinuousClock.now
            if throttle > delay {
                delay = throttle
            }
        }
        scheduled[threadID] = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            await self?.execute(threadID)
        }
    }

    private func execute(_ threadID: ThreadID) async {
        scheduled.removeValue(forKey: threadID)
        guard !inFlight.contains(threadID) else {
            pending.insert(threadID)
            return
        }
        inFlight.insert(threadID)
        let snapshot = await processor.read { state -> (turnID: TurnID, path: String, base: String, paths: [String]?)? in
            guard let thread = state.threads[threadID],
                  let turnID = thread.activeTurnID,
                  thread.settlingTurnID == nil,
                  case let .ready(path, _, true) = thread.workspace,
                  let base = thread.baseCheckpoint else { return nil }
            let paths: [String]? = thread.workspaceMode == .main ? (thread.attributedPaths ?? []) : nil
            return (turnID, path, base, paths)
        }
        guard let snapshot else {
            inFlight.remove(threadID)
            pending.remove(threadID)
            return
        }
        let diff = try? await workspace().liveDiffStats(workspace: snapshot.path, from: snapshot.base, paths: snapshot.paths)
        lastRun[threadID] = .now
        inFlight.remove(threadID)
        if let diff, !Task.isCancelled {
            _ = try? await processor.submit(
                .updateLiveChangeStats(
                    threadID: threadID,
                    turnID: snapshot.turnID,
                    stats: ChangeStats(files: diff.files, additions: diff.additions, deletions: diff.deletions)
                ),
                origin: .system
            )
        }
        if pending.remove(threadID) != nil, !Task.isCancelled {
            schedule(threadID)
        }
    }

    private func clearPending(_ threadID: ThreadID) {
        scheduled.removeValue(forKey: threadID)?.cancel()
        pending.remove(threadID)
    }

    private func cancelAll() {
        pollTask?.cancel()
        pollTask = nil
        for task in scheduled.values {
            task.cancel()
        }
        scheduled.removeAll()
        pending.removeAll()
    }
}
