import Foundation
import VeilSystem

/// A bounded check made by a child of the host, so macOS attributes protected
/// folder access to the same app as Git and the agent processes.
public enum WorkspaceAccess: Sendable, Equatable {
    case allowed
    case denied
    case missing
    case timedOut
    case unavailable

    public static func check(_ path: String, timeout: Duration = .seconds(15), executable: String = "/bin/ls") async -> Self {
        do {
            // Enumerating the selected directory triggers macOS folder access
            // checks. Never return or log the listing or stderr to the client.
            let output = try await CommandRunner.run(executable, ["-aU", "--", path],
                                                     environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"],
                                                     timeout: timeout, maxOutputBytes: 4096)
            if output.timedOut { return .timedOut }
            if output.succeeded { return .allowed }
            if output.stderr.contains("Permission denied") || output.stderr.contains("Operation not permitted") { return .denied }
            if output.stderr.contains("No such file or directory") { return .missing }
            return .unavailable
        } catch let error as SpawnError where error.code == EACCES || error.code == EPERM {
            return .denied
        } catch {
            return .unavailable
        }
    }
}
