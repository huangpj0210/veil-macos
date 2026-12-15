import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Executable and parsed semantic version verified by the standard CLI probe.
struct VerifiedCLI: Sendable {
    var path: String
    var version: SemanticVersion
}

/// Outcome of the common CLI readiness prefix (`probeStandardCLI`).
enum StandardCLIProbe: Sendable {
    case ready(VerifiedCLI)
    case failed(ProbeResult)
}

public extension DriverDescriptor {
    /// Resolves the CLI binary from an explicit override or `PATH` plus the
    /// driver's declared default install directories.
    func locateExecutable(override: String?, environment: [String: String]) -> String? {
        if let override, !override.isEmpty { return override }
        guard let executable else { return nil }
        return ExecutableLocator.find(executable, path: environment["PATH"], extraDirectories: defaultDirectories)
    }
}

extension ProviderDriver {
    /// Resolves the CLI binary from an explicit override or `PATH` plus the
    /// driver's declared default install directories.
    func locateExecutable(override: String?, environment: [String: String]) -> String? {
        descriptor.locateExecutable(override: override, environment: environment)
    }

    /// Standard CLI readiness prefix shared by CLI-backed drivers: locate binary,
    /// run `--version`, enforce isolation, and check `minimumVersion`.
    func probeStandardCLI(_ context: ProbeContext, capabilities: Capabilities,
                          environment: [String: String]? = nil) async -> StandardCLIProbe {
        let env = environment ?? context.environment
        guard let path = locateExecutable(override: context.executablePath, environment: env) else {
            return .failed(ProbeResult(state: .notInstalled, capabilities: capabilities))
        }
        guard let output = try? await CommandRunner.run(path, descriptor.versionArguments, environment: env, timeout: .seconds(20)),
              output.succeeded, let version = SemanticVersion(output.stdout)
        else {
            return .failed(ProbeResult(state: .error, executablePath: path, capabilities: capabilities,
                                       error: DomainError("provider.probe_failed", ["driver": kind, "step": "version"])))
        }
        if let blocked = AgentIsolation.rejected(context, driver: kind, version: version, path: path, isolation: descriptor.isolation) {
            return .failed(blocked)
        }
        if let minimum = descriptor.minimumVersion, version < minimum {
            let setup = DomainError.Recovery.runSetup(instance: context.instanceID, driver: kind)
            return .failed(ProbeResult(state: .versionTooLow, version: version.description, executablePath: path, capabilities: capabilities,
                                       error: DomainError(VPErrorCode.providerVersionTooLow, ["driver": kind, "minimum": minimum.description],
                                                          recovery: [setup])))
        }
        return .ready(VerifiedCLI(path: path, version: version))
    }
}

/// Long-lived app-server process managed per `(instance, binary stamp, environment revision, workspace)`.
protocol PooledServer: AnyObject, Sendable {
    var isClosed: Bool { get }
    func scheduleIdleShutdownIfEmpty()
    func shutdownNow() async
}

/// Shared pool for app-server style providers (`codex`, `zcode`).
actor AppServerPool<Server: PooledServer> {
    private struct Key: Hashable {
        var instance: InstanceID
        var stamp: String
        var revision: UInt64
        var workspace: String
    }

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Server, any Error>
    }

    private var servers: [Key: Server] = [:]
    private var inFlight: [Key: InFlightEntry] = [:]
    private var waiterCounts: [UUID: Int] = [:]
    private var closeEpochs: [InstanceID: UInt64] = [:]

    /// Path plus modification time of the resolved binary; changes on in-place updates
    /// so new sessions do not reuse an older app-server binary.
    static func fileStamp(of path: String) -> String {
        let resolved = (path as NSString).resolvingSymlinksInPath
        let modified = (try? FileManager.default.attributesOfItem(atPath: resolved)[.modificationDate] as? Date)?.timeIntervalSince1970
        return "\(resolved)@\(modified.map { String($0) } ?? "?")"
    }

    func releaseIfEmpty(_ server: Server) {
        server.scheduleIdleShutdownIfEmpty()
    }

    func server(instance: InstanceID, stamp: String, revision: UInt64, workspace: String,
                launch: @Sendable @escaping () async throws -> Server) async throws -> Server {
        let key = Key(instance: instance, stamp: stamp, revision: revision, workspace: workspace)
        servers = servers.filter { !$0.value.isClosed }
        let epoch = closeEpochs[instance, default: 0]
        if let existing = servers[key], !existing.isClosed { return existing }
        let entry: InFlightEntry
        if let existing = inFlight[key] {
            waiterCounts[existing.id, default: 0] += 1
            entry = existing
        } else {
            let created = InFlightEntry(id: UUID(), task: Task { try await launch() })
            inFlight[key] = created
            waiterCounts[created.id] = 1
            entry = created
        }
        defer {
            // A failed launch must not become a permanent cache entry. A previous
            // waiter can resume after a replacement launch has already started.
            if inFlight[key]?.id == entry.id { inFlight[key] = nil }
            if let waiters = waiterCounts[entry.id] {
                if waiters <= 1 {
                    waiterCounts[entry.id] = nil
                } else {
                    waiterCounts[entry.id] = waiters - 1
                }
            }
        }
        let server = try await entry.task.value
        guard closeEpochs[instance, default: 0] == epoch, !server.isClosed else {
            await server.shutdownNow()
            throw ProviderFailure(VPErrorCode.providerProcessExited)
        }
        if servers[key] == nil {
            servers[key] = server
        }
        if Task.isCancelled {
            let hasOtherWaiters = (waiterCounts[entry.id] ?? 0) > 1
            if !hasOtherWaiters {
                server.scheduleIdleShutdownIfEmpty()
            }
            throw CancellationError()
        }
        return server
    }

    func activeServers(for instance: InstanceID) -> [Server] {
        servers.compactMap { key, server in
            key.instance == instance && !server.isClosed ? server : nil
        }
    }

    func close(instance: InstanceID) async {
        closeEpochs[instance, default: 0] &+= 1
        for (key, entry) in inFlight where key.instance == instance {
            entry.task.cancel()
            inFlight[key] = nil
        }
        let matching = servers.filter { $0.key.instance == instance }.map(\.value)
        for key in servers.keys where key.instance == instance { servers[key] = nil }
        for server in matching { await server.shutdownNow() }
    }
}

/// Guarantees `ProcessObserver.exited(_:)` is delivered at most once for a spawned process.
final class ProcessExitReporter: Sendable {
    private let observer: (any ProcessObserver)?
    private let stamp: ProcessStamp
    private let reported = OSAllocatedUnfairLock(initialState: false)

    init(observer: (any ProcessObserver)?, stamp: ProcessStamp) {
        self.observer = observer
        self.stamp = stamp
    }

    convenience init?(observer: (any ProcessObserver)?, process: ChildProcess?) {
        guard let process else { return nil }
        self.init(observer: observer, stamp: process.stamp)
    }

    func report() {
        let shouldReport = reported.withLock { didReport -> Bool in
            guard !didReport else { return false }
            didReport = true
            return true
        }
        if shouldReport { observer?.exited(stamp) }
    }
}

/// Bounded stderr tail of a child CLI. Draining keeps the pipe from filling;
/// the tail explains an exit (`ProcessDiagnostics`).
final class StderrTailBuffer: Sendable {
    private let maxBytes: Int
    private let buffer = OSAllocatedUnfairLock(initialState: Data())
    private let drained = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(maxBytes: Int = 16_384) {
        self.maxBytes = maxBytes
    }

    func append(_ chunk: Data) {
        buffer.withLock { tail in
            tail.append(chunk)
            if tail.count > maxBytes { tail = Data(tail.suffix(maxBytes)) }
        }
    }

    func snapshot() -> Data {
        buffer.withLock { $0 }
    }

    @discardableResult
    func drain(_ stream: AsyncStream<Data>) -> Task<Void, Never> {
        let task = Task.detached { [self] in
            for await chunk in stream { append(chunk) }
        }
        drained.withLock { $0 = task }
        return task
    }

    /// The last lines a process writes can still be in the pipe when `wait()`
    /// returns. Give the reader a moment to reach end of file, but never hang
    /// on a grandchild that kept the descriptor open.
    func settle(within limit: Duration = .milliseconds(250)) async {
        guard let task = drained.withLock({ $0 }) else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }
}

/// Runs a short-lived child process with unified spawn error mapping, process
/// ledger tracking, optional stderr draining, and guaranteed termination/exit reporting.
func withManagedProcess<T>(
    executable: String,
    arguments: [String],
    environment: [String: String],
    directory: String?,
    driver: String,
    owner: String,
    observer: (any ProcessObserver)?,
    grace: Duration = .milliseconds(300),
    drainStderr: Bool = true,
    body: (ChildProcess, ProcessExitReporter) async throws -> T
) async throws -> T {
    let process: ChildProcess
    do {
        process = try ChildProcess(executable: executable, arguments: arguments, environment: environment, directory: directory)
    } catch {
        throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "spawn"])
    }
    observer?.started(process.stamp, kind: driver, owner: owner)
    let exitReporter = ProcessExitReporter(observer: observer, stamp: process.stamp)
    let stderrTask = drainStderr ? Task.detached { for await _ in process.stderr {} } : nil
    do {
        let value = try await body(process, exitReporter)
        await process.terminate(grace: grace)
        stderrTask?.cancel()
        exitReporter.report()
        return value
    } catch {
        await process.terminate(grace: grace)
        stderrTask?.cancel()
        exitReporter.report()
        throw error
    }
}

/// Shared session-map and idle-shutdown state machine for pooled app servers.
final class AppServerLifecycle<Session: AnyObject & Sendable>: Sendable {
    private struct State {
        var sessions: [String: Session] = [:]
        var openingCount = 0
        var detachGeneration: UInt64 = 0
        var idleTask: Task<Void, Never>?
        var shuttingDown = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isShuttingDown: Bool { state.withLock(\.shuttingDown) }

    func beginShutdown() {
        let idle = state.withLock { state -> Task<Void, Never>? in
            state.shuttingDown = true
            state.detachGeneration &+= 1
            defer { state.idleTask = nil }
            return state.idleTask
        }
        idle?.cancel()
    }

    func withOpening<T>(_ body: () async throws -> T) async throws -> T {
        let allowed = state.withLock { state -> Bool in
            guard !state.shuttingDown else { return false }
            state.openingCount += 1
            state.detachGeneration &+= 1
            state.idleTask?.cancel()
            state.idleTask = nil
            return true
        }
        guard allowed else {
            throw ProviderFailure(VPErrorCode.providerProcessExited)
        }
        defer {
            state.withLock { $0.openingCount = max(0, $0.openingCount - 1) }
        }
        return try await body()
    }

    func insert(_ session: Session, for id: String) {
        state.withLock { $0.sessions[id] = session }
    }

    func remove(_ id: String) {
        state.withLock { $0.sessions[id] = nil }
    }

    func session(for id: String) -> Session? {
        state.withLock { $0.sessions[id] }
    }

    var allSessions: [Session] {
        state.withLock { Array($0.sessions.values) }
    }

    func cancelIdleShutdown() {
        let idle = state.withLock { state -> Task<Void, Never>? in
            state.detachGeneration &+= 1
            defer { state.idleTask = nil }
            return state.idleTask
        }
        idle?.cancel()
    }

    func scheduleIdleShutdownIfEmpty(process: ChildProcess?, delay: Duration = .seconds(60)) {
        guard let process else { return }
        let generation = state.withLock { state -> UInt64? in
            guard !state.shuttingDown, state.sessions.isEmpty, state.openingCount == 0 else { return nil }
            state.detachGeneration &+= 1
            state.idleTask?.cancel()
            return state.detachGeneration
        }
        guard let generation else { return }
        // Keep the server warm briefly so a quick follow-up turn reuses it.
        let task = Task.detached { [self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let shouldTerminate = state.withLock { state -> Bool in
                guard !state.shuttingDown,
                      state.sessions.isEmpty,
                      state.openingCount == 0,
                      state.detachGeneration == generation else {
                    return false
                }
                state.shuttingDown = true
                return true
            }
            if shouldTerminate { await process.terminate() }
        }
        state.withLock { state in
            if state.detachGeneration == generation {
                state.idleTask = task
            } else {
                task.cancel()
            }
        }
    }
}

/// Strict LF-delimited NDJSON framing and thread-safe traced writes shared by
/// stdio provider connections (`JSONRPCConnection`, `ClaudeConnection`, `PiConnection`).
final class NDJSONChannel: Sendable {
    private static let maxLineBytes = 64 << 20
    private let writer: @Sendable (Data) -> Bool
    private let trace: ProtocolTrace?
    private let writeLock = OSAllocatedUnfairLock()

    init(writer: @escaping @Sendable (Data) -> Bool, trace: ProtocolTrace? = nil) {
        self.writer = writer
        self.trace = trace
    }

    func start(
        input: AsyncStream<Data>,
        stripCR: Bool = false,
        flushTrailingOnEOF: Bool = false,
        onLine: @escaping @Sendable (Data) -> Void,
        onMaxLineExceeded: (@Sendable () -> Void)? = nil,
        onEOF: @escaping @Sendable () -> Void
    ) {
        Task.detached { [self] in
            var buffer = Data()
            var offset = 0
            var exceeded = false
            for await chunk in input {
                if offset == buffer.count {
                    buffer = Data()
                    offset = 0
                }
                buffer.append(chunk)
                guard buffer.count - offset <= Self.maxLineBytes else {
                    exceeded = true
                    onMaxLineExceeded?()
                    break
                }
                while let newline = buffer[offset...].firstIndex(of: 0x0A) {
                    var line = Data(buffer[offset..<newline])
                    if stripCR, line.last == 0x0D { line.removeLast() }
                    offset = newline + 1
                    if !line.isEmpty {
                        trace?.record(direction: "in", line)
                        onLine(line)
                    }
                }
                if offset == buffer.count {
                    buffer = Data()
                    offset = 0
                } else if offset >= 4096 && offset * 2 >= buffer.count {
                    buffer.removeSubrange(buffer.startIndex..<offset)
                    offset = 0
                }
            }
            if !exceeded, flushTrailingOnEOF, offset < buffer.count {
                var trailing = Data(buffer[offset...])
                if stripCR, trailing.last == 0x0D { trailing.removeLast() }
                if !trailing.isEmpty {
                    trace?.record(direction: "in", trailing)
                    onLine(trailing)
                }
            }
            onEOF()
        }
    }

    @discardableResult
    func writeLine(_ data: Data) -> Bool {
        trace?.record(direction: "out", data)
        return writeLock.withLock { writer(data + Data([0x0A])) }
    }
}

/// Concurrent request/reply correlation table with per-request timeouts,
/// task cancellation handling, ordered-reply tracking, and closeAll drain.
final class PendingRequestTable<ID: Hashable & Sendable>: Sendable {
    private struct State {
        var nextSequence: Int64 = 1
        var pending: [ID: CheckedContinuation<JSONValue, any Error>] = [:]
        var ordered: Set<ID> = []
        var closed = false
    }

    private struct TimerState {
        var task: Task<Void, Never>?
        var cancelled = false
    }

    private let makeID: @Sendable (Int64) -> ID
    private let closedError: @Sendable () -> any Error
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(makeID: @escaping @Sendable (Int64) -> ID, closedError: @escaping @Sendable () -> any Error) {
        self.makeID = makeID
        self.closedError = closedError
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    func send(
        timeout: Duration,
        ordered: Bool = false,
        timedOutError: @escaping @Sendable () -> any Error,
        send: @escaping @Sendable (ID) -> Bool
    ) async throws -> JSONValue {
        let id = state.withLock { state -> ID? in
            guard !state.closed else { return nil }
            let seq = state.nextSequence
            state.nextSequence += 1
            return makeID(seq)
        }
        guard let id else { throw closedError() }
        let timerState = OSAllocatedUnfairLock(initialState: TimerState())
        defer {
            let task = timerState.withLock { box -> Task<Void, Never>? in
                box.cancelled = true
                defer { box.task = nil }
                return box.task
            }
            task?.cancel()
            if ordered { _ = state.withLock { $0.ordered.remove(id) } }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let inserted = state.withLock { state -> Bool in
                    guard !state.closed else { return false }
                    state.pending[id] = continuation
                    if ordered { state.ordered.insert(id) }
                    return true
                }
                guard inserted else {
                    continuation.resume(throwing: closedError())
                    return
                }
                if Task.isCancelled {
                    state.withLock { $0.pending.removeValue(forKey: id) }?.resume(throwing: CancellationError())
                    return
                }
                let task = Task {
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    state.withLock { $0.pending.removeValue(forKey: id) }?.resume(throwing: timedOutError())
                }
                let shouldCancelTask = timerState.withLock { box -> Bool in
                    if box.cancelled { return true }
                    box.task = task
                    return false
                }
                if shouldCancelTask { task.cancel() }
                if !send(id) {
                    let existing = timerState.withLock { box -> Task<Void, Never>? in
                        box.cancelled = true
                        defer { box.task = nil }
                        return box.task
                    }
                    existing?.cancel()
                    state.withLock { $0.pending.removeValue(forKey: id) }?.resume(throwing: closedError())
                }
            }
        } onCancel: {
            let task = timerState.withLock { box -> Task<Void, Never>? in
                box.cancelled = true
                defer { box.task = nil }
                return box.task
            }
            task?.cancel()
            state.withLock { $0.pending.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }

    func take(_ id: ID) -> (continuation: CheckedContinuation<JSONValue, any Error>, ordered: Bool)? {
        state.withLock { state -> (CheckedContinuation<JSONValue, any Error>, Bool)? in
            let ordered = state.ordered.remove(id) != nil
            guard let continuation = state.pending.removeValue(forKey: id) else { return nil }
            return (continuation, ordered)
        }
    }

    func resolve(_ id: ID, returning value: JSONValue) {
        take(id)?.continuation.resume(returning: value)
    }

    func fail(_ id: ID, throwing error: any Error) {
        take(id)?.continuation.resume(throwing: error)
    }

    func closeAll() {
        let pending = state.withLock { state -> [CheckedContinuation<JSONValue, any Error>] in
            state.closed = true
            state.ordered.removeAll()
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        let error = closedError()
        pending.forEach { $0.resume(throwing: error) }
    }

    func closePartitioned() -> (immediate: [CheckedContinuation<JSONValue, any Error>], ordered: [CheckedContinuation<JSONValue, any Error>]) {
        state.withLock { state -> ([CheckedContinuation<JSONValue, any Error>], [CheckedContinuation<JSONValue, any Error>]) in
            state.closed = true
            var immediate: [CheckedContinuation<JSONValue, any Error>] = []
            var ordered: [CheckedContinuation<JSONValue, any Error>] = []
            for (id, continuation) in state.pending {
                if state.ordered.contains(id) {
                    ordered.append(continuation)
                } else {
                    immediate.append(continuation)
                }
            }
            state.pending = [:]
            state.ordered.removeAll()
            return (immediate, ordered)
        }
    }
}

enum RateLimitResetParser {
    /// Extracts a reset timestamp from provider error text when present (PRV-09).
    static func parseResetAt(from message: String?, reference: Date = Date()) -> Date? {
        guard let message, !message.isEmpty else { return nil }
        let durationPatterns = [
            #"(?:try again|retry|reset)\s+(?:in|after)\s+(?:(\d+)\s*h(?:ours?)?)?\s*(?:(\d+)\s*m(?:in(?:utes?)?)?)?\s*(?:(\d+)\s*s(?:ec(?:onds?)?)?)?"#,
            #"retry[-_ ]after\s*[:=]\s*(\d+(?:\.\d+)?)"#,
        ]
        if let regex = try? NSRegularExpression(pattern: durationPatterns[0], options: .caseInsensitive),
           let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) {
            func value(_ index: Int) -> TimeInterval {
                let range = match.range(at: index)
                guard range.location != NSNotFound, let swiftRange = Range(range, in: message),
                      let parsed = Double(message[swiftRange]) else { return 0 }
                return parsed
            }
            let total = value(1) * 3600 + value(2) * 60 + value(3)
            if total > 0 { return reference.addingTimeInterval(total) }
        }
        if let regex = try? NSRegularExpression(pattern: durationPatterns[1], options: .caseInsensitive),
           let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) {
            let range = match.range(at: 1)
            if range.location != NSNotFound, let swiftRange = Range(range, in: message),
               let seconds = Double(message[swiftRange]), seconds > 0 {
                return reference.addingTimeInterval(seconds)
            }
        }
        return CodexApprovalAndResetSupport.parseResetAt(fromMessage: message, reference: reference)
    }
}
