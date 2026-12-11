import Foundation
import SwiftUI

/// Parsed file reference from an inline Markdown code span such as
/// `ConversationView.swift:42` or `docs/README.md#L10-L20`.
public struct MarkdownFileReference: Equatable, Sendable {
    public let path: String
    public let line: Int?

    public init(path: String, line: Int? = nil) {
        self.path = path
        self.line = line
    }
}

/// Sendable MainActor action wrapper stored in SwiftUI Environment without
/// breaking `Equatable` on `MarkdownView` or invalidating descendant `InlineText`
/// nodes when a parent view re-renders with the same logical action identity.
public struct MarkdownFileLinkAction: Equatable, @unchecked Sendable {
    private let token: AnyHashable
    private let handler: @MainActor (MarkdownFileReference) -> Void

    @MainActor
    public init(id: AnyHashable = UUID(), _ handler: @escaping @MainActor (MarkdownFileReference) -> Void) {
        self.token = id
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    @MainActor
    public func callAsFunction(_ reference: MarkdownFileReference) {
        handler(reference)
    }
}

/// Sendable MainActor action wrapper for intercepting HTTP(S) web links.
public struct MarkdownWebLinkAction: Equatable, @unchecked Sendable {
    private let token: AnyHashable
    private let handler: @MainActor (URL) -> Bool

    @MainActor
    public init(id: AnyHashable = UUID(), _ handler: @escaping @MainActor (URL) -> Bool) {
        self.token = id
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    @MainActor
    public func callAsFunction(_ url: URL) -> Bool {
        handler(url)
    }
}

private struct VeilOpenFileLinkKey: EnvironmentKey {
    static let defaultValue: MarkdownFileLinkAction? = nil
}

private struct VeilOpenWebURLKey: EnvironmentKey {
    static let defaultValue: MarkdownWebLinkAction? = nil
}

public extension EnvironmentValues {
    var veilOpenFileLink: MarkdownFileLinkAction? {
        get { self[VeilOpenFileLinkKey.self] }
        set { self[VeilOpenFileLinkKey.self] = newValue }
    }

    var veilOpenWebURL: MarkdownWebLinkAction? {
        get { self[VeilOpenWebURLKey.self] }
        set { self[VeilOpenWebURLKey.self] = newValue }
    }
}

/// Recognizes likely workspace file references inside inline Markdown code
/// spans and resolves clicks to an open diff or local workspace file.
public enum MarkdownFileLinks {
    public static let scheme = "veil-file"

    public struct Resolution: Equatable, Sendable {
        public let diffPath: String?
        public let filePath: String?

        public init(diffPath: String?, filePath: String?) {
            self.diffPath = diffPath
            self.filePath = filePath
        }
    }

    private static let githubLineRegex = try! NSRegularExpression(pattern: #"#L(\d+)(?:-L?\d+)?$"#)
    private static let colonLineRegex = try! NSRegularExpression(pattern: #":(\d+)(?::\d+)?$"#)
    private static let forbiddenChars = CharacterSet(charactersIn: "*?<>|\"';()[]{} \t\r\n")

    private static let knownExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "kts", "rb",
        "sh", "bash", "zsh", "json", "jsonc", "yaml", "yml", "toml", "md", "mdx",
        "proto", "xcstrings", "plist", "sql", "css", "scss", "html", "xml", "txt",
        "pbxproj", "xcconfig", "entitlements", "gradle", "lock", "env",
        "gitignore", "editorconfig", "dockerfile", "svg", "csv", "tsv", "log",
        "png", "jpg", "jpeg", "jpe", "jfif", "gif", "webp", "bmp", "tif", "tiff",
        "heic", "heif", "avif", "ico", "icns"
    ]

    private static let knownExtensionlessNames: Set<String> = [
        "Makefile", "Dockerfile", "Procfile", "Gemfile", "Podfile",
        "Package", "README", "LICENSE", "CHANGELOG", "AGENTS", "CLAUDE",
        ".gitignore", ".editorconfig", ".env", ".gitattributes"
    ]

    /// Pure O(1) heuristic parser: never inspects the filesystem.
    public static func parseCandidate(_ span: String) -> MarkdownFileReference? {
        var raw = span.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 260 else { return nil }
        guard raw.rangeOfCharacter(from: forbiddenChars) == nil else { return nil }
        guard !raw.contains("://"), !raw.lowercased().hasPrefix("mailto:") else { return nil }
        guard !raw.hasPrefix("-"), !raw.hasPrefix("@"), !raw.hasPrefix("$"), !raw.hasPrefix("#") else {
            return nil
        }

        var line: Int?
        if let stripped = stripLineSuffix(githubLineRegex, from: raw) {
            raw = stripped.path
            line = stripped.line
        } else if let stripped = stripLineSuffix(colonLineRegex, from: raw) {
            raw = stripped.path
            line = stripped.line
        }

        if raw.hasPrefix("./") {
            raw = String(raw.dropFirst(2))
        }
        guard !raw.isEmpty, !raw.hasSuffix("/"), !raw.contains("//") else { return nil }

        let segments = raw.dropFirst(raw.hasPrefix("/") ? 1 : 0).split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return nil }
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != ".." else { return nil }
        }

        let containsSlash = raw.dropFirst(raw.hasPrefix("/") ? 1 : 0).contains("/")
        let lastComponent = String(segments.last!)
        let ext = fileExtension(of: lastComponent)

        if containsSlash {
            let validExt = !ext.isEmpty && ext.count <= 16 && ext.contains(where: \.isLetter)
            guard validExt || knownExtensionlessNames.contains(lastComponent) else { return nil }
        } else {
            let matchesExt = !ext.isEmpty && knownExtensions.contains(ext.lowercased())
            guard matchesExt || knownExtensionlessNames.contains(lastComponent) else { return nil }
        }

        return MarkdownFileReference(path: raw, line: line)
    }

    public static func url(for reference: MarkdownFileReference) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "open"
        var items = [URLQueryItem(name: "path", value: reference.path)]
        if let line = reference.line, line > 0 {
            items.append(URLQueryItem(name: "line", value: String(line)))
        }
        components.queryItems = items
        return components.url
    }

    public static func parseURL(_ url: URL) -> MarkdownFileReference? {
        guard url.scheme == scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawPath = components.queryItems?.first(where: { $0.name == "path" })?.value,
              !rawPath.isEmpty else {
            return nil
        }
        let line = components.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        return MarkdownFileReference(path: rawPath, line: line)
    }

    /// Prefers an in-thread diff entry when the referenced file was modified,
    /// otherwise resolves to an existing file on disk inside the workspace.
    public static func resolve(
        _ reference: MarkdownFileReference,
        workspaceRoot: String?,
        changedPaths: [String],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Resolution {
        let rel = ActivityPathFormatter.relative(reference.path, workspaceRoot: workspaceRoot)
        for changed in changedPaths {
            let changedRel = ActivityPathFormatter.relative(changed, workspaceRoot: workspaceRoot)
            if changed == reference.path
                || changed == rel
                || changedRel == rel
                || changed.hasSuffix("/" + rel)
                || rel.hasSuffix("/" + changedRel) {
                return Resolution(diffPath: changed, filePath: nil)
            }
        }

        if reference.path.hasPrefix("/") {
            if fileExists(reference.path) {
                return Resolution(diffPath: nil, filePath: reference.path)
            }
            return Resolution(diffPath: nil, filePath: nil)
        }

        if reference.path.hasPrefix("~/") {
            let expanded = (NSHomeDirectory() as NSString).appendingPathComponent(String(reference.path.dropFirst(2)))
            if fileExists(expanded) {
                return Resolution(diffPath: nil, filePath: expanded)
            }
            return Resolution(diffPath: nil, filePath: nil)
        }

        if let root = ActivityPathFormatter.normalizedRoot(workspaceRoot) {
            let candidate = (root as NSString).appendingPathComponent(reference.path)
            if fileExists(candidate) {
                return Resolution(diffPath: nil, filePath: candidate)
            }
        }

        return Resolution(diffPath: nil, filePath: nil)
    }

    private static func stripLineSuffix(_ regex: NSRegularExpression, from text: String) -> (path: String, line: Int?)? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.range.location > 0 else {
            return nil
        }
        let lineText = ns.substring(with: match.range(at: 1))
        let prefix = ns.substring(to: match.range.location)
        return (prefix, Int(lineText).flatMap { $0 > 0 ? $0 : nil })
    }

    private static func fileExtension(of filename: String) -> String {
        guard let dot = filename.lastIndex(of: "."), dot != filename.startIndex else {
            return ""
        }
        let ext = filename[filename.index(after: dot)...]
        return ext.isEmpty ? "" : String(ext)
    }
}
