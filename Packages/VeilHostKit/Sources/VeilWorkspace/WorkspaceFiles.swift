import CryptoKit
import Darwin
import Foundation

public enum WorkspaceFileError: Error, Sendable, Equatable {
    case invalidPath
    case outsideWorkspace
    case notFound
    case isDirectory
    case notRegularFile
    case tooLarge(size: UInt64, limit: Int)
    case conflict(actualSHA256: String)
    case ioFailure(String)
}

public struct WorkspaceFileEntry: Sendable, Equatable {
    public var name: String
    public var path: String
    public var isDirectory: Bool
    public var sizeBytes: UInt64

    public init(name: String, path: String, isDirectory: Bool, sizeBytes: UInt64) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
    }
}

public struct WorkspaceFileReadResult: Sendable, Equatable {
    public var path: String
    public var content: String
    public var data: Data
    public var mediaType: String
    public var sha256: String
    public var sizeBytes: UInt64
    public var modifiedAt: Date?
    public var isBinary: Bool
    public var tooLarge: Bool
    public var readOnly: Bool

    public init(
        path: String,
        content: String,
        data: Data = Data(),
        mediaType: String = "",
        sha256: String,
        sizeBytes: UInt64,
        modifiedAt: Date?,
        isBinary: Bool,
        tooLarge: Bool,
        readOnly: Bool
    ) {
        self.path = path
        self.content = content
        self.data = data
        self.mediaType = mediaType
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.isBinary = isBinary
        self.tooLarge = tooLarge
        self.readOnly = readOnly
    }
}

public struct WorkspaceFileWriteResult: Sendable, Equatable {
    public var path: String
    public var sha256: String
    public var sizeBytes: UInt64
    public var modifiedAt: Date?

    public init(path: String, sha256: String, sizeBytes: UInt64, modifiedAt: Date?) {
        self.path = path
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
    }
}

extension WorkspaceService {
    public static let defaultReadMaxBytes = 512 * 1024
    public static let hardMaxBytes = 2 * 1024 * 1024
    /// Ceiling for previewable raster images over VP (matches `Blobs.maxBytes`, safely under `FrameCodec.defaultMaxFrameBytes`).
    public static let imageReadMaxBytes = 6 * 1024 * 1024

    public func listDirectory(workspace: String, directory: String) throws -> [WorkspaceFileEntry] {
        let resolved = try resolveExistingPath(directory, in: workspace, allowRoot: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.resolvedPath, isDirectory: &isDir), isDir.boolValue else {
            throw WorkspaceFileError.invalidPath
        }
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: resolved.resolvedPath)
        } catch {
            throw WorkspaceFileError.ioFailure(error.localizedDescription)
        }

        var items: [WorkspaceFileEntry] = []
        items.reserveCapacity(entries.count)
        for name in entries where name.lowercased() != ".git" {
            let childFull = (resolved.resolvedPath as NSString).appendingPathComponent(name)
            guard let childCanonical = PathTools.canonical(childFull),
                  isInsideWorkspace(childCanonical, root: resolved.canonicalRoot),
                  !containsGitComponent(relativePath(of: childCanonical, inside: resolved.canonicalRoot)) else {
                continue
            }
            var childIsDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: childCanonical, isDirectory: &childIsDir) else {
                continue
            }
            let size: UInt64
            if childIsDir.boolValue {
                size = 0
            } else {
                let attrs = try? FileManager.default.attributesOfItem(atPath: childCanonical)
                size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            }
            let relPath = resolved.normalizedRelative.isEmpty ? name : "\(resolved.normalizedRelative)/\(name)"
            items.append(WorkspaceFileEntry(
                name: name,
                path: relPath,
                isDirectory: childIsDir.boolValue,
                sizeBytes: size
            ))
        }

        return items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public func readFile(workspace: String, path: String, maxBytes: Int? = nil) throws -> WorkspaceFileReadResult {
        let resolved = try resolveExistingPath(path, in: workspace, allowRoot: false)

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.resolvedPath, isDirectory: &isDir) else {
            throw WorkspaceFileError.notFound
        }
        if isDir.boolValue {
            throw WorkspaceFileError.isDirectory
        }

        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: resolved.resolvedPath)
        } catch {
            throw WorkspaceFileError.ioFailure(error.localizedDescription)
        }
        guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
            throw WorkspaceFileError.notRegularFile
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let modifiedAt = attrs[.modificationDate] as? Date
        let readOnly = Darwin.access(resolved.resolvedPath, W_OK) != 0

        let extensionMediaType = Self.imageMediaType(forPath: resolved.normalizedRelative)
        var peekedRasterMediaType: String?
        if extensionMediaType == nil,
           size > UInt64(Self.defaultReadMaxBytes),
           size <= UInt64(Self.imageReadMaxBytes),
           let handle = FileHandle(forReadingAtPath: resolved.resolvedPath) {
            defer { try? handle.close() }
            if let header = try? handle.read(upToCount: 16) {
                peekedRasterMediaType = Self.rasterImageMediaType(forHeader: header)
            }
        }

        let isSVGExtension = extensionMediaType == "image/svg+xml"
        let isRasterCandidate = (extensionMediaType != nil && !isSVGExtension) || peekedRasterMediaType != nil
        let limit: Int
        if let requested = maxBytes {
            let ceiling = isRasterCandidate ? Self.imageReadMaxBytes : Self.hardMaxBytes
            limit = min(max(1024, requested), ceiling)
        } else if isRasterCandidate {
            limit = Self.imageReadMaxBytes
        } else if isSVGExtension {
            limit = Self.hardMaxBytes
        } else {
            limit = Self.defaultReadMaxBytes
        }

        if size > UInt64(limit) {
            return WorkspaceFileReadResult(
                path: resolved.normalizedRelative,
                content: "",
                data: Data(),
                mediaType: peekedRasterMediaType ?? extensionMediaType ?? "",
                sha256: "",
                sizeBytes: size,
                modifiedAt: modifiedAt,
                isBinary: isRasterCandidate,
                tooLarge: true,
                readOnly: readOnly
            )
        }

        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: resolved.resolvedPath))
        } catch {
            throw WorkspaceFileError.ioFailure(error.localizedDescription)
        }

        let sha = Self.sha256Hex(data)
        if let magicMediaType = Self.rasterImageMediaType(forHeader: data) {
            return WorkspaceFileReadResult(
                path: resolved.normalizedRelative,
                content: "",
                data: data,
                mediaType: magicMediaType,
                sha256: sha,
                sizeBytes: UInt64(data.count),
                modifiedAt: modifiedAt,
                isBinary: true,
                tooLarge: false,
                readOnly: readOnly
            )
        }

        let prefixCount = min(data.count, 8192)
        let hasNulByte = data.prefix(prefixCount).contains(0)
        if hasNulByte {
            let media = (!isSVGExtension ? extensionMediaType : nil) ?? ""
            return WorkspaceFileReadResult(
                path: resolved.normalizedRelative,
                content: "",
                data: media.hasPrefix("image/") ? data : Data(),
                mediaType: media,
                sha256: sha,
                sizeBytes: UInt64(data.count),
                modifiedAt: modifiedAt,
                isBinary: true,
                tooLarge: false,
                readOnly: readOnly
            )
        }
        guard let text = String(data: data, encoding: .utf8) else {
            let media = (!isSVGExtension ? extensionMediaType : nil) ?? ""
            return WorkspaceFileReadResult(
                path: resolved.normalizedRelative,
                content: "",
                data: media.hasPrefix("image/") ? data : Data(),
                mediaType: media,
                sha256: sha,
                sizeBytes: UInt64(data.count),
                modifiedAt: modifiedAt,
                isBinary: true,
                tooLarge: false,
                readOnly: readOnly
            )
        }

        return WorkspaceFileReadResult(
            path: resolved.normalizedRelative,
            content: text,
            data: Data(),
            mediaType: isSVGExtension ? "image/svg+xml" : "",
            sha256: sha,
            sizeBytes: UInt64(data.count),
            modifiedAt: modifiedAt,
            isBinary: false,
            tooLarge: false,
            readOnly: readOnly
        )
    }

    public static func imageMediaType(forPath path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg", "jpe", "jfif": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "icns": return "image/icns"
        default: return nil
        }
    }

    public static func rasterImageMediaType(forHeader data: Data) -> String? {
        let bytes = Array(data.prefix(16))
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
            return "image/png"
        }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 14,
           bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38,
           (bytes[4] == 0x37 || bytes[4] == 0x39), bytes[5] == 0x61,
           data.contains(0) {
            return "image/gif"
        }
        if bytes.count >= 15,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50,
           bytes[12] == 0x56, bytes[13] == 0x50, bytes[14] == 0x38 {
            return "image/webp"
        }
        if bytes.count >= 14,
           bytes[0] == 0x42, bytes[1] == 0x4D,
           bytes[6] == 0x00, bytes[7] == 0x00, bytes[8] == 0x00, bytes[9] == 0x00 {
            return "image/bmp"
        }
        if bytes.count >= 4,
           (bytes[0] == 0x49 && bytes[1] == 0x49 && bytes[2] == 0x2A && bytes[3] == 0x00)
           || (bytes[0] == 0x4D && bytes[1] == 0x4D && bytes[2] == 0x00 && bytes[3] == 0x2A) {
            return "image/tiff"
        }
        if bytes.count >= 8,
           bytes[0] == 0x69, bytes[1] == 0x63, bytes[2] == 0x6E, bytes[3] == 0x73,
           bytes[4] == 0x00 {
            return "image/icns"
        }
        if bytes.count >= 12,
           bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x00,
           bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            let brand = String(bytes: bytes[8..<12], encoding: .ascii) ?? ""
            switch brand {
            case "heic", "heix", "hevc", "hevx":
                return "image/heic"
            case "mif1", "msf1":
                return "image/heif"
            case "avif", "avis":
                return "image/avif"
            default:
                break
            }
        }
        return nil
    }

    public func writeFile(
        workspace: String,
        path: String,
        content: String,
        expectedSHA256: String?
    ) throws -> WorkspaceFileWriteResult {
        let data = Data(content.utf8)
        if data.count > Self.hardMaxBytes {
            throw WorkspaceFileError.tooLarge(size: UInt64(data.count), limit: Self.hardMaxBytes)
        }
        let target = try resolveWritablePath(path, in: workspace)

        let fm = FileManager.default
        var existingPermissions: NSNumber?
        if let existingSHA = try currentDiskSHA256IfExists(at: target.resolvedPath) {
            if let expectedSHA256, !expectedSHA256.isEmpty, existingSHA != expectedSHA256 {
                throw WorkspaceFileError.conflict(actualSHA256: existingSHA)
            }
            existingPermissions = (try? fm.attributesOfItem(atPath: target.resolvedPath)[.posixPermissions]) as? NSNumber
        } else if let expectedSHA256, !expectedSHA256.isEmpty {
            throw WorkspaceFileError.conflict(actualSHA256: "")
        }

        do {
            try data.write(to: URL(fileURLWithPath: target.resolvedPath), options: .atomic)
            if let existingPermissions {
                try? fm.setAttributes([.posixPermissions: existingPermissions], ofItemAtPath: target.resolvedPath)
            }
            let attrs = try fm.attributesOfItem(atPath: target.resolvedPath)
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? UInt64(data.count)
            let modifiedAt = attrs[.modificationDate] as? Date
            return WorkspaceFileWriteResult(
                path: target.normalizedRelative,
                sha256: Self.sha256Hex(data),
                sizeBytes: size,
                modifiedAt: modifiedAt
            )
        } catch let error as WorkspaceFileError {
            throw error
        } catch {
            throw WorkspaceFileError.ioFailure(error.localizedDescription)
        }
    }

    private struct ResolvedWorkspacePath {
        var canonicalRoot: String
        var normalizedRelative: String
        var resolvedPath: String
    }

    private func resolveExistingPath(_ rawPath: String, in workspace: String, allowRoot: Bool) throws -> ResolvedWorkspacePath {
        guard let canonicalRoot = PathTools.canonical(workspace) else {
            throw WorkspaceFileError.notFound
        }
        let normalized = try normalizeRelativePath(rawPath, allowEmpty: allowRoot)
        if normalized.isEmpty {
            return ResolvedWorkspacePath(canonicalRoot: canonicalRoot, normalizedRelative: "", resolvedPath: canonicalRoot)
        }
        let candidate = (canonicalRoot as NSString).appendingPathComponent(normalized)
        var st = stat()
        guard lstat(candidate, &st) == 0 else {
            throw WorkspaceFileError.notFound
        }
        guard let resolved = PathTools.canonical(candidate) else {
            // Broken symlink or unreadable target: if symlink, verify whether its raw link escapes root.
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw WorkspaceFileError.outsideWorkspace
            }
            throw WorkspaceFileError.notFound
        }
        guard isInsideWorkspace(resolved, root: canonicalRoot),
              !containsGitComponent(relativePath(of: resolved, inside: canonicalRoot)) else {
            throw WorkspaceFileError.outsideWorkspace
        }
        return ResolvedWorkspacePath(canonicalRoot: canonicalRoot, normalizedRelative: normalized, resolvedPath: resolved)
    }

    private func resolveWritablePath(_ rawPath: String, in workspace: String) throws -> ResolvedWorkspacePath {
        guard let canonicalRoot = PathTools.canonical(workspace) else {
            throw WorkspaceFileError.notFound
        }
        let normalized = try normalizeRelativePath(rawPath, allowEmpty: false)
        let candidate = (canonicalRoot as NSString).appendingPathComponent(normalized)
        var st = stat()
        if lstat(candidate, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFDIR {
                throw WorkspaceFileError.isDirectory
            }
            guard let resolved = PathTools.canonical(candidate) else {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    throw WorkspaceFileError.outsideWorkspace
                }
                throw WorkspaceFileError.notFound
            }
            guard isInsideWorkspace(resolved, root: canonicalRoot),
                  !containsGitComponent(relativePath(of: resolved, inside: canonicalRoot)) else {
                throw WorkspaceFileError.outsideWorkspace
            }
            var resolvedIsDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved, isDirectory: &resolvedIsDir), resolvedIsDir.boolValue {
                throw WorkspaceFileError.isDirectory
            }
            return ResolvedWorkspacePath(canonicalRoot: canonicalRoot, normalizedRelative: normalized, resolvedPath: resolved)
        }

        // File does not exist yet: verify parent directory exists and resolves inside root.
        let parentRel = (normalized as NSString).deletingLastPathComponent
        let parentCandidate = parentRel.isEmpty || parentRel == "."
            ? canonicalRoot
            : (canonicalRoot as NSString).appendingPathComponent(parentRel)
        guard let parentResolved = PathTools.canonical(parentCandidate) else {
            throw WorkspaceFileError.notFound
        }
        guard isInsideWorkspace(parentResolved, root: canonicalRoot),
              !containsGitComponent(relativePath(of: parentResolved, inside: canonicalRoot)) else {
            throw WorkspaceFileError.outsideWorkspace
        }
        var parentIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentResolved, isDirectory: &parentIsDir), parentIsDir.boolValue else {
            throw WorkspaceFileError.invalidPath
        }
        let fileName = (normalized as NSString).lastPathComponent
        if fileName.lowercased() == ".git" {
            throw WorkspaceFileError.outsideWorkspace
        }
        let targetResolved = (parentResolved as NSString).appendingPathComponent(fileName)
        return ResolvedWorkspacePath(canonicalRoot: canonicalRoot, normalizedRelative: normalized, resolvedPath: targetResolved)
    }

    private func normalizeRelativePath(_ raw: String, allowEmpty: Bool) throws -> String {
        guard !raw.contains("\0") else { throw WorkspaceFileError.invalidPath }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if allowEmpty { return "" }
            throw WorkspaceFileError.invalidPath
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            throw WorkspaceFileError.outsideWorkspace
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var clean: [String] = []
        clean.reserveCapacity(parts.count)
        for (index, part) in parts.enumerated() {
            if part.isEmpty {
                // Allow a trailing slash for directory queries, reject interior empty segments.
                if index == parts.count - 1 { continue }
                throw WorkspaceFileError.invalidPath
            }
            if part == "." || part == ".." {
                throw WorkspaceFileError.outsideWorkspace
            }
            if part.lowercased() == ".git" {
                throw WorkspaceFileError.outsideWorkspace
            }
            clean.append(part)
        }
        if clean.isEmpty {
            if allowEmpty { return "" }
            throw WorkspaceFileError.invalidPath
        }
        return clean.joined(separator: "/")
    }

    private func isInsideWorkspace(_ candidate: String, root: String) -> Bool {
        candidate == root || candidate.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private func relativePath(of candidate: String, inside root: String) -> String {
        guard candidate != root else { return "" }
        let prefix = root == "/" ? "/" : root + "/"
        guard candidate.hasPrefix(prefix) else { return candidate }
        return String(candidate.dropFirst(prefix.count))
    }

    private func containsGitComponent(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0.lowercased() == ".git" }
    }

    private func currentDiskSHA256IfExists(at path: String) throws -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var st = stat()
        guard stat(path, &st) == 0 else {
            throw WorkspaceFileError.ioFailure("stat failed for existing file")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw WorkspaceFileError.notRegularFile
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw WorkspaceFileError.ioFailure(error.localizedDescription)
        }
        return Self.sha256Hex(data)
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
