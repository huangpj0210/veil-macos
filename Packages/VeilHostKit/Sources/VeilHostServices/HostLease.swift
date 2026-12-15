import Darwin
import Foundation
import os
import VeilSystem

/// The lock follows this descriptor, not a pid file. Never unlink it while a
/// successor might be waiting, and never pass it through exec to a provider.
final class HostLease: Sendable {
    private let descriptor: OSAllocatedUnfairLock<Int32?>

    init(path: String) throws {
        let fd = open(path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        descriptor = OSAllocatedUnfairLock(initialState: fd)
    }

    deinit {
        release()
    }

    func release() {
        let fd = descriptor.withLock { current -> Int32? in
            defer { current = nil }
            return current
        }
        guard let fd else { return }
        _ = flock(fd, LOCK_UN)
        Darwin.close(fd)
    }
}

#if DEBUG
/// Counts local calls so an idle check cannot race a new send or setup.
final class DevelopmentCalls: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)

    func enter() -> Bool {
        count.withLock {
            guard $0 >= 0 else { return false }
            $0 += 1
            return true
        }
    }

    func leave() { count.withLock { $0 -= 1 } }

    func pauseIfEmpty() -> Bool {
        count.withLock {
            guard $0 == 0 else { return false }
            $0 = -1
            return true
        }
    }

    func resume() { count.withLock { $0 = 0 } }
}

extension VeilHost {
    func prepareDevelopmentRetirement() async -> Bool {
        guard await context.processor.canYieldHost, await !context.setup.hasActiveFlow,
              context.developmentCalls.pauseIfEmpty() else { return false }
        // A new call may have finished between the first check and pause.
        guard await context.processor.canYieldHost, await !context.setup.hasActiveFlow else {
            context.developmentCalls.resume()
            return false
        }
        return true
    }
}

/// Only bundled Debug hosts explicitly started with --development participate.
/// The incoming process waits for the incumbent to finish shutdown. Neither
/// process executes a path supplied by another process or signals a pid.
public enum DevelopmentHost {
    struct Build: Codable, Equatable {
        let fingerprint: String
        let date: Date
        let socket: String
        let process: ProcessStamp

        func supersedes(_ other: Build) -> Bool {
            socket == other.socket && fingerprint != other.fingerprint && date > other.date
        }
    }

    public static func start(_ configuration: VeilHost.Configuration, buildFile: URL,
                             onRetired: @escaping @Sendable () -> Void) async throws -> VeilHost? {
        let fingerprint = try String(contentsOf: buildFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard fingerprint.count == 64, fingerprint.allSatisfy(\.isHexDigit), let socket = configuration.socketPath,
              let date = try buildFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              let stamp = ProcessStamp.current(pid: getpid()) else { throw POSIXError(.EINVAL) }
        let build = Build(fingerprint: fingerprint, date: date, socket: socket, process: stamp)
        let directory = URL(fileURLWithPath: configuration.dataDirectory).appendingPathComponent(DataDirectory.development)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let owner = directory.appendingPathComponent("owner.json")
        let pending = directory.appendingPathComponent("pending.json")
        // Serialize concurrent launches, including time spent waiting for a
        // busy incumbent. A crash drops the lease automatically.
        let election = try await electionLease(directory.appendingPathComponent("election.lock"))
        defer { election.release() }
        if let current = liveBuild(at: owner) {
            guard build.supersedes(current) else { return nil }
            try JSONEncoder().encode(build).write(to: pending, options: .atomic)
            while current.process.isAlive { try await Task.sleep(for: .milliseconds(250)) }
        }

        let host = try await VeilHost.start(configuration)
        do {
            let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .global(qos: .utility))
            let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            watcher.setEventHandler { signal.yield(()) }
            watcher.setCancelHandler { Darwin.close(fd); signal.finish() }
            watcher.resume()
            do { try JSONEncoder().encode(build).write(to: owner, options: .atomic) }
            catch { watcher.cancel(); throw error }
            let watchTask = Task.detached {
                defer { watcher.cancel() }
                for await _ in events {
                    if Task.isCancelled { break }
                    while let next = liveBuild(at: pending), next.supersedes(build) {
                        if await host.prepareDevelopmentRetirement() {
                            await host.shutdown()
                            onRetired()
                            return
                        }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }
            host.addShutdownHook { watchTask.cancel(); watcher.cancel() }
        } catch {
            await host.shutdown()
            throw error
        }
        return host
    }

    private static func electionLease(_ url: URL) async throws -> HostLease {
        while true {
            do { return try HostLease(path: url.path) }
            catch let error as POSIXError where error.code == .EAGAIN { try await Task.sleep(for: .milliseconds(250)) }
        }
    }

    private static func liveBuild(at url: URL) -> Build? {
        guard let data = try? Data(contentsOf: url), let build = try? JSONDecoder().decode(Build.self, from: data),
              build.process.isAlive else { return nil }
        return build
    }
}
#endif
