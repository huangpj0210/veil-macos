import Darwin
import Foundation
import VeilSystem

public struct GitError: Error, Sendable, Equatable, CustomStringConvertible {
    public var step: String
    public var exitCode: Int32
    /// Last stderr line from git, for diagnostics only (never shown as UI copy).
    public var detail: String
    public var description: String { "git \(step) failed (\(exitCode)): \(detail)" }
}

/// All git access goes through here (§9.1): the user's git binary, no
/// interactive credential prompts, timeouts, and no optional locks for
/// read-only queries.
public struct GitClient: Sendable {
    public let executable: String
    public let environment: [String: String]

    public init(environment: [String: String], executable: String? = nil) {
        self.executable = executable ?? ExecutableLocator.find("git", path: environment["PATH"], extraDirectories: ["/usr/bin"]) ?? "/usr/bin/git"
        var environment = environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_ASKPASS"] = ""
        environment["SSH_ASKPASS"] = ""
        environment["GCM_INTERACTIVE"] = "never"
        environment["LC_ALL"] = "C"
        environment.removeValue(forKey: "GIT_DIR")
        environment.removeValue(forKey: "GIT_WORK_TREE")
        environment.removeValue(forKey: "GIT_INDEX_FILE")
        // Inherited GIT_CONFIG_* injection (core.fsmonitor hooks and friends)
        // must never reach host-run git; explicit extraEnvironment wins later.
        for key in Array(environment.keys) where key.hasPrefix("GIT_CONFIG") {
            environment.removeValue(forKey: key)
        }
        self.environment = environment
    }

    @discardableResult
    public func run(_ arguments: [String], in directory: String, extraEnvironment: [String: String] = [:], readOnly: Bool = false,
                    timeout: Duration = .seconds(120)) async throws -> String {
        var environment = environment.merging(extraEnvironment) { $1 }
        if readOnly { environment["GIT_OPTIONAL_LOCKS"] = "0" }
        let output = try await CommandRunner.run(executable, ["-c", "core.quotepath=false", "-c", "diff.mnemonicPrefix=false", "-c", "diff.noprefix=false"] + arguments, environment: environment,
                                                 directory: directory, timeout: timeout)
        guard output.succeeded else {
            let detail = output.stderr.split(separator: "\n").last.map(String.init) ?? (output.timedOut ? "timeout" : "")
            throw GitError(step: arguments.first ?? "", exitCode: output.exitCode, detail: detail)
        }
        return output.stdout
    }

    public func value(_ arguments: [String], in directory: String) async -> String? {
        guard let output = try? await run(arguments, in: directory, readOnly: true, timeout: .seconds(20)) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public enum PathTools {
    /// Resolves symlinks (`/tmp` → `/private/tmp`) so every component compares
    /// the same spelling of a path (§7.10).
    public static func canonical(_ path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard let resolved = realpath(expanded, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Removes credentials embedded in a remote URL (`https://user:token@host/…`).
    public static func redactRemote(_ url: String) -> String {
        guard var components = URLComponents(string: url), components.scheme != nil, components.user != nil || components.password != nil else { return url }
        components.user = nil
        components.password = nil
        return components.string ?? url
    }
}
