import Foundation

/// Where the host's local socket lives (§3.1): inside the user's Application
/// Support directory, in a folder only the user can access.
public enum LocalEndpoint {
    public static var dataDirectory: String {
        let support = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support")
        return (support as NSString).appendingPathComponent("Veil")
    }

    public static func socketPath(dataDirectory: String = LocalEndpoint.dataDirectory) -> String {
        ((dataDirectory as NSString).appendingPathComponent("run") as NSString).appendingPathComponent("veild.sock")
    }

    /// Lets development builds point at a host with its own data directory.
    public static var resolvedSocketPath: String {
        ProcessInfo.processInfo.environment["VEIL_SOCKET"] ?? socketPath()
    }
}
