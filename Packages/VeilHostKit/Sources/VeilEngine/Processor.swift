import Foundation
import GRDB
import os

/// Serial command processing (§6.1, §6.3): dedupe by command id, load cold
/// records, run the pure `decide`, commit everything in one transaction, then
/// publish and wake the effect worker. Nothing is published before commit.
public actor CommandProcessor {
    private var state: EngineState
    private let store: EngineStore
    public nonisolated let bus: EventBus
    private let effects: EffectWorker?
    private var commitsSinceEviction = 0
    private let retainedEvents: Int
    private let retainedReceipts: Int
    private let pruneBatchLimit: Int
    private let pruneIntervalCommits: Int

    public init(
        store: EngineStore,
        config: EngineConfig,
        bootID: String,
        effects: EffectWorker?,
        retainedEvents: Int = 50_000,
        retainedReceipts: Int = 10_000,
        pruneBatchLimit: Int = 1_000,
        pruneIntervalCommits: Int = 256
    ) throws {
        let loaded = try store.load(config: config, bootID: bootID)
        self.store = store
        self.retainedEvents = retainedEvents
        self.retainedReceipts = retainedReceipts
        self.pruneBatchLimit = pruneBatchLimit
        self.pruneIntervalCommits = max(1, pruneIntervalCommits)
        state = loaded.state
        bus = EventBus()
        self.effects = effects
        effects?.enqueue(loaded.outbox)
    }

    @discardableResult
    public func submit(_ envelope: CommandEnvelope) throws -> CommandReceipt {
        if let receipt = try store.receipt(for: envelope.id) { return receipt }
        return try commit(envelope) { _, receipt in receipt }
    }

    /// Host-only projection writes share the engine transaction. Always use a
    /// fresh internal envelope; external deduplication uses the host receipt.
    package func submitAtomically<T: Sendable>(_ command: Command, origin: Origin,
        alongside write: @Sendable (Database, CommandReceipt) throws -> T) throws -> T {
        try commit(.init(id: .make(), origin: origin, issuedAt: Date(), command: command), alongside: write)
    }

    private func commit<T>(_ envelope: CommandEnvelope,
                           alongside write: (Database, CommandReceipt) throws -> T) throws -> T {
        let references = envelope.command.references
        try store.hydrate(&state, turns: references.turns, requests: references.requests, items: references.items,
                          tasks: references.tasks, tasksByThread: references.tasksByThread,
                          threadTurnsFrom: references.threadTurnsFrom)
        let decision = try Decider.decide(envelope, state: state)
        let (committed, result) = try store.commit(envelope: envelope, decision: decision, alongside: write)
        state = decision.state
        if !committed.events.isEmpty { bus.publish(CommitNotification(events: committed.events)) }
        effects?.enqueue(decision.outbox)
        commitsSinceEviction += 1
        if commitsSinceEviction >= pruneIntervalCommits {
            commitsSinceEviction = 0
            state.evictCold()
            _ = try? store.pruneBatch(
                keepingLastEvents: retainedEvents,
                keepingLastReceipts: retainedReceipts,
                batchLimit: pruneBatchLimit
            )
        }
        return result
    }

    /// Convenience for host-internal submitters.
    @discardableResult
    public func submit(_ command: Command, origin: Origin = .system, id: CommandID = .make(), completesEffect: EffectID? = nil) throws -> CommandReceipt {
        try submit(CommandEnvelope(id: id, origin: origin, issuedAt: Date(), command: command, completesEffect: completesEffect))
    }

    #if DEBUG
    /// Called only while a development host is arranging an idle upgrade.
    public var canYieldHost: Bool {
        (effects?.pendingCount ?? 0) == 0
            && !state.threads.values.contains { $0.activeTurnID != nil || !$0.queuedTurnIDs.isEmpty || $0.settlingTurnID != nil }
            && !state.requests.values.contains { $0.status == .open }
            && !state.browserPages.values.contains { $0.status == .open }
    }
    #endif

    /// Read access to the resident projections.
    public func read<T: Sendable>(_ body: @Sendable (EngineState) throws -> T) rethrows -> T { try body(state) }
}

/// Fan-out of committed changes. Every subscriber sees every commit in `seq`
/// order; a subscriber that falls behind is dropped from the buffer and must
/// detect the gap (non-contiguous seq) and catch up from the store.
public final class EventBus: Sendable {
    private let subscribers = OSAllocatedUnfairLock<[UUID: AsyncStream<CommitNotification>.Continuation]>(initialState: [:])

    public init() {}

    /// Snapshot readers can recover a missing prefix from the store. Keep
    /// the newest commit so even a final overflow signals the gap.
    public func subscribeForCatchUp(bufferLimit: Int = 2048) -> (id: UUID, stream: AsyncStream<CommitNotification>) {
        subscribe(policy: .bufferingNewest(max(1, bufferLimit)))
    }

    public func subscribe(bufferLimit: Int = 2048) -> (id: UUID, stream: AsyncStream<CommitNotification>) {
        subscribe(policy: .bufferingOldest(bufferLimit))
    }

    private func subscribe(policy: AsyncStream<CommitNotification>.Continuation.BufferingPolicy) -> (id: UUID, stream: AsyncStream<CommitNotification>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream<CommitNotification>.makeStream(bufferingPolicy: policy)
        continuation.onTermination = { [weak self] _ in self?.unsubscribe(id) }
        subscribers.withLock { $0[id] = continuation }
        return (id, stream)
    }

    public func unsubscribe(_ id: UUID) {
        let continuation = subscribers.withLock { $0.removeValue(forKey: id) }
        continuation?.finish()
    }

    func publish(_ notification: CommitNotification) {
        for continuation in subscribers.withLock({ Array($0.values) }) { continuation.yield(notification) }
    }
}

/// Performs one side effect and reports its result as a command. Errors are
/// part of the result (e.g. `.turnStartFailed`); this never throws.
public protocol EffectExecutor: Sendable {
    func execute(_ entry: OutboxEntry) async -> Command
}

/// Runs outbox effects after commit: in order within a lane (one per thread),
/// in parallel across lanes (§6.3). Each result is submitted together with the
/// deletion of its outbox row, so a crash re-runs at most the effect in flight.
public final class EffectWorker: Sendable {
    private struct State {
        var lanes: [String: [OutboxEntry]] = [:]
        var running: Set<String> = []
        var tasks: [String: Task<Void, Never>] = [:]
        var retryTasks: [String: Task<Void, Never>] = [:]
        var known: Set<EffectID> = []
        var pendingResults: [EffectID: Command] = [:]
        var started = false
        var stopped = false
        var executor: (any EffectExecutor)?
        var submit: (@Sendable (CommandEnvelope) async throws -> CommandReceipt)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "effects")

    public init() {}

    /// Starts draining. Entries enqueued before this call wait, which lets the
    /// host run crash recovery before any effect executes.
    public func start(executor: any EffectExecutor, submit: @escaping @Sendable (CommandEnvelope) async throws -> CommandReceipt) {
        let lanes = state.withLock { state -> [String] in
            guard !state.stopped else { return [] }
            state.executor = executor
            state.submit = submit
            state.started = true
            return Array(state.lanes.keys)
        }
        for lane in lanes { kick(lane) }
    }

    public func stop() async {
        let running = state.withLock { state -> [Task<Void, Never>] in
            state.stopped = true
            state.started = false
            let list = Array(state.tasks.values) + Array(state.retryTasks.values)
            state.tasks.removeAll()
            state.retryTasks.removeAll()
            return list
        }
        for task in running { task.cancel() }
        for task in running { await task.value }
    }

    public func enqueue(_ entries: [OutboxEntry]) {
        guard !entries.isEmpty else { return }
        let lanes = state.withLock { state -> Set<String> in
            var touched: Set<String> = []
            for entry in entries where state.known.insert(entry.id).inserted {
                state.lanes[entry.lane, default: []].append(entry)
                touched.insert(entry.lane)
            }
            return touched
        }
        for lane in lanes { kick(lane) }
    }

    public var pendingCount: Int { state.withLock { $0.lanes.values.reduce(0) { $0 + $1.count } } }

    private func kick(_ lane: String) {
        state.withLock { state in
            guard state.started, !state.stopped, !state.running.contains(lane), state.lanes[lane]?.isEmpty == false else { return }
            state.retryTasks.removeValue(forKey: lane)?.cancel()
            state.running.insert(lane)
            state.tasks[lane] = Task.detached { [self] in await drain(lane) }
        }
    }

    private func drain(_ lane: String) async {
        while true {
            let next = state.withLock { state -> (OutboxEntry, Command?, any EffectExecutor, @Sendable (CommandEnvelope) async throws -> CommandReceipt)? in
                if state.stopped || Task.isCancelled {
                    state.running.remove(lane)
                    state.tasks[lane] = nil
                    return nil
                }
                guard let entry = state.lanes[lane]?.first, let executor = state.executor, let submit = state.submit else {
                    state.lanes[lane] = nil
                    state.running.remove(lane)
                    state.tasks[lane] = nil
                    return nil
                }
                return (entry, state.pendingResults[entry.id], executor, submit)
            }
            guard let (entry, cachedCommand, executor, submit) = next else { return }
            let command: Command
            if let cachedCommand {
                command = cachedCommand
            } else {
                command = await executor.execute(entry)
                state.withLock { $0.pendingResults[entry.id] = command }
            }
            var settled = false
            for delay in [Duration.milliseconds(50), .milliseconds(150), .milliseconds(400)] {
                do {
                    _ = try await submit(CommandEnvelope(id: .make(), origin: .system, issuedAt: Date(), command: command, completesEffect: entry.id))
                    settled = true
                    break
                } catch is DomainError {
                    _ = try? await submit(CommandEnvelope(id: .make(), origin: .system, issuedAt: Date(), command: .effectCompleted, completesEffect: entry.id))
                    settled = true
                    break
                } catch {
                    log.error("effect \(entry.id.rawValue, privacy: .public) transient submit error: \(String(describing: error), privacy: .public)")
                    try? await Task.sleep(for: delay)
                    if Task.isCancelled { break }
                }
            }
            if settled {
                state.withLock { state in
                    if state.lanes[lane]?.first?.id == entry.id { state.lanes[lane]?.removeFirst() }
                    state.known.remove(entry.id)
                    state.pendingResults.removeValue(forKey: entry.id)
                }
            } else {
                state.withLock { state in
                    _ = state.running.remove(lane)
                    state.tasks[lane] = nil
                    if !state.stopped {
                        state.retryTasks[lane]?.cancel()
                        state.retryTasks[lane] = Task.detached { [self] in
                            try? await Task.sleep(for: .seconds(2))
                            guard !Task.isCancelled else { return }
                            kick(lane)
                        }
                    }
                }
                return
            }
        }
    }
}
