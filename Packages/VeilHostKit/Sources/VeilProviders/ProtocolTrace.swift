import Darwin
import Foundation
import os

/// Per-session protocol trace as NDJSON (§7.9, §21): written asynchronously
/// and serially, so a slow disk never stalls the event loop. Off by default.
public final class ProtocolTrace: Sendable {
    private let queue = DispatchQueue(label: "com.veildawn.veil.trace", qos: .utility)
    private let handle: FileHandle

    public static func open(in directory: String?, driver: String, owner: String) -> ProtocolTrace? {
        guard let directory else { return nil }
        return ProtocolTrace(path: (directory as NSString).appendingPathComponent("\(driver)-\(owner)-\(Int(Date().timeIntervalSince1970)).ndjson"))
    }

    public init?(path: String) {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        self.handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    public func record(direction: String, _ line: Data) {
        // Refuse entire configuration frames, including malformed or nested configs.
        if Self.containsSecretMarker(line) { return }
        let stamp = Date().timeIntervalSince1970
        let handle = self.handle
        queue.async {
            var entry = Data("{\"t\":\(stamp),\"dir\":\"\(direction)\",\"msg\":".utf8)
            entry.append(line)
            entry.append(Data("}\n".utf8))
            try? handle.write(contentsOf: entry)
        }
    }

    private static func containsSecretMarker(_ line: Data) -> Bool {
        let text = String(decoding: line, as: UTF8.self).lowercased()
        let markers = [
            "mcp_servers", "mcpservers", "authorization", "bearer ", "veil_mcp_token",
            "access_token", "refresh_token", "id_token", "api_key", "apikey",
            "x-api-key", "credential", "secret", "password", "email",
        ]
        return markers.contains { text.contains($0) }
    }

    deinit {
        let handle = self.handle
        queue.sync {
            try? handle.close()
        }
    }
}
