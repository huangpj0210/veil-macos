import Foundation
import VeilEngine
import VeilProviders
import VeilSystem

public enum ExecutionWindowKind: String, Codable, Sendable {
    case heavy
    case quiet
}

public struct WindowJobInfo: Sendable, Equatable {
    public var id: String
    public var kind: ExecutionWindowKind
    public var label: String
    public var threadID: String?
    public var startedAt: Date

    public init(id: String, kind: ExecutionWindowKind, label: String, threadID: String?, startedAt: Date) {
        self.id = id
        self.kind = kind
        self.label = label
        self.threadID = threadID
        self.startedAt = startedAt
    }
}

public struct ExecutionWindowSnapshot: Sendable, Equatable {
    public var maxHeavySlots: Int
    public var activeHeavy: [WindowJobInfo]
    public var activeQuiet: WindowJobInfo?
    public var queuedCount: Int
    public var resources: HostResourceSnapshot

    public init(maxHeavySlots: Int, activeHeavy: [WindowJobInfo], activeQuiet: WindowJobInfo?,
                queuedCount: Int, resources: HostResourceSnapshot) {
        self.maxHeavySlots = maxHeavySlots
        self.activeHeavy = activeHeavy
        self.activeQuiet = activeQuiet
        self.queuedCount = queuedCount
        self.resources = resources
    }
}

public struct WindowRunOutcome: Sendable, Equatable {
    public var busy: Bool
    public var exitCode: Int32
    public var durationMillis: Int64
    public var output: String
    public var timedOut: Bool

    public init(busy: Bool, exitCode: Int32, durationMillis: Int64, output: String, timedOut: Bool) {
        self.busy = busy
        self.exitCode = exitCode
        self.durationMillis = durationMillis
        self.output = output
        self.timedOut = timedOut
    }
}

/// Schedules heavy builds/tests and exclusive quiet benchmark windows against
/// shared host compute capacity, clamping heavy jobs to utility QoS.
actor ExecutionWindowCoordinator {
    private struct Waiter {
        let id: String
        let kind: ExecutionWindowKind
        let label: String
        let threadID: String?
        let continuation: CheckedContinuation<Bool, Never>
    }

    let maxHeavySlots: Int
    private let diskPath: String
    private var activeHeavy: [String: WindowJobInfo] = [:]
    private var activeQuiet: WindowJobInfo?
    private var activeProcesses: [String: ChildProcess] = [:]
    private var waiters: [Waiter] = []
    private var stopped = false

    init(maxHeavySlots: Int = max(1, ProcessInfo.processInfo.activeProcessorCount / 4), diskPath: String = "/") {
        self.maxHeavySlots = max(1, maxHeavySlots)
        self.diskPath = diskPath
    }

    var hasActiveJobs: Bool { !activeHeavy.isEmpty || activeQuiet != nil }

    func status() -> ExecutionWindowSnapshot {
        ExecutionWindowSnapshot(
            maxHeavySlots: maxHeavySlots,
            activeHeavy: activeHeavy.values.sorted { $0.startedAt < $1.startedAt },
            activeQuiet: activeQuiet,
            queuedCount: waiters.count,
            resources: HostResourceSampler.sample(diskPath: diskPath)
        )
    }

    private var quietPending: Bool {
        waiters.contains { $0.kind == .quiet }
    }

    private func canAdmit(_ kind: ExecutionWindowKind) -> Bool {
        guard !stopped else { return false }
        switch kind {
        case .heavy:
            return activeQuiet == nil && !quietPending && activeHeavy.count < maxHeavySlots
        case .quiet:
            return activeQuiet == nil && activeHeavy.isEmpty
        }
    }

    private func acquire(kind: ExecutionWindowKind, label: String, threadID: String?, wait: Bool) async -> String? {
        guard !Task.isCancelled else { return nil }
        let id = "win_\(UUID().uuidString.prefix(12))"
        if canAdmit(kind) {
            recordStart(id: id, kind: kind, label: label, threadID: threadID)
            return id
        }
        guard wait, !stopped else { return nil }
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || stopped {
                    continuation.resume(returning: false)
                    return
                }
                waiters.append(Waiter(id: id, kind: kind, label: label, threadID: threadID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
        guard granted else { return nil }
        return id
    }

    private func cancelWaiter(id: String) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
        drainWaiters()
    }

    private func recordStart(id: String, kind: ExecutionWindowKind, label: String, threadID: String?) {
        let info = WindowJobInfo(id: id, kind: kind, label: label, threadID: threadID, startedAt: Date())
        switch kind {
        case .heavy: activeHeavy[id] = info
        case .quiet: activeQuiet = info
        }
    }

    private func release(id: String, kind: ExecutionWindowKind) {
        switch kind {
        case .heavy: activeHeavy.removeValue(forKey: id)
        case .quiet: if activeQuiet?.id == id { activeQuiet = nil }
        }
        drainWaiters()
    }

    private func drainWaiters() {
        while !waiters.isEmpty {
            // Prefer admitting a waiting quiet window once heavy work drains,
            // otherwise admit waiting heavy jobs up to maxHeavySlots.
            if let quietIdx = waiters.firstIndex(where: { $0.kind == .quiet }) {
                if canAdmit(.quiet) {
                    let waiter = waiters.remove(at: quietIdx)
                    recordStart(id: waiter.id, kind: waiter.kind, label: waiter.label, threadID: waiter.threadID)
                    waiter.continuation.resume(returning: true)
                    return
                }
                // Quiet is waiting; hold further heavy admissions until quiet finishes.
                return
            }
            if canAdmit(.heavy), let heavyIdx = waiters.firstIndex(where: { $0.kind == .heavy }) {
                let waiter = waiters.remove(at: heavyIdx)
                recordStart(id: waiter.id, kind: waiter.kind, label: waiter.label, threadID: waiter.threadID)
                waiter.continuation.resume(returning: true)
            } else {
                return
            }
        }
    }

    func run(kind: ExecutionWindowKind, command: String, cwd: String?, environment: [String: String],
             label: String, threadID: String?, wait: Bool = true, maxDuration: Duration = .seconds(600),
             observer: (any ProcessObserver)? = nil) async -> WindowRunOutcome {
        guard let jobID = await acquire(kind: kind, label: label, threadID: threadID, wait: wait) else {
            return WindowRunOutcome(busy: true, exitCode: 75, durationMillis: 0,
                                    output: "execution window busy", timedOut: false)
        }
        defer { release(id: jobID, kind: kind) }

        let start = ContinuousClock.now
        let qos: ProcessQoS = kind == .heavy ? .utility : .normal
        let process: ChildProcess
        var childEnv = environment
        childEnv["VEIL_SUBPROCESS"] = "1"
        do {
            process = try ChildProcess(executable: "/bin/zsh", arguments: ["-c", command], environment: childEnv,
                                       directory: cwd, pipeStdin: false, qos: qos)
        } catch {
            return WindowRunOutcome(busy: false, exitCode: 127, durationMillis: 0,
                                    output: String(describing: error), timedOut: false)
        }
        activeProcesses[jobID] = process
        defer { activeProcesses.removeValue(forKey: jobID) }
        observer?.started(process.stamp, kind: "window.\(kind.rawValue)", owner: threadID ?? "host")
        defer { observer?.exited(process.stamp) }

        let captured = await Self.collectOutput(process: process, timeout: maxDuration)
        let elapsed = start.duration(to: .now)
        let millis = Int64(elapsed.components.seconds) * 1000 + Int64(elapsed.components.attoseconds / 1_000_000_000_000_000)
        return WindowRunOutcome(busy: false, exitCode: captured.exitCode, durationMillis: millis,
                                output: captured.output, timedOut: captured.timedOut)
    }

    func stop() async {
        stopped = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(returning: false)
        }
        let running = Array(activeProcesses.values)
        activeProcesses.removeAll()
        for process in running {
            await process.terminate()
        }
    }

    private static func collectOutput(process: ChildProcess, timeout: Duration, limitBytes: Int = 65_536) async -> (exitCode: Int32, output: String, timedOut: Bool) {
        let outTask = Task {
            var buffer = Data()
            for await chunk in process.stdout {
                if buffer.count < limitBytes {
                    buffer.append(chunk.prefix(limitBytes - buffer.count))
                }
            }
            return buffer
        }
        let errTask = Task {
            var buffer = Data()
            for await chunk in process.stderr {
                if buffer.count < limitBytes {
                    buffer.append(chunk.prefix(limitBytes - buffer.count))
                }
            }
            return buffer
        }
        let fastCode = await process.wait(timeout: timeout)
        let timedOut = (fastCode == nil)
        if timedOut {
            await process.terminate()
        }
        let code: Int32
        if let fastCode { code = fastCode } else { code = await process.wait() }
        let drainDeadline = Task {
            try? await Task.sleep(for: .seconds(2))
            outTask.cancel()
            errTask.cancel()
        }
        let outData = await outTask.value
        let errData = await errTask.value
        drainDeadline.cancel()
        var combined = String(decoding: outData, as: UTF8.self)
        let errText = String(decoding: errData, as: UTF8.self)
        if !errText.isEmpty {
            if !combined.isEmpty && !combined.hasSuffix("\n") { combined += "\n" }
            combined += errText
        }
        return (code, combined, timedOut)
    }
}
