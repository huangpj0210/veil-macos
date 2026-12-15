import Foundation

/// Checked-in repository configuration at `.veil/project.json` (HOST-04, WS-07).
/// Coexists with `browser` settings read by `VeilSurfaces` (unknown keys ignored).
public struct ProjectConfig: Codable, Sendable, Equatable {
    public struct WorktreeConfig: Codable, Sendable, Equatable {
        public var copyFiles: [String]?
        public var cloneDirs: [String]?
        public var setupScript: String?

        public init(copyFiles: [String]? = nil, cloneDirs: [String]? = nil, setupScript: String? = nil) {
            self.copyFiles = copyFiles
            self.cloneDirs = cloneDirs
            self.setupScript = setupScript
        }
    }

    public struct Defaults: Codable, Sendable, Equatable {
        public var driver: String?
        public var model: String?
        public var runtimeMode: String?
        public var workspaceMode: String?

        public init(driver: String? = nil, model: String? = nil, runtimeMode: String? = nil, workspaceMode: String? = nil) {
            self.driver = driver
            self.model = model
            self.runtimeMode = runtimeMode
            self.workspaceMode = workspaceMode
        }
    }

    public struct Action: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        public var command: String

        public init(id: String, name: String, command: String) {
            self.id = id
            self.name = name
            self.command = command
        }
    }

    public struct BrowserConfig: Codable, Sendable, Equatable {
        public var access: String?

        public init(access: String? = nil) {
            self.access = access
        }
    }

    public var worktree: WorktreeConfig?
    public var defaults: Defaults?
    public var actions: [Action]?
    public var verify: String?
    public var browser: BrowserConfig?
    public var device: BrowserConfig?

    public init(worktree: WorktreeConfig? = nil, defaults: Defaults? = nil, actions: [Action]? = nil, browser: BrowserConfig? = nil) {
        self.worktree = worktree
        self.defaults = defaults
        self.actions = actions
        self.browser = browser
    }

    public static func filePath(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(".veil/project.json")
    }

    public static func load(projectRoot: String) -> ProjectConfig? {
        guard let root = PathTools.canonical(projectRoot) else { return nil }
        let path = filePath(projectRoot: root)
        guard PathTools.canonical(path) == path,
              let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? .max) <= 1_048_576,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(ProjectConfig.self, from: data)
    }

    /// Ensures a declared relative path has no traversal or absolute prefix and
    /// does not escape `root` through symlinks.
    public static func validatedRelativePath(_ raw: String, inside root: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        let normalized = parts.joined(separator: "/")
        guard let canonicalRoot = PathTools.canonical(root) else { return nil }
        let source = (canonicalRoot as NSString).appendingPathComponent(normalized)
        let fm = FileManager.default
        guard fm.fileExists(atPath: source) else { return nil }
        // Reject if any existing component resolves outside the project root.
        guard let resolved = PathTools.canonical(source),
              resolved == canonicalRoot || resolved.hasPrefix(canonicalRoot == "/" ? "/" : canonicalRoot + "/") else {
            return nil
        }
        return normalized
    }
}
