import Foundation

public struct CommandOutput: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool

    public var succeeded: Bool { exitCode == 0 && !timedOut }
    public var trimmedStdout: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Runs a short-lived command to completion with a timeout, collecting output.
public enum CommandRunner {
    public static func run(_ executable: String, _ arguments: [String], environment: [String: String], directory: String? = nil,
                           timeout: Duration = .seconds(30), maxOutputBytes: Int = 8 << 20,
                           onStart: (@Sendable (ProcessStamp) -> Void)? = nil,
                           onExit: (@Sendable (ProcessStamp) -> Void)? = nil) async throws -> CommandOutput {
        let process = try ChildProcess(executable: executable, arguments: arguments, environment: environment, directory: directory ?? (environment["VEIL_AGENT_INSTANCE"] == nil ? nil : environment["HOME"]), pipeStdin: false)
        onStart?(process.stamp)
        defer { onExit?(process.stamp) }
        let outTask = Task { await collect(process.stdout, limit: maxOutputBytes) }
        let errTask = Task { await collect(process.stderr, limit: maxOutputBytes) }
        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask { _ = await process.wait(); return false }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return true
            }
            let first = await group.next() ?? false
            if first { await process.terminate(grace: .milliseconds(500)) }
            group.cancelAll()
            return first
        }
        let code = await process.wait()
        // If a grandchild inherited stdout/stderr pipes, bound the drain after process exit/termination.
        // Finish the streams rather than cancelling their consumers: cancellation drops chunks that
        // are already buffered in the AsyncStream, which can truncate large fast command output under load.
        let drainGrace = Task {
            try? await Task.sleep(for: .milliseconds(200))
            process.finishOutput()
        }
        let out = await outTask.value
        let err = await errTask.value
        drainGrace.cancel()
        return CommandOutput(exitCode: code, stdout: String(decoding: out, as: UTF8.self), stderr: String(decoding: err, as: UTF8.self),
                             timedOut: timedOut)
    }

    private static func collect(_ stream: AsyncStream<Data>, limit: Int) async -> Data {
        var data = Data()
        for await chunk in stream where data.count < limit {
            if Task.isCancelled { break }
            data.append(chunk.prefix(limit - data.count))
        }
        return data
    }
}

/// Finds executables on a PATH plus extra well-known directories.
public enum ExecutableLocator {
    public static func find(_ name: String, path: String?, extraDirectories: [String] = []) -> String? {
        if name.contains("/") { return isRegularExecutable(name) ? name : nil }
        let directories = (path ?? "").split(separator: ":").map(String.init) + extraDirectories
        for directory in directories where !directory.isEmpty {
            let candidate = ((directory as NSString).expandingTildeInPath as NSString).appendingPathComponent(name)
            if isRegularExecutable(candidate) { return candidate }
        }
        return nil
    }

    private static func isRegularExecutable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}
