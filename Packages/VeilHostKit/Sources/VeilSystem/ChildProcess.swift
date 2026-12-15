import Darwin
import Foundation
import os

/// Identity of a process that survives pid reuse: pid plus kernel start time.
public struct ProcessStamp: Codable, Sendable, Hashable {
    public var pid: Int32
    public var startSeconds: UInt64
    public var startMicros: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicros: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicros = startMicros
    }

    /// Reads the start time of a live process; nil if it does not exist.
    public static func current(pid: Int32) -> ProcessStamp? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessStamp(pid: pid, startSeconds: info.pbi_start_tvsec, startMicros: info.pbi_start_tvusec)
    }

    /// True when the same process (not a recycled pid) is still alive.
    public var isAlive: Bool { Self.current(pid: pid) == self }
}

public struct SpawnError: Error, Sendable, Equatable, CustomStringConvertible {
    public var executable: String
    public var code: Int32
    public var description: String { "spawn \(executable): \(String(cString: strerror(code)))" }
}

public enum ProcessQoS: String, Codable, Sendable {
    case normal
    case utility
    case background
}

/// A child process in its own process group, with piped stdio and no
/// inherited descriptors (§7.9). Termination escalates: close stdin, SIGTERM
/// to the group, SIGKILL to the group.
public final class ChildProcess: Sendable {
    public let executable: String
    public let arguments: [String]
    public let stamp: ProcessStamp
    public var pid: Int32 { stamp.pid }

    /// Raw stdout chunks. The stream finishes at EOF, or shortly after the child exits
    /// when a surviving descendant keeps the inherited pipe open.
    public let stdout: AsyncStream<Data>
    /// Raw stderr chunks. The stream finishes at EOF, or shortly after the child exits
    /// when a surviving descendant keeps the inherited pipe open.
    public let stderr: AsyncStream<Data>

    /// Thread-safe non-blocking pipe writer: `close()` never races `write()` onto a recycled descriptor.
    private final class StdinPipe: @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<(fd: Int32?, closed: Bool)>

        init(fd: Int32) {
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            state = OSAllocatedUnfairLock(initialState: (fd: fd, closed: false))
        }

        deinit {
            close()
        }

        func write(_ data: Data, timeout: TimeInterval = 10.0) -> Bool {
            if data.isEmpty {
                return state.withLock { !$0.closed && $0.fd != nil }
            }
            let deadline = CFAbsoluteTimeGetCurrent() + timeout
            return data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var offset = 0
                let total = raw.count
                while offset < total {
                    if Task.isCancelled || CFAbsoluteTimeGetCurrent() >= deadline { return false }
                    enum Step { case wrote(Int), retryImmediate, waitAndRetry, failed }
                    let address = Int(bitPattern: base.advanced(by: offset))
                    let remaining = total - offset
                    let step = state.withLock { state -> Step in
                        guard !state.closed, let fd = state.fd, let ptr = UnsafeRawPointer(bitPattern: address) else { return .failed }
                        let n = Darwin.write(fd, ptr, remaining)
                        if n > 0 { return .wrote(n) }
                        if n == 0 { return .failed }
                        if errno == EINTR { return .retryImmediate }
                        if errno == EAGAIN || errno == EWOULDBLOCK { return .waitAndRetry }
                        return .failed
                    }
                    switch step {
                    case let .wrote(n):
                        offset += n
                    case .retryImmediate:
                        continue
                    case .waitAndRetry:
                        usleep(2000)
                    case .failed:
                        return false
                    }
                }
                return true
            }
        }

        func close() {
            let oldFD = state.withLock { state -> Int32? in
                guard !state.closed else { return nil }
                state.closed = true
                let current = state.fd
                state.fd = nil
                return current
            }
            if let oldFD { Darwin.close(oldFD) }
        }
    }

    private let stdinPipe: StdinPipe?
    private let exit: OSAllocatedUnfairLock<ExitState>
    private let exitSource: DispatchSourceProcess

    private struct ExitState {
        var status: Int32?
        var reaped = false
        var survivors: [ProcessStamp] = []
        var waiters: [CheckedContinuation<Int32, Never>] = []
    }

    public init(executable: String, arguments: [String], environment: [String: String], directory: String?, pipeStdin: Bool = true,
                qos: ProcessQoS = .normal) throws {
        self.executable = executable
        self.arguments = arguments

        var inPipe: [Int32] = [-1, -1], outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1]
        func closePair(_ fds: [Int32]) {
            for fd in fds where fd >= 0 { Darwin.close(fd) }
        }
        guard pipe(&outPipe) == 0 else {
            throw SpawnError(executable: executable, code: errno)
        }
        guard pipe(&errPipe) == 0 else {
            let code = errno
            closePair(outPipe)
            throw SpawnError(executable: executable, code: code)
        }
        if pipeStdin, pipe(&inPipe) != 0 {
            let code = errno
            closePair(outPipe)
            closePair(errPipe)
            throw SpawnError(executable: executable, code: code)
        }
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(errPipe[0], F_SETFD, FD_CLOEXEC)
        if pipeStdin { _ = fcntl(inPipe[1], F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if pipeStdin {
            posix_spawn_file_actions_adddup2(&actions, inPipe[0], STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        var noMask = sigset_t()
        sigemptyset(&noMask)
        posix_spawnattr_setsigmask(&attributes, &noMask)
        switch qos {
        case .normal: break
        case .utility: _ = posix_spawnattr_set_qos_class_np(&attributes, QOS_CLASS_UTILITY)
        case .background: _ = posix_spawnattr_set_qos_class_np(&attributes, QOS_CLASS_BACKGROUND)
        }

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        Darwin.close(outPipe[1])
        Darwin.close(errPipe[1])
        if pipeStdin { Darwin.close(inPipe[0]) }
        guard result == 0 else {
            Darwin.close(outPipe[0])
            Darwin.close(errPipe[0])
            if pipeStdin { Darwin.close(inPipe[1]) }
            throw SpawnError(executable: executable, code: result)
        }

        stamp = ProcessStamp.current(pid: pid) ?? ProcessStamp(pid: pid, startSeconds: 0, startMicros: 0)
        stdinPipe = pipeStdin ? StdinPipe(fd: inPipe[1]) : nil
        let stdoutPipe = Self.stream(from: outPipe[0])
        let stderrPipe = Self.stream(from: errPipe[0])
        stdout = stdoutPipe.stream
        stderr = stderrPipe.stream

        let exit = OSAllocatedUnfairLock(initialState: ExitState())
        self.exit = exit
        let childPID = pid
        let finishOut = stdoutPipe.finish
        let finishErr = stderrPipe.finish
        let reap: @Sendable (Int32) -> Bool = { flags in
            if exit.withLock({ $0.reaped }) { return true }
            // WNOWAIT keeps the leader's pid reserved while we record its group.
            var info = siginfo_t()
            var result: Int32
            repeat {
                result = waitid(P_PID, id_t(childPID), &info, WEXITED | WNOWAIT | flags)
            } while result == -1 && errno == EINTR
            guard result == 0, info.si_pid == childPID else { return exit.withLock { $0.reaped } }
            let finished = exit.withLock { state -> (Int32, [CheckedContinuation<Int32, Never>])? in
                guard !state.reaped else { return nil }
                let survivors = Self.groupMembers(leader: childPID)
                var status: Int32 = 0
                var waited: pid_t
                repeat {
                    waited = waitpid(childPID, &status, WNOHANG)
                } while waited == -1 && errno == EINTR
                guard waited == childPID else { return nil }
                state.survivors = survivors
                state.reaped = true
                let code = Self.exitCode(status)
                state.status = code
                let pending = state.waiters
                state.waiters = []
                return (code, pending)
            }
            guard let (code, waiters) = finished else { return exit.withLock { $0.reaped } }
            waiters.forEach { $0.resume(returning: code) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
                finishOut()
                finishErr()
            }
            return true
        }
        exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        exitSource.setEventHandler { [exitSource] in
            if reap(WNOHANG) || reap(0) {
                exitSource.cancel()
            }
        }
        exitSource.resume()
        // The child may have exited before the source was armed.
        if reap(WNOHANG) {
            exitSource.cancel()
        }
    }

    private static func exitCode(_ status: Int32) -> Int32 {
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }

    private static func stream(from fd: Int32) -> (stream: AsyncStream<Data>, finish: @Sendable () -> Void) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var continuation: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { continuation = $0 }
        let closed = OSAllocatedUnfairLock(initialState: false)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler { [source] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    continuation.yield(Data(buffer[0..<count]))
                    continue
                }
                if count < 0, errno == EAGAIN || errno == EINTR { return }
                source.cancel()
                return
            }
        }
        source.setCancelHandler {
            // Final non-blocking drain: the finish backstop can fire before a
            // starved read handler runs, and everything the child wrote before
            // exiting is already sitting in the pipe. Yield it instead of dropping
            // the tail of large fast output. Serialized with the event handler per
            // source, so the fd is still valid here. Bounded for the descendant case.
            var drainBuffer = [UInt8](repeating: 0, count: 65_536)
            var drained = 0
            while drained < (1 << 20) {
                let count = Darwin.read(fd, &drainBuffer, drainBuffer.count)
                if count > 0 {
                    continuation.yield(Data(drainBuffer[0..<count]))
                    drained += count
                    continue
                }
                if count < 0, errno == EINTR { continue }
                break
            }
            continuation.finish()
            let shouldClose = closed.withLock { didClose -> Bool in
                guard !didClose else { return false }
                didClose = true
                return true
            }
            if shouldClose { Darwin.close(fd) }
        }
        continuation.onTermination = { _ in source.cancel() }
        source.resume()
        return (stream, { source.cancel() })
    }

    /// Writes to stdin. Returns false once the pipe is closed.
    @discardableResult
    public func write(_ data: Data) -> Bool {
        stdinPipe?.write(data) ?? false
    }

    public func closeStdin() {
        stdinPipe?.close()
    }

    public var exitStatus: Int32? { exit.withLock { $0.status } }

    /// Waits for the process to exit and returns its exit code (128+n for signal n).
    public func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let done = exit.withLock { state -> Int32? in
                if let status = state.status { return status }
                state.waiters.append(continuation)
                return nil
            }
            if let done { continuation.resume(returning: done) }
        }
    }

    /// Waits up to `timeout` for the process to exit, returning its exit code or `nil` on timeout/cancellation.
    public func wait(timeout: Duration) async -> Int32? {
        if let code = exitStatus { return code }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let code = exitStatus { return code }
            if Task.isCancelled { return exitStatus }
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return exitStatus
            }
        }
        return exitStatus
    }

    /// Escalating shutdown of the whole process group.
    public func terminate(grace: Duration = .seconds(3)) async {
        closeStdin()
        if await waitUpTo(grace) {
            signalGroup(SIGKILL)
            return
        }
        signalGroup(SIGTERM)
        if await waitUpTo(grace) {
            signalGroup(SIGKILL)
            return
        }
        signalGroup(SIGKILL)
        _ = await wait()
    }

    private static func groupMembers(leader: pid_t) -> [ProcessStamp] {
        let type = UInt32(PROC_PGRP_ONLY)
        let size = proc_listpids(type, UInt32(leader), nil, 0)
        guard size > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 16)
        let bytes = pids.withUnsafeMutableBytes {
            proc_listpids(type, UInt32(leader), $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).compactMap { pid in
            guard pid > 1, pid != leader, getpgid(pid) == leader else { return nil }
            return ProcessStamp.current(pid: pid)
        }
    }

    static func verifiedSurvivors(_ members: [ProcessStamp], leader: pid_t) -> [ProcessStamp] {
        members.filter { $0.pid > 1 && $0.pid != leader && getpgid($0.pid) == leader && $0.isAlive }
    }

    public func signalGroup(_ signal: Int32) {
        exit.withLock { state in
            // Serialize group signalling with waitpid. After reaping, a numeric
            // group ID alone cannot prove ownership, even when the group exists.
            if !state.reaped {
                _ = killpg(pid, signal)
            } else {
                for member in Self.verifiedSurvivors(state.survivors, leader: pid) {
                    _ = kill(member.pid, signal)
                }
            }
        }
    }

    private func waitUpTo(_ duration: Duration) async -> Bool {
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline {
            if exitStatus != nil { return true }
            // Keep grace period intact even if caller task is cancelled.
            await Task.detached { try? await Task.sleep(for: .milliseconds(20)) }.value
        }
        return exitStatus != nil
    }
}

/// Kills process groups left over from a previous host run, but only those
/// whose pid *and* start time match a record we wrote ourselves (§6.6). Never
/// matches by name or path.
public enum OrphanReaper {
    @discardableResult
    public static func reap(_ stamps: [ProcessStamp]) -> [ProcessStamp] {
        var killed: [ProcessStamp] = []
        for stamp in stamps where stamp.isAlive && stamp.pid > 1 && stamp.pid != getpid() {
            killpg(stamp.pid, SIGTERM)
            killed.append(stamp)
        }
        guard !killed.isEmpty else { return [] }
        usleep(300_000)
        for stamp in killed where stamp.isAlive { killpg(stamp.pid, SIGKILL) }
        return killed
    }
}
