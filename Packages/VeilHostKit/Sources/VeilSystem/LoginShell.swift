import Darwin
import Foundation

/// launchd gives agents a minimal PATH. The host resolves the user's real
/// login-shell environment once (with markers and a timeout), caches it, and
/// injects it into child processes (§3.1).
public enum LoginShellEnvironment {
    static let marker = "__VEIL_ENV_7f3a__"

    public static func userShell() -> String {
        var pw = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var bufSize = sysconf(_SC_GETPW_R_SIZE_MAX)
        if bufSize <= 0 { bufSize = 4096 }
        var buffer = [CChar](repeating: 0, count: Int(bufSize))
        if getpwuid_r(getuid(), &pw, &buffer, buffer.count, &result) == 0,
           let entry = result,
           let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    /// Interactive login shell first (it reads rc files where most PATH edits
    /// live), then a non-interactive login shell, then the current environment.
    public static func resolve(shell: String = userShell(), base: [String: String] = ProcessInfo.processInfo.environment,
                               timeout: Duration = .seconds(8)) async -> [String: String] {
        let shellName = (shell as NSString).lastPathComponent
        let flagCandidates: [[String]] = (shellName == "csh" || shellName == "tcsh")
            ? [["-c"]]
            : [["-l", "-i", "-c"], ["-l", "-c"]]
        let script = (shellName == "csh" || shellName == "tcsh")
            ? "printf '\(marker)'; /usr/bin/env -0; printf '\(marker)'"
            : "printf '\(marker)'; /usr/bin/env -0; printf '\(marker)'"
        for flags in flagCandidates {
            var environment = base
            environment["TERM"] = "dumb"
            environment["VEIL_ENV_PROBE"] = "1"
            guard let output = try? await CommandRunner.run(shell, flags + [script], environment: environment, timeout: timeout),
                  !output.timedOut, let parsed = parse(output.stdout), parsed["PATH"] != nil
            else { continue }
            var filtered = parsed.filter { $0.key != "VEIL_ENV_PROBE" && !$0.key.hasPrefix("__") && $0.key != "SHLVL" && $0.key != "_" }
            if filtered["TERM"] == "dumb" {
                filtered["TERM"] = base["TERM"]
            }
            return filtered
        }
        return base
    }

    static func parse(_ output: String) -> [String: String]? {
        guard let start = output.range(of: marker), let end = output.range(of: marker, range: start.upperBound..<output.endIndex) else { return nil }
        var result: [String: String] = [:]
        for entry in output[start.upperBound..<end.lowerBound].split(separator: "\0") {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            result[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
        }
        return result
    }
}
