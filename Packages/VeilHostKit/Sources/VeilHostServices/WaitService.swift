import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

public enum WaitJobKind: String, Codable, Sendable {
    case exec, reply, task, board
}

public enum WaitJobState: String, Codable, Sendable {
    case running, completed, failed, timedOut = "timed_out", cancelled
}

public struct WaitJobRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: WaitJobKind
    public var ownerThreadID: String
    public var label: String
    public var state: WaitJobState
    public var command: String?
    public var watchedThreads: [String]
    public var taskID: String?
    public var laneID: String?
    public var doneTarget: Int
    public var createdAt: Date
    public var deadlineAt: Date
    public var wallDeadlineAt: Date
    public var exitCode: Int32?
    public var summary: String?
}

public enum WaitStartResult: Sendable, Equatable {
    case finishedImmediately(exitCode: Int32, output: String)
    case armed(WaitJobRecord)
}

/// Zero-token async wait manager (`veil_wait_*`): runs slow shell commands,
/// reply watchers, or TaskBoard watchers detached while the agent sleeps,
/// waking the owning thread once the condition settles.
actor WaitManager {
    private struct ActiveJob {
        var record: WaitJobRecord
        var task: Task<Void, Never>?
        var process: ChildProcess?
        var progressFile: String?
        var listenerID: UUID?
        var busSubscriptionID: UUID?
    }

    private let processor: CommandProcessor
    private let taskBoard: TaskBoard
    private let observer: any ProcessObserver
    private let armingWindow: Duration
    private let wakeThread: @Sendable (ThreadID, String) async -> Void
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "wait")
    private var jobs: [String: ActiveJob] = [:]
    private var stopped = false

    init(processor: CommandProcessor, taskBoard: TaskBoard, observer: any ProcessObserver,
         armingWindow: Duration = .seconds(8),
         wakeThread: @escaping @Sendable (ThreadID, String) async -> Void) {
        self.processor = processor
        self.taskBoard = taskBoard
        self.observer = observer
        self.armingWindow = armingWindow
        self.wakeThread = wakeThread
    }

    func list(threadID: String? = nil, all: Bool = false) -> [WaitJobRecord] {
        jobs.values.map(\.record)
            .filter { record in
                if !all, record.state != .running { return false }
                if let threadID, !threadID.isEmpty, record.ownerThreadID != threadID { return false }
                return true
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func get(jobID: String) -> WaitJobRecord? {
        jobs[jobID]?.record
    }

    func startExec(threadID: ThreadID, command: String, cwd: String?, environment: [String: String],
                   timeout: Duration = .seconds(1800), wallTimeout: Duration = .seconds(43_200),
                   label: String = "") async throws -> WaitStartResult {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "command"]) }

        let duplicate = jobs.values.contains {
            $0.record.state == .running && $0.record.kind == .exec &&
            $0.record.ownerThreadID == threadID.rawValue && $0.record.command == trimmed
        }
        guard !duplicate else { throw DomainError(VPErrorCode.commandConflict, ["command": trimmed]) }

        let jobID = "wtj_\(UUID().uuidString.prefix(12))"
        let progressPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("veil-wait-\(jobID).progress")
        FileManager.default.createFile(atPath: progressPath, contents: Data())
        var env = environment
        env["VEIL_WAIT_PROGRESS"] = progressPath
        env["VEIL_WAIT_JOB"] = jobID
        env["VEIL_SUBPROCESS"] = "1"

        let process = try ChildProcess(executable: "/bin/zsh", arguments: ["-c", trimmed], environment: env,
                                       directory: cwd, pipeStdin: false, qos: .utility)
        observer.started(process.stamp, kind: "wait.exec", owner: threadID.rawValue)

        let now = Date()
        let timeoutSec = max(1, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        let wallSec = max(timeoutSec, Double(wallTimeout.components.seconds) + Double(wallTimeout.components.attoseconds) / 1e18)
        var record = WaitJobRecord(
            id: jobID, kind: .exec, ownerThreadID: threadID.rawValue,
            label: label.isEmpty ? trimmed : label, state: .running, command: trimmed,
            watchedThreads: [], taskID: nil, laneID: nil, doneTarget: 0,
            createdAt: now, deadlineAt: now.addingTimeInterval(timeoutSec),
            wallDeadlineAt: now.addingTimeInterval(wallSec), exitCode: nil, summary: nil
        )

        let outputBuffer = OSAllocatedUnfairLock(initialState: Data())
        let drainStdout = Task.detached {
            for await chunk in process.stdout {
                outputBuffer.withLock { buf in
                    if buf.count < 65_536 { buf.append(chunk.prefix(65_536 - buf.count)) }
                }
            }
        }
        let drainStderr = Task.detached {
            for await chunk in process.stderr {
                outputBuffer.withLock { buf in
                    if buf.count < 65_536 { buf.append(chunk.prefix(65_536 - buf.count)) }
                }
            }
        }

        // Register before awaiting armingWindow so duplicates and stop() see the running job immediately.
        evictOldTerminalJobsIfNeeded()
        jobs[jobID] = ActiveJob(record: record, task: nil, process: process, progressFile: progressPath, listenerID: nil, busSubscriptionID: nil)

        // Fast-path: if the command settles within armingWindow, return its result immediately.
        let fastResult = await process.wait(timeout: armingWindow)

        if stopped || Task.isCancelled || jobs[jobID]?.record.state != .running {
            await process.terminate()
            _ = await process.wait()
            Self.boundedDrain(drainStdout, drainStderr)
            observer.exited(process.stamp)
            try? FileManager.default.removeItem(atPath: progressPath)
            jobs.removeValue(forKey: jobID)
            throw DomainError(stopped ? VPErrorCode.hostShuttingDown : VPErrorCode.turnInterruptedByUser)
        }

        if let exitCode = fastResult {
            jobs.removeValue(forKey: jobID)
            observer.exited(process.stamp)
            await Self.awaitDrain(drainStdout, drainStderr)
            try? FileManager.default.removeItem(atPath: progressPath)
            let output = String(decoding: outputBuffer.withLock { $0 }, as: UTF8.self)
            record.state = exitCode == 0 ? .completed : .failed
            record.exitCode = exitCode
            record.summary = Self.tailSummary(output)
            return .finishedImmediately(exitCode: exitCode, output: output)
        }

        let monitor = Task { [weak self] in
            _ = await self?.monitorExec(
                jobID: jobID, process: process, progressPath: progressPath,
                timeoutSec: timeoutSec, drainStdout: drainStdout, drainStderr: drainStderr, outputBuffer: outputBuffer
            )
        }
        jobs[jobID]?.task = monitor
        return .armed(record)
    }

    private static func awaitDrain(_ stdout: Task<Void, Never>, _ stderr: Task<Void, Never>) async {
        let deadline = Task {
            try? await Task.sleep(for: .seconds(2))
            stdout.cancel()
            stderr.cancel()
        }
        _ = await stdout.value
        _ = await stderr.value
        deadline.cancel()
    }

    private static func boundedDrain(_ stdout: Task<Void, Never>, _ stderr: Task<Void, Never>) {
        stdout.cancel()
        stderr.cancel()
    }

    private func evictOldTerminalJobsIfNeeded(limit: Int = 500) {
        guard jobs.count >= limit else { return }
        let terminal = jobs.values
            .filter { $0.record.state != .running }
            .sorted { $0.record.createdAt < $1.record.createdAt }
        let excess = jobs.count - limit + 1
        for job in terminal.prefix(excess) {
            jobs.removeValue(forKey: job.record.id)
        }
    }

    private func monitorExec(jobID: String, process: ChildProcess, progressPath: String, timeoutSec: Double,
                             drainStdout: Task<Void, Never>, drainStderr: Task<Void, Never>,
                             outputBuffer: OSAllocatedUnfairLock<Data>) async {
        defer {
            Self.boundedDrain(drainStdout, drainStderr)
            observer.exited(process.stamp)
            try? FileManager.default.removeItem(atPath: progressPath)
        }
        var lastProgressMTime = Self.modificationDate(progressPath)

        while !Task.isCancelled {
            if let code = process.exitStatus {
                await Self.awaitDrain(drainStdout, drainStderr)
                let output = String(decoding: outputBuffer.withLock { $0 }, as: UTF8.self)
                await finishExec(jobID: jobID, exitCode: code, timedOut: false, output: output)
                return
            }
            if let mtime = Self.modificationDate(progressPath), mtime != lastProgressMTime {
                lastProgressMTime = mtime
                extendDeadline(jobID: jobID, bySeconds: timeoutSec)
            }
            let now = Date()
            if let current = jobs[jobID]?.record {
                let effectiveDeadline = min(current.deadlineAt, current.wallDeadlineAt)
                if now >= effectiveDeadline {
                    await process.terminate()
                    _ = await process.wait()
                    await Self.awaitDrain(drainStdout, drainStderr)
                    let output = String(decoding: outputBuffer.withLock { $0 }, as: UTF8.self)
                    await finishExec(jobID: jobID, exitCode: nil, timedOut: true, output: output)
                    return
                }
            } else {
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func finishExec(jobID: String, exitCode: Int32?, timedOut: Bool, output: String) async {
        guard var job = jobs[jobID], job.record.state == .running else { return }
        job.record.exitCode = exitCode
        job.record.summary = Self.tailSummary(output)
        if timedOut {
            job.record.state = .timedOut
        } else if exitCode == 0 {
            job.record.state = .completed
        } else {
            job.record.state = .failed
        }
        job.process = nil
        job.task = nil
        jobs[jobID] = job

        // Exit code 80 means the waiter already read the result; do not wake.
        if !timedOut, exitCode == 80 { return }
        guard let target = ThreadID(validating: job.record.ownerThreadID) else { return }
        let receipt = """
        [veil_wait] job=\(job.record.id) kind=exec label=\(job.record.label) state=\(job.record.state.rawValue) exit=\(exitCode.map(String.init) ?? "timeout")
        \(job.record.summary ?? "")
        """.trimmingCharacters(in: .whitespacesAndNewlines)
        await wakeThread(target, receipt)
    }

    func startReply(threadID: ThreadID, targets: [ThreadID], timeout: Duration = .seconds(1800),
                    wallTimeout: Duration = .seconds(43_200), label: String = "") async throws -> WaitJobRecord {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard !targets.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "targets"]) }
        let jobID = "wtj_\(UUID().uuidString.prefix(12))"
        let now = Date()
        let timeoutSec = max(1, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        let wallSec = max(timeoutSec, Double(wallTimeout.components.seconds) + Double(wallTimeout.components.attoseconds) / 1e18)
        let record = WaitJobRecord(
            id: jobID, kind: .reply, ownerThreadID: threadID.rawValue,
            label: label.isEmpty ? "reply:\(targets.map(\.rawValue).joined(separator: ","))" : label,
            state: .running, command: nil, watchedThreads: targets.map(\.rawValue),
            taskID: nil, laneID: nil, doneTarget: 0, createdAt: now,
            deadlineAt: now.addingTimeInterval(timeoutSec), wallDeadlineAt: now.addingTimeInterval(wallSec),
            exitCode: nil, summary: nil
        )
        let sub = processor.bus.subscribe()
        jobs[jobID] = ActiveJob(record: record, task: nil, process: nil, progressFile: nil, listenerID: nil, busSubscriptionID: sub.id)
        let monitor = Task { [weak self] in
            _ = await self?.monitorReply(jobID: jobID, targets: Set(targets), stream: sub.stream, subID: sub.id, timeoutSec: timeoutSec)
        }
        jobs[jobID]?.task = monitor
        return record
    }

    private func monitorReply(jobID: String, targets: Set<ThreadID>, stream: AsyncStream<CommitNotification>,
                              subID: UUID, timeoutSec: Double) async {
        defer { processor.bus.unsubscribe(subID) }

        // Check immediately if any target is already idle/failed/waiting.
        if let settled = await checkSettledTarget(targets) {
            await completeWatcher(jobID: jobID, state: .completed, summary: settled)
            return
        }

        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                for await notification in stream {
                    var sawProgress = false
                    for event in notification.events {
                        switch event.payload {
                        case let .thread(thread) where targets.contains(thread.id):
                            sawProgress = true
                            if thread.status == .idle || thread.status == .needsReview || thread.status == .failed
                                || thread.status == .limited || thread.status == .interrupted
                                || thread.status == .waitingApproval || thread.status == .waitingAnswer {
                                return "thread=\(thread.id.rawValue) status=\(thread.status.rawValue)"
                            }
                        case let .turn(turn) where targets.contains(turn.threadID):
                            sawProgress = true
                            if turn.status.isTerminal {
                                return "thread=\(turn.threadID.rawValue) turn=\(turn.id.rawValue) status=\(turn.status.rawValue)"
                            }
                        default:
                            break
                        }
                    }
                    if sawProgress {
                        await self.extendDeadline(jobID: jobID, bySeconds: timeoutSec)
                    }
                }
                return nil
            }
            group.addTask {
                while !Task.isCancelled {
                    guard let rec = await self.get(jobID: jobID), rec.state == .running else { return nil }
                    if Date() >= min(rec.deadlineAt, rec.wallDeadlineAt) {
                        return "__TIMEOUT__"
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            if result == "__TIMEOUT__" {
                await self.completeWatcher(jobID: jobID, state: .timedOut, summary: "reply wait timed out")
            } else if let result {
                await self.completeWatcher(jobID: jobID, state: .completed, summary: result)
            }
        }
    }

    private func checkSettledTarget(_ targets: Set<ThreadID>) async -> String? {
        await processor.read { state in
            for id in targets.sorted() {
                guard let thread = state.threads[id] else { continue }
                if thread.activeTurnID == nil && thread.queuedTurnIDs.isEmpty {
                    return "thread=\(id.rawValue) status=\(thread.status.rawValue)"
                }
                if thread.status == .waitingApproval || thread.status == .waitingAnswer || thread.status == .failed {
                    return "thread=\(id.rawValue) status=\(thread.status.rawValue)"
                }
            }
            return nil
        }
    }

    func startTask(threadID: ThreadID, taskID: String, timeout: Duration = .seconds(1800), label: String = "") async throws -> WaitJobRecord {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard let initial = try await taskBoard.get(id: taskID) else {
            throw DomainError("task.not_found", ["task": taskID])
        }
        let jobID = "wtj_\(UUID().uuidString.prefix(12))"
        let now = Date()
        let timeoutSec = max(1, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        let record = WaitJobRecord(
            id: jobID, kind: .task, ownerThreadID: threadID.rawValue,
            label: label.isEmpty ? "task:\(taskID)" : label,
            state: .running, command: nil, watchedThreads: [], taskID: taskID, laneID: nil, doneTarget: 0,
            createdAt: now, deadlineAt: now.addingTimeInterval(timeoutSec), wallDeadlineAt: now.addingTimeInterval(timeoutSec),
            exitCode: nil, summary: nil
        )
        jobs[jobID] = ActiveJob(record: record, task: nil, process: nil, progressFile: nil, listenerID: nil, busSubscriptionID: nil)

        if initial.status == .done || initial.status == .blocked || initial.status == .canceled {
            let summary = "task=\(taskID) status=\(initial.status.rawValue)"
            Task { [weak self] in await self?.completeWatcher(jobID: jobID, state: .completed, summary: summary) }
            return record
        }

        let listenerID = await taskBoard.addListener { [weak self] event in
            guard event.task.id == taskID else { return }
            let claimReleased = event.previousClaimHolder != nil && event.task.claimHolder == nil && !event.task.status.isTerminal
            if event.task.status == .done || event.task.status == .blocked || event.task.status == .canceled || claimReleased {
                let summary = "task=\(taskID) status=\(event.task.status.rawValue) claim=\(event.task.claimHolder ?? "none")"
                await self?.completeWatcher(jobID: jobID, state: .completed, summary: summary)
            }
        }
        guard !stopped, !Task.isCancelled else {
            await taskBoard.removeListener(listenerID)
            throw DomainError(stopped ? VPErrorCode.hostShuttingDown : VPErrorCode.turnInterruptedByUser)
        }
        if jobs[jobID]?.record.state == .completed {
            await taskBoard.removeListener(listenerID)
            return jobs[jobID]?.record ?? record
        }
        guard jobs[jobID]?.record.state == .running else {
            await taskBoard.removeListener(listenerID)
            throw DomainError(VPErrorCode.turnInterruptedByUser)
        }
        jobs[jobID]?.listenerID = listenerID
        if let latest = try? await taskBoard.get(id: taskID) {
            let claimReleased = initial.claimHolder != nil && latest.claimHolder == nil && !latest.status.isTerminal
            if latest.status == .done || latest.status == .blocked || latest.status == .canceled || claimReleased {
                let summary = "task=\(taskID) status=\(latest.status.rawValue) claim=\(latest.claimHolder ?? "none")"
                await completeWatcher(jobID: jobID, state: .completed, summary: summary)
                return jobs[jobID]?.record ?? record
            }
        }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.completeWatcher(jobID: jobID, state: .timedOut, summary: "task wait timed out")
        }
        jobs[jobID]?.task = timer
        return record
    }

    func startBoard(threadID: ThreadID, laneID: String, doneCount: Int = 1, timeout: Duration = .seconds(1800),
                    label: String = "") async throws -> WaitJobRecord {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard try await taskBoard.get(id: laneID) != nil else {
            throw DomainError("task.not_found", ["task": laneID])
        }
        let targetDone = max(1, doneCount)
        let jobID = "wtj_\(UUID().uuidString.prefix(12))"
        let now = Date()
        let timeoutSec = max(1, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        let record = WaitJobRecord(
            id: jobID, kind: .board, ownerThreadID: threadID.rawValue,
            label: label.isEmpty ? "board:\(laneID)" : label,
            state: .running, command: nil, watchedThreads: [], taskID: nil, laneID: laneID, doneTarget: targetDone,
            createdAt: now, deadlineAt: now.addingTimeInterval(timeoutSec), wallDeadlineAt: now.addingTimeInterval(timeoutSec),
            exitCode: nil, summary: nil
        )
        evictOldTerminalJobsIfNeeded()
        jobs[jobID] = ActiveJob(record: record, task: nil, process: nil, progressFile: nil, listenerID: nil, busSubscriptionID: nil)

        let baselineDone = (try? await taskBoard.list(parentID: laneID, includeFinished: true).filter { $0.status == .done }.count) ?? 0
        let listenerID = await taskBoard.addListener { [weak self] event in
            guard event.task.parentID == laneID else { return }
            if event.task.status == .blocked {
                await self?.completeWatcher(jobID: jobID, state: .completed, summary: "lane=\(laneID) blocked=\(event.task.id)")
                return
            }
            if event.task.status == .done {
                let currentDone = (try? await self?.taskBoard.list(parentID: laneID, includeFinished: true).filter { $0.status == .done }.count) ?? 0
                if currentDone - baselineDone >= targetDone {
                    await self?.completeWatcher(jobID: jobID, state: .completed, summary: "lane=\(laneID) newly_done=\(currentDone - baselineDone)")
                }
            }
        }
        guard !stopped, !Task.isCancelled else {
            await taskBoard.removeListener(listenerID)
            throw DomainError(stopped ? VPErrorCode.hostShuttingDown : VPErrorCode.turnInterruptedByUser)
        }
        if jobs[jobID]?.record.state == .completed {
            await taskBoard.removeListener(listenerID)
            return jobs[jobID]?.record ?? record
        }
        guard jobs[jobID]?.record.state == .running else {
            await taskBoard.removeListener(listenerID)
            throw DomainError(VPErrorCode.turnInterruptedByUser)
        }
        jobs[jobID]?.listenerID = listenerID
        if let children = try? await taskBoard.list(parentID: laneID, includeFinished: true) {
            if let blockedChild = children.first(where: { $0.status == .blocked }) {
                await completeWatcher(jobID: jobID, state: .completed, summary: "lane=\(laneID) blocked=\(blockedChild.id)")
                return jobs[jobID]?.record ?? record
            }
            let currentDone = children.filter { $0.status == .done }.count
            if currentDone - baselineDone >= targetDone {
                await completeWatcher(jobID: jobID, state: .completed, summary: "lane=\(laneID) newly_done=\(currentDone - baselineDone)")
                return jobs[jobID]?.record ?? record
            }
        }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.completeWatcher(jobID: jobID, state: .timedOut, summary: "board wait timed out")
        }
        jobs[jobID]?.task = timer
        return record
    }

    private func completeWatcher(jobID: String, state: WaitJobState, summary: String) async {
        guard var job = jobs[jobID], job.record.state == .running else { return }
        job.record.state = state
        job.record.summary = summary
        let task = job.task
        let listenerID = job.listenerID
        let subID = job.busSubscriptionID
        job.task = nil
        job.listenerID = nil
        job.busSubscriptionID = nil
        jobs[jobID] = job

        task?.cancel()
        if let listenerID { await taskBoard.removeListener(listenerID) }
        if let subID { processor.bus.unsubscribe(subID) }

        guard let target = ThreadID(validating: job.record.ownerThreadID) else { return }
        let receipt = "[veil_wait] job=\(job.record.id) kind=\(job.record.kind.rawValue) label=\(job.record.label) state=\(state.rawValue)\n\(summary)"
        await wakeThread(target, receipt)
    }

    func cancel(jobID: String) async -> Bool {
        guard var job = jobs[jobID], job.record.state == .running else { return false }
        job.record.state = .cancelled
        let task = job.task
        let process = job.process
        let listenerID = job.listenerID
        let subID = job.busSubscriptionID
        let progressFile = job.progressFile
        job.task = nil
        job.process = nil
        job.listenerID = nil
        job.busSubscriptionID = nil
        jobs[jobID] = job

        if let listenerID { await taskBoard.removeListener(listenerID) }
        if let subID { processor.bus.unsubscribe(subID) }
        if let process { await process.terminate() }
        task?.cancel()
        if let progressFile { try? FileManager.default.removeItem(atPath: progressFile) }
        return true
    }

    func transfer(jobID: String, to targetThreadID: ThreadID) -> Bool {
        guard var job = jobs[jobID], job.record.state == .running else { return false }
        job.record.ownerThreadID = targetThreadID.rawValue
        jobs[jobID] = job
        return true
    }

    func stop() async {
        stopped = true
        let runningIDs = jobs.values.filter { $0.record.state == .running }.map(\.record.id)
        for id in runningIDs {
            _ = await cancel(jobID: id)
        }
        log.debug("wait manager stopped (\(runningIDs.count) jobs cancelled)")
    }

    private func extendDeadline(jobID: String, bySeconds seconds: Double) {
        guard var job = jobs[jobID], job.record.state == .running else { return }
        job.record.deadlineAt = min(job.record.wallDeadlineAt, Date().addingTimeInterval(seconds))
        jobs[jobID] = job
    }

    private static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    private static func tailSummary(_ text: String, maxChars: Int = 2000) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        return "…" + String(trimmed.suffix(maxChars - 1))
    }
}
