import Foundation
import GRDB
import os
import VeilEngine
import VeilProtocol

/// Persistent host-owned scheduled & recurring task service (tables in the host database).
/// Runs inside `veild` independent of UI windows (HOST-01), firing scheduled prompts into
/// their linked conversation threads, auto-pausing on archived threads or pending user
/// requests, and streaming live deltas over `schedule.subscribe`.
actor ScheduledTaskService {
    static let maxActiveTasks = 100

    private let pool: DatabasePool
    let processor: CommandProcessor
    let store: EngineStore
    let clock: @Sendable () -> Date
    private let maxSleepChunk: Duration
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "schedule")

    private var subscribers: [UUID: AsyncStream<VPScheduleUpdate>.Continuation] = [:]
    private var schedulerTask: Task<Void, Never>?
    private var busTask: Task<Void, Never>?
    private var busSubID: UUID?
    private var wakeContinuation: CheckedContinuation<Void, Never>?
    var stopped = false
    /// The assignment a member of a team chat runs under (MA-56); set by the host.
    var memberRole: (@Sendable (String) async throws -> RoleAssignment)?
    /// The rules of a chat were paused because nobody was reading (MA-56).
    var rulesPaused: (@Sendable (ThreadID, Int) async -> Void)?
    /// The chats that have running event rules, and the way to pause those (MA-57).
    var eventRuleChats: (@Sendable () async -> Set<String>)?
    var pauseEventRules: (@Sendable (ThreadID) async -> Int)?
    var lastSweep = Date.distantPast
    /// Tasks currently inside `execute`. The actor re-enters at every dispatch
    /// suspension point, so without this a manual `schedule.run` (or the test
    /// entry point) overlapping the scheduler loop fires the same task twice.
    var inFlight: Set<String> = []

    /// Tables live in the host database (`EngineStore.database`); one file, one writer.
    init(
        database: DatabasePool,
        processor: CommandProcessor,
        store: EngineStore,
        clock: @escaping @Sendable () -> Date = { Date() },
        maxSleepChunk: Duration = .seconds(20)
    ) throws {
        self.processor = processor
        self.store = store
        self.clock = clock
        self.maxSleepChunk = maxSleepChunk
        pool = database
        try Self.migrator.migrate(pool)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("schedules-v1") { db in
            try db.execute(sql: """
                CREATE TABLE scheduled_task (
                    id TEXT PRIMARY KEY,
                    thread_id TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    status INTEGER NOT NULL,
                    next_run_at_ms INTEGER NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE INDEX scheduled_task_due ON scheduled_task(status, next_run_at_ms);
                CREATE INDEX scheduled_task_thread ON scheduled_task(thread_id);
                CREATE INDEX scheduled_task_project ON scheduled_task(project_id);
                """)
        }
        return migrator
    }

    // MARK: - Lifecycle

    func start() {
        guard schedulerTask == nil, !stopped else { return }
        let sub = processor.bus.subscribe()
        busSubID = sub.id
        busTask = Task { [weak self] in
            for await note in sub.stream {
                guard !Task.isCancelled else { break }
                await self?.handleCommittedEvents(note.events)
            }
        }
        schedulerTask = Task { [weak self] in
            await self?.schedulerLoop()
        }
        Task { [weak self] in
            await self?.reconcileInterruptedOutcomes()
        }
    }

    /// Turns in flight when the previous host died are marked interrupted
    /// during boot — possibly before this service subscribed, so the bus may
    /// never deliver them. Without reconciliation the affected tasks keep a
    /// "running" outcome forever, lying to the user about what happened.
    private func reconcileInterruptedOutcomes() async {
        guard let all = try? list(includeCompleted: true) else { return }
        for task in all where task.lastRunOutcome == .running && !task.lastTurnID.isEmpty {
            guard let turnID = TurnID(validating: task.lastTurnID) else { continue }
            guard let turn = await processor.read({ $0.turns[turnID] }), turn.status.isTerminal else { continue }
            await recordTerminalTurn(turn)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        wakeScheduler()
        schedulerTask?.cancel()
        schedulerTask = nil
        busTask?.cancel()
        busTask = nil
        if let busSubID {
            processor.bus.unsubscribe(busSubID)
            self.busSubID = nil
        }
        for continuation in subscribers.values {
            continuation.finish()
        }
        subscribers.removeAll()
    }

    // MARK: - Subscriptions

    func watch() -> AsyncStream<VPScheduleUpdate> {
        let id = UUID()
        let snapshotTasks = (try? list(includeCompleted: true)) ?? []
        return AsyncStream { continuation in
            continuation.yield(.with {
                $0.snapshot = .with { $0.tasks = snapshotTasks }
            })
            if stopped {
                continuation.finish()
                return
            }
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    func broadcast(updated: [VPScheduledTask] = [], removed: [String] = []) {
        guard !updated.isEmpty || !removed.isEmpty, !subscribers.isEmpty else { return }
        let msg = VPScheduleUpdate.with {
            $0.delta = .with {
                $0.tasks = updated
                $0.removedTaskIds = removed
            }
        }
        for continuation in subscribers.values {
            continuation.yield(msg)
        }
    }

    // MARK: - CRUD

    func get(id: String) throws -> VPScheduledTask? {
        try pool.read { db in
            guard let bytes = try Data.fetchOne(db, sql: "SELECT data FROM scheduled_task WHERE id = ?", arguments: [id]) else {
                return nil
            }
            return try VPScheduledTask(serializedBytes: bytes)
        }
    }

    func list(threadID: String? = nil, projectID: String? = nil, includeCompleted: Bool = true) throws -> [VPScheduledTask] {
        try pool.read { db in
            var clauses: [String] = []
            var args: [any DatabaseValueConvertible] = []
            if let threadID, !threadID.isEmpty {
                clauses.append("thread_id = ?")
                args.append(threadID)
            }
            if let projectID, !projectID.isEmpty {
                clauses.append("project_id = ?")
                args.append(projectID)
            }
            if !includeCompleted {
                clauses.append("status != ?")
                args.append(VPScheduledTaskStatus.completed.rawValue)
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Data.fetchAll(
                db,
                sql: "SELECT data FROM scheduled_task \(whereSQL) ORDER BY status ASC, CASE WHEN next_run_at_ms > 0 THEN next_run_at_ms ELSE 9223372036854775807 END ASC, updated_at_ms DESC LIMIT 500",
                arguments: StatementArguments(args)
            )
            return try rows.map { try VPScheduledTask(serializedBytes: $0) }
        }
    }

    private func countActiveTasks(excludingID: String? = nil) throws -> Int {
        try pool.read { db in
            if let excludingID {
                return try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM scheduled_task WHERE status = ? AND id != ?",
                    arguments: [VPScheduledTaskStatus.active.rawValue, excludingID]
                ) ?? 0
            }
            return try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM scheduled_task WHERE status = ?",
                arguments: [VPScheduledTaskStatus.active.rawValue]
            ) ?? 0
        }
    }

    private func fetchDueTasks(nowMs: Int64) throws -> [VPScheduledTask] {
        try pool.read { db in
            let rows = try Data.fetchAll(
                db,
                sql: "SELECT data FROM scheduled_task WHERE status = ? AND next_run_at_ms > 0 AND next_run_at_ms <= ? ORDER BY next_run_at_ms ASC",
                arguments: [VPScheduledTaskStatus.active.rawValue, nowMs]
            )
            return try rows.map { try VPScheduledTask(serializedBytes: $0) }
        }
    }

    private func earliestNextRunMs() throws -> Int64? {
        try pool.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT MIN(next_run_at_ms) FROM scheduled_task WHERE status = ? AND next_run_at_ms > 0",
                arguments: [VPScheduledTaskStatus.active.rawValue]
            )
        }
    }

    func create(_ request: VPScheduleCreateRequest, receipt: AtomicHostReceipt<VPScheduledTask>? = nil) async throws -> VPScheduledTask {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        let trimmedName = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInstructions = request.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "name"]) }
        guard !trimmedInstructions.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "instructions"]) }

        let now = clock()
        let normalizedRule: VPScheduleRule
        do {
            normalizedRule = try ScheduleRecurrence.normalize(request.rule, now: now, requireFutureOnce: !request.paused)
        } catch {
            throw DomainError(VPErrorCode.scheduleInvalidRule, ["reason": String(describing: error)])
        }

        if !request.paused {
            let activeCount = try countActiveTasks()
            guard activeCount < Self.maxActiveTasks else {
                throw DomainError(VPErrorCode.scheduleLimitReached, ["limit": "\(Self.maxActiveTasks)"])
            }
        }

        var resolvedThreadID = ""
        var resolvedProjectID = request.projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedWorkspaceMode = request.workspaceMode
        var resolvedSelection = request.selection
        var resolvedRuntimeMode = request.runtimeMode

        if !request.threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let tid = ThreadID(validating: request.threadID) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
            }
            guard let thread = await processor.read({ $0.threads[tid] }) else {
                throw DomainError(VPErrorCode.threadNotFound, ["thread": request.threadID])
            }
            guard thread.lifecycle != .archived else {
                throw DomainError(VPErrorCode.threadArchived, ["thread": request.threadID])
            }
            resolvedThreadID = tid.rawValue
            if resolvedProjectID.isEmpty, let pid = thread.projectID {
                resolvedProjectID = pid.rawValue
            }
            if resolvedWorkspaceMode == .unspecified {
                resolvedWorkspaceMode = switch thread.workspaceMode {
                case .main: .main
                case .worktree: .worktree
                case .scratch: .scratch
                }
            }
            if resolvedSelection.instanceID.isEmpty {
                resolvedSelection = VPMap.selection(thread.selection)
            }
            if resolvedRuntimeMode == .unspecified {
                resolvedRuntimeMode = VPMap.mode(thread.runtimeMode)
            }
        }

        if !resolvedProjectID.isEmpty {
            guard let pid = ProjectID(validating: resolvedProjectID),
                  await processor.read({ $0.projects[pid] != nil }) else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": resolvedProjectID])
            }
            if resolvedWorkspaceMode == .unspecified || resolvedWorkspaceMode == .scratch {
                resolvedWorkspaceMode = .main
            }
        } else {
            resolvedWorkspaceMode = .scratch
        }

        if !resolvedSelection.instanceID.isEmpty {
            guard let iid = InstanceID(validating: resolvedSelection.instanceID),
                  let inst = await processor.read({ $0.instances[iid] }),
                  inst.state != .unsupported else {
                throw DomainError(VPErrorCode.providerNotFound, ["instance": resolvedSelection.instanceID])
            }
        }

        if resolvedRuntimeMode == .unspecified {
            resolvedRuntimeMode = .autoAcceptEdits
        }

        let status: VPScheduledTaskStatus = request.paused ? .paused : .active
        let nextDate: Date?
        if status == .active {
            guard let next = ScheduleRecurrence.nextOccurrence(for: normalizedRule, after: now, runCount: 0) else {
                throw DomainError(VPErrorCode.scheduleInvalidRule, ["reason": "no_future_occurrence"])
            }
            nextDate = next
        } else {
            nextDate = nil
        }

        let nowMs = VPMap.millis(now)
        let task = VPScheduledTask.with {
            $0.id = TypeID.make("sch")
            $0.name = trimmedName
            $0.instructions = trimmedInstructions
            $0.rule = normalizedRule
            $0.status = status
            $0.pauseReason = request.paused ? .user : .unspecified
            $0.threadID = resolvedThreadID
            $0.projectID = resolvedProjectID
            $0.workspaceMode = resolvedWorkspaceMode
            $0.selection = resolvedSelection
            $0.runtimeMode = resolvedRuntimeMode
            $0.memberID = request.memberID.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.nextRunAtMs = VPMap.millis(nextDate)
            $0.createdAtMs = nowMs
            $0.updatedAtMs = nowMs
        }

        try insert(task, receipt: receipt)
        broadcast(updated: [task])
        wakeScheduler()
        return task
    }

    func update(_ request: VPScheduleUpdateRequest, receipt: AtomicHostReceipt<VPScheduledTask>? = nil) async throws -> VPScheduledTask {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard let initial = try get(id: request.taskID) else {
            throw DomainError(VPErrorCode.scheduleNotFound, ["task": request.taskID])
        }

        // Perform all async host validations BEFORE mutating and persisting,
        // then re-read the row synchronously on this actor so concurrent edits/deletes are never overwritten.
        var validatedThreadID: String?
        if request.hasThreadID {
            let raw = request.threadID.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                validatedThreadID = ""
            } else {
                guard let tid = ThreadID(validating: raw),
                      let thread = await processor.read({ $0.threads[tid] }) else {
                    throw DomainError(VPErrorCode.threadNotFound, ["thread": raw])
                }
                guard thread.lifecycle != .archived else {
                    throw DomainError(VPErrorCode.threadArchived, ["thread": raw])
                }
                validatedThreadID = tid.rawValue
            }
        }
        var validatedProjectID: String?
        if request.hasProjectID {
            let raw = request.projectID.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                validatedProjectID = ""
            } else {
                guard let pid = ProjectID(validating: raw),
                      await processor.read({ $0.projects[pid] != nil }) else {
                    throw DomainError(VPErrorCode.projectNotFound, ["project": raw])
                }
                validatedProjectID = pid.rawValue
            }
        }
        if request.hasSelection, !request.selection.instanceID.isEmpty {
            guard let iid = InstanceID(validating: request.selection.instanceID),
                  let inst = await processor.read({ $0.instances[iid] }),
                  inst.state != .unsupported else {
                throw DomainError(VPErrorCode.providerNotFound, ["instance": request.selection.instanceID])
            }
        }
        let effectiveThreadID = validatedThreadID ?? initial.threadID
        let targetStatus = request.status != .unspecified ? request.status : initial.status
        if targetStatus == .active, !effectiveThreadID.isEmpty, let tid = ThreadID(validating: effectiveThreadID),
           let thread = await processor.read({ $0.threads[tid] }),
           thread.lifecycle == .archived {
            throw DomainError(VPErrorCode.threadArchived, ["thread": effectiveThreadID])
        }

        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard var task = try get(id: request.taskID) else {
            throw DomainError(VPErrorCode.scheduleNotFound, ["task": request.taskID])
        }

        let now = clock()
        if request.hasName {
            let trimmed = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "name"]) }
            task.name = trimmed
        }
        if request.hasInstructions {
            let trimmed = request.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "instructions"]) }
            task.instructions = trimmed
        }
        if let validatedThreadID {
            task.threadID = validatedThreadID
        }
        if let validatedProjectID {
            task.projectID = validatedProjectID
            if validatedProjectID.isEmpty {
                task.workspaceMode = .scratch
            } else if task.workspaceMode == .scratch || task.workspaceMode == .unspecified {
                task.workspaceMode = .main
            }
        }
        if request.workspaceMode != .unspecified {
            task.workspaceMode = task.projectID.isEmpty ? .scratch : request.workspaceMode
        }
        if request.hasSelection {
            task.selection = request.selection
        }
        if request.runtimeMode != .unspecified {
            task.runtimeMode = request.runtimeMode
        }

        let ruleChanged = request.hasRule
        if ruleChanged {
            do {
                let targetActive = (request.status == .active) || (request.status == .unspecified && task.status == .active)
                task.rule = try ScheduleRecurrence.normalize(request.rule, now: now, requireFutureOnce: targetActive)
            } catch {
                throw DomainError(VPErrorCode.scheduleInvalidRule, ["reason": String(describing: error)])
            }
            if task.status == .completed && request.status != .paused && request.status != .completed {
                task.status = .active
                task.runCount = 0
            } else if task.rule.frequency == .once && task.runCount > 0 {
                task.runCount = 0
            }
        }

        if request.status != .unspecified {
            if request.status == .active && task.status != .active {
                let activeCount = try countActiveTasks(excludingID: task.id)
                guard activeCount < Self.maxActiveTasks else {
                    throw DomainError(VPErrorCode.scheduleLimitReached, ["limit": "\(Self.maxActiveTasks)"])
                }
                if task.status == .completed {
                    task.runCount = 0
                }
            }
            task.status = request.status
            task.pauseReason = request.status == .paused ? .user : .unspecified
        }

        switch task.status {
        case .active:
            task.pauseReason = .unspecified
            if let next = ScheduleRecurrence.nextOccurrence(for: task.rule, after: now, runCount: task.runCount) {
                task.nextRunAtMs = VPMap.millis(next)
            } else if task.rule.frequency == .once, task.runCount == 0, task.rule.startAtMs > 0 {
                // A one-shot that never ran must not die here: its fire time
                // passed while paused (by the user, or because the thread was
                // busy/archived at fire time), and reactivating a completed
                // one-shot resets runCount with the same intent. Either way
                // resume means "run it now", not "invalid rule".
                task.nextRunAtMs = VPMap.millis(now)
            } else {
                throw DomainError(VPErrorCode.scheduleInvalidRule, ["reason": "no_future_occurrence"])
            }
        case .paused:
            if task.pauseReason == .unspecified { task.pauseReason = .user }
            task.nextRunAtMs = 0
        case .completed, .unspecified, .UNRECOGNIZED:
            task.pauseReason = .unspecified
            task.nextRunAtMs = 0
        }

        task.updatedAtMs = VPMap.millis(now)
        guard try save(task, receipt: receipt) else {
            throw DomainError(VPErrorCode.scheduleNotFound, ["task": request.taskID])
        }
        broadcast(updated: [task])
        wakeScheduler()
        return task
    }

    func delete(id: String, receipt: AtomicHostReceipt<Void>? = nil) throws {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        let removed = try pool.write { db -> Bool in
            try db.execute(sql: "DELETE FROM scheduled_task WHERE id = ?", arguments: [id])
            let changed = db.changesCount > 0
            if changed { try receipt?.write((), in: db) }
            return changed
        }
        guard removed else {
            throw DomainError(VPErrorCode.scheduleNotFound, ["task": id])
        }
        broadcast(removed: [id])
        wakeScheduler()
    }

    /// Runs a task immediately without altering its active/paused state (unless bounded occurrences finish).
    func runNow(id: String) async throws -> (task: VPScheduledTask, threadID: String, turnID: String) {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard let task = try get(id: id) else {
            throw DomainError(VPErrorCode.scheduleNotFound, ["task": id])
        }
        return try await execute(task: task, manual: true)
    }

    // MARK: - Scheduler Loop & Event Handling

    /// Public entry point for deterministic testing as well as the background timer loop.
    func evaluateDueTasks() async {
        guard !stopped else { return }
        let now = clock()
        let nowMs = VPMap.millis(now)
        let dueTasks = (try? fetchDueTasks(nowMs: nowMs)) ?? []

        for task in dueTasks {
            guard !stopped else { break }
            _ = try? await execute(task: task, manual: false)
        }
    }

    private func schedulerLoop() async {
        while !Task.isCancelled && !stopped {
            await pauseUnattendedRules()
            await evaluateDueTasks()
            guard !Task.isCancelled && !stopped else { break }

            let nextMs = try? earliestNextRunMs()
            let maxChunkMs = Int64(maxSleepChunk.components.seconds) * 1000
                + Int64(maxSleepChunk.components.attoseconds / 1_000_000_000_000_000)
            let chunkCapMs = max(100, maxChunkMs)

            if let nextMs, nextMs > 0 {
                let nowMs = VPMap.millis(clock())
                let waitMs = max(0, nextMs - nowMs)
                if waitMs == 0 {
                    // A task that stays continuously due — its execution neither
                    // advanced the schedule nor paused it, e.g. an in-flight
                    // collision throw escaping execute()'s failure recovery —
                    // must not hot-spin the loop at full CPU. Floor every such
                    // iteration with a short interruptible sleep; wakeScheduler()
                    // still wakes the loop promptly for genuine state changes.
                    // Empirical evidence: orphaned test services spun three cores
                    // at 98% for nearly an hour on exactly this path.
                    await waitForWakeOrTimeout(.milliseconds(250))
                    continue
                }
                let sleepMs = min(waitMs, chunkCapMs)
                await waitForWakeOrTimeout(.milliseconds(sleepMs))
            } else if !(await eventRuleChats?().isEmpty ?? true) {
                let remaining = Self.sweepInterval - clock().timeIntervalSince(lastSweep)
                let sleepMs = remaining <= 0 ? 250 : min(Int64((remaining * 1000).rounded(.up)), chunkCapMs)
                await waitForWakeOrTimeout(.milliseconds(sleepMs))
            } else {
                await waitForWake()
            }
        }
    }

    func wakeScheduler() {
        wakeContinuation?.resume()
        wakeContinuation = nil
    }

    private func waitForWake() async {
        guard !stopped && !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if stopped || Task.isCancelled {
                    continuation.resume()
                    return
                }
                wakeContinuation?.resume()
                wakeContinuation = continuation
            }
        } onCancel: {
            Task { await self.wakeScheduler() }
        }
    }

    private func waitForWakeOrTimeout(_ duration: Duration) async {
        guard !stopped && !Task.isCancelled else { return }
        let sleeper = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await self?.wakeScheduler()
        }
        await waitForWake()
        sleeper.cancel()
    }

    private func handleCommittedEvents(_ events: [StoredEvent]) async {
        for event in events {
            switch event.payload {
            case let .thread(record) where record.lifecycle == .archived:
                await autoPauseForArchivedThread(record.id.rawValue)
            case let .instanceDeleted(id):
                await autoPauseForDeletedInstance(id.rawValue)
            case let .turn(record) where record.status.isTerminal:
                await recordTerminalTurn(record)
            default:
                break
            }
        }
    }

    private func autoPauseForArchivedThread(_ threadID: String) async {
        guard let linked = try? list(threadID: threadID, includeCompleted: false), !linked.isEmpty else { return }
        let nowMs = VPMap.millis(clock())
        var changed: [VPScheduledTask] = []
        for var task in linked where task.status == .active {
            task.status = .paused
            task.pauseReason = .threadArchived
            task.nextRunAtMs = 0
            task.updatedAtMs = nowMs
            if (try? save(task)) == true {
                changed.append(task)
            }
        }
        if !changed.isEmpty {
            broadcast(updated: changed)
            wakeScheduler()
        }
    }

    private func autoPauseForDeletedInstance(_ instanceID: String) async {
        guard let active = try? list(includeCompleted: false) else { return }
        let affected = active.filter {
            $0.status == .active && $0.memberID.isEmpty && $0.selection.instanceID == instanceID
        }
        guard !affected.isEmpty else { return }
        _ = try? pause(affected, reason: .agentUnavailable)
    }

    private func recordTerminalTurn(_ turn: TurnRecord) async {
        guard let all = try? list(threadID: turn.threadID.rawValue, includeCompleted: true) else { return }
        let nowMs = VPMap.millis(clock())
        var changed: [VPScheduledTask] = []
        for var task in all where task.lastTurnID == turn.id.rawValue {
            let outcome: VPScheduleRunOutcome = (turn.status == .completed) ? .succeeded : .failed
            if task.lastRunOutcome != outcome {
                task.lastRunOutcome = outcome
                if let err = turn.error ?? turn.blockedBy {
                    task.lastError = VPMap.error(err)
                } else {
                    task.clearLastError()
                }
                task.updatedAtMs = nowMs
                if (try? save(task)) == true {
                    changed.append(task)
                }
            }
        }
        if !changed.isEmpty {
            broadcast(updated: changed)
        }
    }

    func notifyRemoved(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        broadcast(removed: ids)
        wakeScheduler()
    }

    static func deleteRules(memberID: String, threadID: String? = nil, in db: Database) throws -> [String] {
        let trimmedMember = memberID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMember.isEmpty else { return [] }
        let trimmedThread = threadID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedThread, trimmedThread.isEmpty { return [] }
        guard try db.tableExists("scheduled_task") else { return [] }
        let rows: [Row]
        if let trimmedThread {
            rows = try Row.fetchAll(db, sql: "SELECT id, data FROM scheduled_task WHERE thread_id = ?", arguments: [trimmedThread])
        } else {
            rows = try Row.fetchAll(db, sql: "SELECT id, data FROM scheduled_task")
        }
        var removed: [String] = []
        for row in rows {
            let data: Data = row["data"]
            let task = try VPScheduledTask(serializedBytes: data)
            guard !task.memberID.isEmpty, task.memberID == trimmedMember else { continue }
            let id: String = row["id"]
            try db.execute(sql: "DELETE FROM scheduled_task WHERE id = ?", arguments: [id])
            if db.changesCount > 0 { removed.append(id) }
        }
        return removed
    }

    static func deleteChatRules(threadID: String, in db: Database) throws -> [String] {
        let trimmedThread = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedThread.isEmpty else { return [] }
        guard try db.tableExists("scheduled_task") else { return [] }
        let rows = try Row.fetchAll(db, sql: "SELECT id, data FROM scheduled_task WHERE thread_id = ?", arguments: [trimmedThread])
        var removed: [String] = []
        for row in rows {
            let data: Data = row["data"]
            let task = try VPScheduledTask(serializedBytes: data)
            guard !task.memberID.isEmpty else { continue }
            let id: String = row["id"]
            try db.execute(sql: "DELETE FROM scheduled_task WHERE id = ?", arguments: [id])
            if db.changesCount > 0 { removed.append(id) }
        }
        return removed
    }

    static func write(_ task: VPScheduledTask, into db: Database) throws {
        let data = try task.serializedData()
        try db.execute(
            sql: """
                INSERT INTO scheduled_task (id, thread_id, project_id, status, next_run_at_ms, updated_at_ms, data)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    thread_id = excluded.thread_id,
                    project_id = excluded.project_id,
                    status = excluded.status,
                    next_run_at_ms = excluded.next_run_at_ms,
                    updated_at_ms = excluded.updated_at_ms,
                    data = excluded.data
                """,
            arguments: [
                task.id,
                task.threadID,
                task.projectID,
                task.status.rawValue,
                task.nextRunAtMs,
                task.updatedAtMs,
                data,
            ]
        )
    }

    func insert(_ task: VPScheduledTask, receipt: AtomicHostReceipt<VPScheduledTask>? = nil) throws {
        try pool.write { db in
            try Self.write(task, into: db)
            try receipt?.write(task, in: db)
        }
    }

    @discardableResult
    func save(_ task: VPScheduledTask, receipt: AtomicHostReceipt<VPScheduledTask>? = nil) throws -> Bool {
        let data = try task.serializedData()
        return try pool.write { db in
            try db.execute(
                sql: """
                    UPDATE scheduled_task
                    SET thread_id = ?,
                        project_id = ?,
                        status = ?,
                        next_run_at_ms = ?,
                        updated_at_ms = ?,
                        data = ?
                    WHERE id = ?
                    """,
                arguments: [
                    task.threadID,
                    task.projectID,
                    task.status.rawValue,
                    task.nextRunAtMs,
                    task.updatedAtMs,
                    data,
                    task.id,
                ]
            )
            let updated = db.changesCount > 0
            if updated {
                try receipt?.write(task, in: db)
            }
            return updated
        }
    }
}
