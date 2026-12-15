import Darwin
import Foundation
import os

/// Per-session protocol trace as NDJSON (§7.9, §21): written asynchronously
/// and serially, so a slow disk never stalls the event loop. Off by default.
public final class ProtocolTrace: Sendable {
    private let queue = DispatchQueue(label: "com.veildawn.veil.trace", qos: .utility)
    private let handle: FileHandle?
    private let diagnostics: ProtocolDiagnostics?
    private let stream = UUID()
    private let driver: String

    public static func open(in directory: String?, diagnostics: ProtocolDiagnostics? = nil, driver: String, owner: String) -> ProtocolTrace? {
        let path = directory.map {
            ($0 as NSString).appendingPathComponent("\(driver)-\(owner)-\(Int(Date().timeIntervalSince1970)).ndjson")
        }
        return ProtocolTrace(path: path, driver: driver, diagnostics: diagnostics)
    }

    public convenience init?(path: String) {
        self.init(path: path, driver: "", diagnostics: nil)
    }

    private init?(path: String?, driver: String, diagnostics: ProtocolDiagnostics?) {
        self.diagnostics = diagnostics
        self.driver = driver
        if let path {
            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            handle = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
        } else {
            handle = nil
        }
        if handle == nil && diagnostics == nil { return nil }
    }

    public func record(direction: String, _ line: Data) {
        diagnostics?.record(stream: stream, driver: driver, direction: direction, line: line)
        guard let handle else { return }
        // Refuse entire configuration frames, including malformed or nested configs.
        if Self.containsSecretMarker(line) { return }
        let stamp = Date().timeIntervalSince1970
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
        guard let handle else { return }
        queue.sync {
            try? handle.close()
        }
    }
}
