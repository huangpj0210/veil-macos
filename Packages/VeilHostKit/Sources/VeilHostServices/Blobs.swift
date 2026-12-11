import CryptoKit
import Darwin
import Foundation
import VeilEngine
import VeilProtocol

/// Attachments on the host (THR-04, §9.6): content-addressed under the data
/// directory, never copied into a project, so they cannot slip past an agent's
/// sandbox or approval rules. A file already on the host can be referenced in
/// place instead (local clients only).
struct Blobs: Sendable {
    static let maxBytes = 6 * 1024 * 1024
    static let maxPerMessage = 10

    let root: String

    /// Stores the bytes under their SHA-256; the same content is stored once.
    func put(fileName: String, mediaType: String, data: Data) throws -> AttachmentRef {
        guard data.count <= Self.maxBytes else { throw DomainError(VPErrorCode.attachmentTooLarge, ["limit_mb": String(Self.maxBytes >> 20)]) }
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let name = Self.safeName(fileName)
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        try AgentEnvironment.directory(rootURL)
        let dirURL = rootURL.appendingPathComponent(id, isDirectory: true)
        try AgentEnvironment.directory(dirURL)
        let path = dirURL.appendingPathComponent(name).path
        if !FileManager.default.fileExists(atPath: path) {
            try Self.writePrivateAtomic(data, to: path)
        }
        return AttachmentRef(blobID: id, fileName: name, mediaType: mediaType, byteSize: UInt64(data.count), path: path)
    }

    private static func writePrivateAtomic(_ data: Data, to destination: String) throws {
        let dir = (destination as NSString).deletingLastPathComponent
        let tmp = (dir as NSString).appendingPathComponent(".tmp-\(UUID().uuidString)")
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DomainError(VPErrorCode.hostInternal) }
        var closed = false
        defer {
            if !closed { close(fd) }
            try? FileManager.default.removeItem(atPath: tmp)
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if wrote > 0 {
                    offset += wrote
                } else if wrote < 0 && errno == EINTR {
                    continue
                } else {
                    throw DomainError(VPErrorCode.hostInternal)
                }
            }
        }
        _ = fchmod(fd, 0o600)
        close(fd)
        closed = true
        guard rename(tmp, destination) == 0 else {
            throw DomainError(VPErrorCode.hostInternal)
        }
    }

    /// Turns what a client sent into attachments the agent can read: a known
    /// blob, or (for local clients only) an existing regular file referenced by path.
    func resolve(_ attachments: [VPAttachment], allowHostPaths: Bool = true, restrictedDataDirectory: String? = nil) throws -> [AttachmentRef] {
        guard attachments.count <= Self.maxPerMessage else { throw DomainError(VPErrorCode.invalidArgument, ["field": "attachments"]) }
        let sensitivePrefixes: [String] = {
            guard let dataDir = restrictedDataDirectory else { return [] }
            let resolvedData = URL(fileURLWithPath: dataDir).resolvingSymlinksInPath().path
            return ["agents", "runtime-secrets", "logs", "blobs", "host.sqlite", "tasks.sqlite", "shares.sqlite", "host.lock"].map {
                (resolvedData as NSString).appendingPathComponent($0)
            }
        }()
        return try attachments.map { attachment in
            if !attachment.blobID.isEmpty {
                let name = Self.safeName(attachment.fileName)
                let blobID = attachment.blobID.lowercased()
                let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
                let candidate = URL(fileURLWithPath: resolvedRoot).appendingPathComponent(blobID).appendingPathComponent(name)
                let resolved = candidate.resolvingSymlinksInPath().path
                let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
                guard blobID.count == 64, blobID.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
                      resolved.hasPrefix(prefix),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: resolved),
                      attrs[.type] as? FileAttributeType == .typeRegular
                else { throw DomainError(VPErrorCode.attachmentNotFound, ["name": attachment.fileName]) }
                let size = (attrs[.size] as? UInt64) ?? attachment.byteSize
                guard size <= UInt64(Self.maxBytes) else {
                    throw DomainError(VPErrorCode.attachmentTooLarge, ["limit_mb": String(Self.maxBytes >> 20)])
                }
                return AttachmentRef(blobID: blobID, fileName: name, mediaType: attachment.mediaType, byteSize: size, path: resolved)
            }
            guard allowHostPaths else {
                throw DomainError(VPErrorCode.notAuthorized, ["op": "attachment.path"])
            }
            let expanded = (attachment.path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else {
                throw DomainError(VPErrorCode.attachmentNotFound, ["name": attachment.fileName.isEmpty ? attachment.path : attachment.fileName])
            }
            let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
            if sensitivePrefixes.contains(where: { resolved == $0 || resolved.hasPrefix($0 + "/") || resolved.hasPrefix($0 + "-") }) {
                throw DomainError(VPErrorCode.notAuthorized, ["op": "attachment.path"])
            }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved),
                  attrs[.type] as? FileAttributeType == .typeRegular
            else { throw DomainError(VPErrorCode.attachmentNotFound, ["name": attachment.fileName.isEmpty ? attachment.path : attachment.fileName]) }
            let rawName = attachment.fileName.isEmpty ? (resolved as NSString).lastPathComponent : attachment.fileName
            let name = Self.safeName(rawName)
            let size = (attrs[.size] as? UInt64) ?? 0
            guard size <= UInt64(Self.maxBytes) else {
                throw DomainError(VPErrorCode.attachmentTooLarge, ["limit_mb": String(Self.maxBytes >> 20)])
            }
            return AttachmentRef(blobID: "", fileName: name, mediaType: attachment.mediaType, byteSize: size, path: resolved)
        }
    }

    /// Reads a stored blob safely, capping to the most recent `maxBytes` when larger.
    func read(blobID: String, fileName: String = "output.txt", maxBytes: Int = 512 * 1024) -> (data: Data, truncated: Bool)? {
        let normalized = blobID.lowercased()
        let name = Self.safeName(fileName)
        guard normalized.count == 64,
              normalized.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            return nil
        }
        let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let candidate = URL(fileURLWithPath: resolvedRoot).appendingPathComponent(normalized).appendingPathComponent(name)
        let resolved = candidate.resolvingSymlinksInPath().path
        let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        guard resolved.hasPrefix(prefix),
              let attrs = try? FileManager.default.attributesOfItem(atPath: resolved),
              attrs[.type] as? FileAttributeType == .typeRegular else {
            return nil
        }
        guard let handle = FileHandle(forReadingAtPath: resolved) else { return nil }
        defer { try? handle.close() }
        let total = Int((attrs[.size] as? UInt64) ?? 0)
        guard maxBytes > 0 else { return (Data(), total > 0) }
        if total > maxBytes {
            try? handle.seek(toOffset: UInt64(total - maxBytes))
            let tail = (try? handle.read(upToCount: maxBytes)) ?? Data()
            return (tail, true)
        }
        let full = (try? handle.readToEnd()) ?? Data()
        return (full, false)
    }

    /// A file name that cannot leave its directory.
    static func safeName(_ name: String) -> String {
        let segment = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let cleaned = String(segment.unicodeScalars.map { scalar in
            scalar.value < 0x20 || scalar.value == 0x7f ? Character("_") : Character(scalar)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = String(cleaned.drop { $0 == "." }.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty || trimmed == "." || trimmed == "..") ? "attachment" : trimmed
    }
}
