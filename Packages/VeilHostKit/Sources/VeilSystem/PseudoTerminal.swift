import CVeilPTY
import Darwin
import Foundation
import os

/// A child process on a pseudo-terminal (§9.5), for flows the user must see
/// and may type into: installers and official login commands (§7.8). It runs
/// in its own session and process group; termination escalates from SIGHUP
/// and SIGTERM to SIGKILL on the group, like `ChildProcess`.
public final class PseudoTerminalProcess: Sendable {
    public let stamp: ProcessStamp
    public var pid: Int32 { stamp.pid }
    /// Raw terminal output, then finish when the terminal closes.
    public let output: AsyncStream<Data>

    private let master = MasterFD()
    private let exit: OSAllocatedUnfairLock<ExitState>
    private let exitSource: DispatchSourceProcess
    private let readSource: DispatchSourceRead

    private final class MasterFD: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32?

        func set(_ fd: Int32) {
            lock.lock()
            self.fd = fd
            lock.unlock()
        }

        func withFD<T>(_ body: (Int32?) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(fd)
        }

        func close() {
            lock.lock()
            let current = fd
            fd = nil
            lock.unlock()
            if let current { Darwin.close(current) }
        }
    }

    private struct ExitState {
        var status: Int32?
        var reaped = false
        var waiters: [CheckedContinuation<Int32, Never>] = []
    }

    public init(executable: String, arguments: [String], environment: [String: String], directory: String?,
                rows: UInt16 = 32, columns: UInt16 = 120) throws {
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var fd: Int32 = -1
        var pid: pid_t = 0
        let result = directory.map { directory in
            veil_pty_spawn(executable, argv, envp, directory, rows, columns, &fd, &pid)
        } ?? veil_pty_spawn(executable, argv, envp, nil, rows, columns, &fd, &pid)
        guard result == 0 else { throw SpawnError(executable: executable, code: result) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        master.set(fd)
        let masterRef = master
        stamp = ProcessStamp.current(pid: pid) ?? ProcessStamp(pid: pid, startSeconds: 0, startMicros: 0)

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        output = stream
        let childPID = pid
        let masterFD = fd
        let reader = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: .global())
        reader.setEventHandler { [reader] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = Darwin.read(masterFD, &buffer, buffer.count)
                if count > 0 {
                    continuation.yield(Data(buffer[0..<count]))
                    continue
                }
                // EOF, or EIO once the last process on the terminal exits.
                if count < 0, errno == EAGAIN || errno == EINTR { return }
                reader.cancel()
                return
            }
        }
        reader.setCancelHandler {
            continuation.finish()
            masterRef.close()
        }
        readSource = reader

        let exit = OSAllocatedUnfairLock(initialState: ExitState())
        self.exit = exit
        let reap: @Sendable (Int32) -> Bool = { flags in
            if exit.withLock({ $0.reaped }) { return true }
            var status: Int32 = 0
            var waited: pid_t
            repeat {
                waited = waitpid(childPID, &status, flags)
            } while waited == -1 && errno == EINTR
            guard waited == childPID else {
                return exit.withLock { $0.reaped }
            }
            let signal = status & 0x7F
            let code = signal == 0 ? (status >> 8) & 0xFF : 128 + signal
            let waiters = exit.withLock { state -> [CheckedContinuation<Int32, Never>]? in
                guard !state.reaped else { return nil }
                state.reaped = true
                state.status = code
                let pending = state.waiters
                state.waiters = []
                return pending
            }
            if let waiters {
                waiters.forEach { $0.resume(returning: code) }
                // Bound master FD lifetime if a detached grandchild inherits the slave PTY.
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) {
                    reader.cancel()
                }
            }
            return true
        }
        let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        watcher.setEventHandler { [watcher] in
            if reap(WNOHANG) || reap(0) {
                watcher.cancel()
            }
        }
        exitSource = watcher
        reader.resume()
        watcher.resume()
        if reap(WNOHANG) {
            watcher.cancel()
        }
    }

    deinit {
        readSource.cancel()
        exitSource.cancel()
    }

    public func close() {
        readSource.cancel()
    }

    /// Keystrokes from the user, written as typed.
    /// Prevent kernel line-discipline echo before handing a secret to the CLI.
    /// The setup flow also drops output: a TUI can draw its own echo.
    public func suppressEcho() {
        master.withFD { fd in
            guard let fd else { return }
            var settings = termios()
            guard tcgetattr(fd, &settings) == 0 else { return }
            settings.c_lflag &= ~tcflag_t(ECHO | ECHONL)
            _ = tcsetattr(fd, TCSANOW, &settings)
        }
    }

    public func write(_ data: Data) {
        guard exitStatus == nil else { return }
        data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            var attempts = 0
            while remaining > 0, attempts < 1000 {
                let (outcome, err) = master.withFD { fd -> (Int, Int32) in
                    guard let fd else { return (-2, EBADF) }
                    let n = Darwin.write(fd, pointer, remaining)
                    return (n, errno)
                }
                if outcome > 0 {
                    remaining -= outcome
                    pointer += outcome
                } else if outcome == -1, err == EAGAIN || err == EINTR {
                    attempts += 1
                    usleep(1000)
                } else {
                    return
                }
            }
        }
    }

    public func resize(rows: UInt16, columns: UInt16) {
        master.withFD { fd in
            guard let fd else { return }
            _ = veil_pty_resize(fd, rows, columns)
        }
    }

    public var exitStatus: Int32? { exit.withLock { $0.status } }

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

    /// Hang up, then escalate on the whole process group.
    public func terminate(grace: Duration = .seconds(2)) async {
        for signal in [SIGHUP, SIGTERM] {
            let active = exit.withLock { state -> Bool in
                guard !state.reaped else { return false }
                _ = killpg(pid, signal)
                return true
            }
            if !active { return }
            if await waitUpTo(grace) { return }
        }
        exit.withLock { state in
            if !state.reaped { _ = killpg(pid, SIGKILL) }
        }
        _ = await wait()
    }

    private func waitUpTo(_ duration: Duration) async -> Bool {
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline {
            if exitStatus != nil { return true }
            await Task.detached { try? await Task.sleep(for: .milliseconds(20)) }.value
        }
        return exitStatus != nil
    }
}
