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
                           timeout: Duration = .seconds(30), maxOutputBytes: Int = 8 << 20, standardInput: Data? = nil,
                           onStart: (@Sendable (ProcessStamp) -> Void)? = nil,
                           onExit: (@Sendable (ProcessStamp) -> Void)? = nil) async throws -> CommandOutput {
        let output = try await runBytes(executable, arguments, environment: environment, directory: directory,
                                        timeout: timeout, maxOutputBytes: maxOutputBytes, standardInput: standardInput,
                                        onStart: onStart, onExit: onExit)
        return CommandOutput(exitCode: output.exitCode, stdout: String(decoding: output.stdout, as: UTF8.self),
                             stderr: String(decoding: output.stderr, as: UTF8.self), timedOut: output.timedOut)
    }

    /// Binary output (for example PNG) must not be round-tripped through UTF-8.
    public static func runBytes(_ executable: String, _ arguments: [String], environment: [String: String],
                                directory: String? = nil, timeout: Duration = .seconds(30),
                                maxOutputBytes: Int = 8 << 20, standardInput: Data? = nil,
                                onStart: (@Sendable (ProcessStamp) -> Void)? = nil,
                                onExit: (@Sendable (ProcessStamp) -> Void)? = nil) async throws
        -> (exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
        let process = try ChildProcess(executable: executable, arguments: arguments, environment: environment, directory: directory ?? (environment["VEIL_AGENT_INSTANCE"] == nil ? nil : environment["HOME"]), pipeStdin: standardInput != nil)
        onStart?(process.stamp)
        defer { onExit?(process.stamp) }
        let outTask = Task { await collect(process.stdout, limit: maxOutputBytes) }
        let errTask = Task { await collect(process.stderr, limit: maxOutputBytes) }
        if let standardInput {
            process.write(standardInput)
            process.closeStdin()
        }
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
        // ChildProcess itself finishes inherited output pipes shortly after process exit.
        // Do not cancel their consumers here: cancellation drops chunks that are already
        // buffered in the AsyncStream, which can truncate large fast command output under load.
        let out = await outTask.value
        let err = await errTask.value
        return (code, out, err, timedOut)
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
