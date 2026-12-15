import Darwin
import Foundation
import VeilSystem

public struct RepositoryInfo: Sendable, Equatable {
    public var isRepository: Bool
    public var root: String?
    public var currentBranch: String?
    public var defaultBranch: String?
    public var remoteURL: String?
    public var hasCommits: Bool
}

public struct DiffStats: Sendable, Equatable {
    public var files: Int
    public var additions: Int
    public var deletions: Int
}

public struct FileFingerprint: Sendable, Equatable {
    public var size: Int64
    public var mtimeSec: Int
    public var mtimeNsec: Int
    public var inode: UInt64
    public var mode: UInt16
}

/// Worktrees, checkpoints and project inspection (§9.2, §9.3).
public struct WorkspaceService: Sendable {
    public let git: GitClient
    /// Identity for checkpoint commits; they live under hidden refs only.
    static let checkpointIdentity = ["GIT_AUTHOR_NAME": "Veil", "GIT_AUTHOR_EMAIL": "checkpoint@veildawn.com",
                                     "GIT_COMMITTER_NAME": "Veil", "GIT_COMMITTER_EMAIL": "checkpoint@veildawn.com"]

    public init(git: GitClient) { self.git = git }

    public func inspect(_ path: String) async -> RepositoryInfo {
        guard let root = await git.value(["rev-parse", "--show-toplevel"], in: path) else {
            return RepositoryInfo(isRepository: false, hasCommits: false)
        }
        let head = await git.value(["rev-parse", "--verify", "--quiet", "HEAD"], in: path)
        let branch = await git.value(["symbolic-ref", "--quiet", "--short", "HEAD"], in: path)
        var defaultBranch = await git.value(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], in: path)
            .map { $0.hasPrefix("origin/") ? String($0.dropFirst("origin/".count)) : $0 }
        if defaultBranch == nil {
            for candidate in ["main", "master"] where await git.value(["rev-parse", "--verify", "--quiet", "refs/heads/\(candidate)"], in: path) != nil {
                defaultBranch = candidate
                break
            }
        }
        let remote = await git.value(["remote", "get-url", "origin"], in: path).map(PathTools.redactRemote)
        return RepositoryInfo(isRepository: true, root: PathTools.canonical(root) ?? root, currentBranch: branch, defaultBranch: defaultBranch ?? branch,
                              remoteURL: remote, hasCommits: head != nil)
    }

    /// Lists local and remote branches available as worktree baselines.
    public func listBranches(in projectRoot: String) async -> (branches: [String], current: String?, defaultBranch: String?) {
        let info = await inspect(projectRoot)
        guard info.isRepository else { return ([], nil, nil) }
        var seen: Set<String> = []
        var branches: [String] = []
        if let raw = try? await git.run(["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads", "refs/remotes"], in: projectRoot, readOnly: true) {
            for line in raw.split(whereSeparator: \.isNewline) {
                let name = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty,
                      name != "origin/HEAD",
                      !name.hasSuffix("/HEAD"),
                      !name.hasPrefix("veil/"),
                      !name.hasPrefix("refs/veil/"),
                      seen.insert(name).inserted else { continue }
                branches.append(name)
            }
        }
        return (branches, info.currentBranch, info.defaultBranch)
    }

    /// `git worktree add -b <branch> <path>` from `baseBranch` (or the project's
    /// current HEAD when omitted), then clones `.env*` and `.worktreeinclude`
    /// entries into the new tree.
    public func createWorktree(projectRoot: String, path: String, branch: String, baseBranch: String? = nil) async throws {
        guard !branch.isEmpty, !branch.hasPrefix("-") else {
            throw GitError(step: "worktree", exitCode: 128, detail: "invalid branch")
        }
        let baseRef: String
        if let baseBranch, !baseBranch.isEmpty {
            guard !baseBranch.hasPrefix("-"),
                  !baseBranch.contains(".."),
                  !baseBranch.contains(where: { $0.isWhitespace || $0.isNewline }),
                  await git.value(["rev-parse", "--verify", "--quiet", baseBranch], in: projectRoot) != nil else {
                throw GitError(step: "worktree", exitCode: 128, detail: "invalid base branch")
            }
            baseRef = baseBranch
        } else {
            baseRef = "HEAD"
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try await git.run(["worktree", "add", "-b", branch, "--", path, baseRef], in: projectRoot)
        _ = try? copyWorktreeExtras(projectRoot: projectRoot, worktreePath: path)
    }

    /// Fork an isolated task from the parent's current working tree. The
    /// synthetic snapshot stays hidden, never in the new branch's ancestry.
    /// Only the child's new worktree is touched. Never re-restore over edits.
    public func createDelegatedWorktree(parent: String, path: String, branch: String, thread: String) async throws -> String {
        let ref = "refs/veil/checkpoints/\(thread)/0000-parent"
        let marker = ref + "-ready"
        guard !branch.isEmpty, !branch.hasPrefix("-"), !thread.contains("/"), !thread.contains("..") else {
            throw GitError(step: "worktree", exitCode: 128, detail: "invalid branch")
        }
        if FileManager.default.fileExists(atPath: path) {
            guard await currentBranch(workspace: path) == branch,
                  let base = await git.value(["rev-parse", "--verify", marker], in: parent) else {
                throw GitError(step: "worktree", exitCode: 128, detail: "incomplete delegation")
            }
            return base
        }
        let head = try await git.run(["rev-parse", "--verify", "HEAD"], in: parent).trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = try await captureCheckpoint(workspace: parent, ref: ref, parent: head)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try await git.run(["-c", "core.hooksPath=/dev/null", "worktree", "add", "-b", branch, "--", path, head], in: parent)
        // Empty repositories with an initial commit have no "." pathspec.
        // If the trees match, worktree add has already populated everything.
        let baseTree = try await git.run(["rev-parse", head + "^{tree}"], in: parent, readOnly: true)
        let targetTree = try await git.run(["rev-parse", snapshot + "^{tree}"], in: parent, readOnly: true)
        if baseTree != targetTree {
            try await git.run(["restore", "--worktree", "--source", snapshot, "--", "."], in: path)
        }
        try await git.run(["update-ref", marker, snapshot], in: parent)
        return snapshot
    }

    /// Clones root `.env` / `.env.*` (except `.env.example`), `.worktreeinclude`
    /// entries, and `.veil/project.json` `worktree.copyFiles` / `worktree.cloneDirs`
    /// into the new worktree using APFS `clonefile(2)` with CopyItem fallback.
    @discardableResult
    public func copyWorktreeExtras(projectRoot: String, worktreePath: String) throws -> [String] {
        let fm = FileManager.default
        var candidates: [String] = []
        if let rootEntries = try? fm.contentsOfDirectory(atPath: projectRoot) {
            for entry in rootEntries.sorted() {
                if (entry == ".env" || entry.hasPrefix(".env.")), entry != ".env.example", !entry.hasSuffix(".example") {
                    candidates.append(entry)
                }
            }
        }
        let includeFile = (projectRoot as NSString).appendingPathComponent(".worktreeinclude")
        // The file lives in the workspace, so confirm it is a regular file
        // before reading: a FIFO would block the read forever.
        var includeStat = stat()
        let includeIsRegular = lstat(includeFile, &includeStat) == 0 && (includeStat.st_mode & S_IFMT) == S_IFREG
        if includeIsRegular, let rawInclude = try? String(contentsOfFile: includeFile, encoding: .utf8) {
            for line in rawInclude.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("/") else { continue }
                let parts = trimmed.split(separator: "/")
                guard !parts.contains("..") else { continue }
                candidates.append(trimmed)
            }
        }
        if let config = ProjectConfig.load(projectRoot: projectRoot)?.worktree {
            for raw in (config.copyFiles ?? []) + (config.cloneDirs ?? []) {
                if let valid = ProjectConfig.validatedRelativePath(raw, inside: projectRoot) {
                    candidates.append(valid)
                }
            }
        }
        let canonicalRoot = PathTools.canonical(projectRoot) ?? projectRoot
        let canonicalWorktree = PathTools.canonical(worktreePath) ?? worktreePath
        var seen: Set<String> = []
        var copied: [String] = []
        for relative in candidates where seen.insert(relative).inserted {
            let source = (projectRoot as NSString).appendingPathComponent(relative)
            let destination = (worktreePath as NSString).appendingPathComponent(relative)
            guard fm.fileExists(atPath: source), !fm.fileExists(atPath: destination) else { continue }
            guard let resolved = PathTools.canonical(source),
                  resolved == canonicalRoot || resolved.hasPrefix(canonicalRoot == "/" ? "/" : canonicalRoot + "/") else {
                continue
            }
            let destParent = (destination as NSString).deletingLastPathComponent
            if fm.fileExists(atPath: destParent) {
                guard let resolvedDestParent = PathTools.canonical(destParent),
                      resolvedDestParent == canonicalWorktree || resolvedDestParent.hasPrefix(canonicalWorktree == "/" ? "/" : canonicalWorktree + "/") else {
                    continue
                }
            }
            try cloneEntry(from: source, to: destination, insideCanonicalRoot: canonicalRoot, insideWorktree: canonicalWorktree)
            copied.append(relative)
        }
        return copied
    }

    private func cloneEntry(from source: String, to destination: String, insideCanonicalRoot canonicalRoot: String, insideWorktree canonicalWorktree: String) throws {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: source)
        let kind = attrs[.type] as? FileAttributeType
        let destParent = (destination as NSString).deletingLastPathComponent
        if fm.fileExists(atPath: destParent) {
            guard let resolvedParent = PathTools.canonical(destParent),
                  resolvedParent == canonicalWorktree || resolvedParent.hasPrefix(canonicalWorktree == "/" ? "/" : canonicalWorktree + "/") else {
                return
            }
        }
        if kind == .typeSymbolicLink {
            guard let resolved = PathTools.canonical(source),
                  resolved == canonicalRoot || resolved.hasPrefix(canonicalRoot == "/" ? "/" : canonicalRoot + "/") else {
                return
            }
            let target = try fm.destinationOfSymbolicLink(atPath: source)
            // Do not copy an absolute symlink pointing back into the primary checkout.
            if target.hasPrefix("/") {
                let targetCanonical = PathTools.canonical(target) ?? target
                if targetCanonical == canonicalRoot || targetCanonical.hasPrefix(canonicalRoot == "/" ? "/" : canonicalRoot + "/") {
                    return
                }
            }
            try fm.createDirectory(atPath: destParent, withIntermediateDirectories: true)
            guard let createdParent = PathTools.canonical(destParent),
                  createdParent == canonicalWorktree || createdParent.hasPrefix(canonicalWorktree == "/" ? "/" : canonicalWorktree + "/") else {
                return
            }
            try fm.createSymbolicLink(atPath: destination, withDestinationPath: target)
            return
        }
        if kind == .typeDirectory {
            try fm.createDirectory(atPath: destination, withIntermediateDirectories: true)
            guard let createdDir = PathTools.canonical(destination),
                  createdDir == canonicalWorktree || createdDir.hasPrefix(canonicalWorktree == "/" ? "/" : canonicalWorktree + "/") else {
                return
            }
            for child in try fm.contentsOfDirectory(atPath: source).sorted() {
                try cloneEntry(
                    from: (source as NSString).appendingPathComponent(child),
                    to: (destination as NSString).appendingPathComponent(child),
                    insideCanonicalRoot: canonicalRoot,
                    insideWorktree: canonicalWorktree
                )
            }
            return
        }
        try fm.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        guard let createdParent = PathTools.canonical(destParent),
              createdParent == canonicalWorktree || createdParent.hasPrefix(canonicalWorktree == "/" ? "/" : canonicalWorktree + "/") else {
            return
        }
        if clonefile(source, destination, UInt32(CLONE_NOFOLLOW)) != 0 {
            try fm.copyItem(atPath: source, toPath: destination)
        }
    }

    /// Runs `worktree.setupScript` from `.veil/project.json` in the prepared worktree (HOST-04, WS-07).
    @discardableResult
    public func runWorktreeSetupScript(projectRoot: String, worktreePath: String, environment: [String: String],
                                       timeout: Duration = .seconds(120),
                                       onStart: (@Sendable (ProcessStamp) -> Void)? = nil,
                                       onExit: (@Sendable (ProcessStamp) -> Void)? = nil) async throws -> CommandOutput? {
        guard let script = ProjectConfig.load(projectRoot: projectRoot)?.worktree?.setupScript?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !script.isEmpty else {
            return nil
        }
        let output = try await CommandRunner.run("/bin/zsh", ["-lc", script], environment: environment,
                                                 directory: worktreePath, timeout: timeout,
                                                 onStart: onStart, onExit: onExit)
        guard output.succeeded else {
            let detail = output.stderr.split(separator: "\n").last.map(String.init) ?? (output.timedOut ? "timeout" : "")
            throw GitError(step: "setup", exitCode: output.exitCode, detail: detail)
        }
        return output
    }

    public func createScratch(path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    /// Workspace-relative file paths matching a query, for `@file` completion
    /// (THR-04). Tracked and untracked-but-not-ignored files in repositories;
    /// a shallow walk elsewhere. Hidden directories never surface. Matching is
    /// a case-insensitive substring; hits in the file name sort before hits in
    /// the directory part, shorter paths first.
    public func findFiles(workspace: String, query: String, limit: Int) async -> [String] {
        var candidates: [String] = []
        if let root = await git.value(["rev-parse", "--show-toplevel"], in: workspace), PathTools.canonical(root) == PathTools.canonical(workspace) {
            // `-z` is the only unambiguous ls-files format: newline-separated output
            // still C-quotes control characters and double quotes even with core.quotepath=false.
            let listed = (try? await git.run(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], in: workspace,
                                             readOnly: true, timeout: .seconds(20))) ?? ""
            candidates = listed.split(separator: "\0").map(String.init)
        } else {
            candidates = Self.walk(workspace, depth: 6, limit: 2000)
        }
        let needle = query.lowercased()
        let matched = needle.isEmpty ? candidates : candidates.filter { $0.lowercased().contains(needle) }
        let ranked = matched.sorted { a, b in
            let an = (a as NSString).lastPathComponent.lowercased().contains(needle) && !needle.isEmpty
            let bn = (b as NSString).lastPathComponent.lowercased().contains(needle) && !needle.isEmpty
            if an != bn { return an }
            if a.count != b.count { return a.count < b.count }
            return a < b
        }
        return Array(ranked.prefix(max(1, limit)))
    }

    /// Breadth-first walk for workspaces that are not repositories: files only,
    /// hidden directories skipped, symlinks not followed. The scan itself is bounded:
    /// completion must not enumerate an unbounded home directory on every keystroke.
    private static func walk(_ root: String, depth: Int, limit: Int) -> [String] {
        let scanLimit = 10_000
        let normalizedRoot = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
        let prefixDrop = normalizedRoot == "/" ? 1 : normalizedRoot.count + 1
        var result: [String] = []
        var queue: [(String, Int)] = [(normalizedRoot, 0)]
        var queueIndex = 0
        var scannedEntries = 0
        let fm = FileManager.default
        while queueIndex < queue.count {
            if Task.isCancelled { return result }
            let (dir, level) = queue[queueIndex]
            queueIndex += 1
            guard level <= depth, result.count < limit else { break }
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries.sorted() {
                scannedEntries += 1
                guard scannedEntries <= scanLimit else { return result }
                if scannedEntries % 64 == 0, Task.isCancelled { return result }
                let hidden = entry.hasPrefix(".")
                // `.git` is internals even when it is a worktree pointer file (THR-04).
                guard entry != ".git" else { continue }
                let full = (dir as NSString).appendingPathComponent(entry)
                guard let attributes = try? fm.attributesOfItem(atPath: full),
                      let kind = attributes[.type] as? FileAttributeType else { continue }
                if kind == .typeSymbolicLink { continue }
                if kind == .typeDirectory {
                    guard !hidden, entry != "node_modules", entry != "DerivedData", (level + 1) <= depth else { continue }
                    queue.append((full, level + 1))
                } else if kind == .typeRegular {
                    result.append(String(full.dropFirst(prefixDrop)))
                    if result.count >= limit { break }
                }
            }
        }
        return result
    }

    /// The branch HEAD is on, or the literal "HEAD" when detached; nil when
    /// the workspace is not a repository or has no commits yet.
    public func currentBranch(workspace: String) async -> String? {
        await git.value(["rev-parse", "--abbrev-ref", "HEAD"], in: workspace)
    }

    /// Snapshots the whole working tree (respecting .gitignore) into a commit
    /// under a hidden ref, using a temporary index so the user's staging area
    /// and branches are untouched. Returns the commit id.
    public func captureCheckpoint(workspace: String, ref: String, parent: String?) async throws -> String {
        guard !ref.isEmpty, !ref.hasPrefix("-") else {
            throw GitError(step: "update-ref", exitCode: 128, detail: "invalid ref")
        }
        let tree = try await snapshotTree(workspace: workspace)
        var arguments = ["commit-tree", tree, "-m", "veil checkpoint \(ref)"]
        if let parent { arguments += ["-p", parent] }
        let commit = try await git.run(arguments, in: workspace, extraEnvironment: Self.checkpointIdentity).trimmingCharacters(in: .whitespacesAndNewlines)
        try await git.run(["update-ref", "--", ref, commit], in: workspace)
        return commit
    }

    public func diffStats(workspace: String, from base: String, to target: String, paths: [String]? = nil) async throws -> DiffStats {
        try await diffOverview(workspace: workspace, from: base, to: target, paths: paths).stats
    }

    /// Reuse the same NUL-delimited records for counts and the WS-10 overlap radar.
    public func diffOverview(workspace: String, from base: String, to target: String,
                             paths: [String]? = nil) async throws -> (stats: DiffStats, paths: [String]) {
        guard !base.hasPrefix("-"), !target.hasPrefix("-") else {
            throw GitError(step: "diff", exitCode: 128, detail: "invalid revision")
        }
        let unique = Array(Set((paths ?? []).filter { !$0.isEmpty })).sorted()
        var stats = DiffStats(files: 0, additions: 0, deletions: 0)
        var files = [String]()
        let end = paths == nil ? 1 : unique.count
        for start in stride(from: 0, to: end, by: 200) {
            let chunk = unique[start..<min(start + 200, unique.count)]
            let args = ["diff", "--numstat", "--no-renames", "-z", "--end-of-options", base, target, "--"]
                + chunk.map { ":(literal)\($0)" }
            let output = try await git.run(args, in: workspace, readOnly: true)
            for record in output.split(separator: "\0") where !record.isEmpty {
                let columns = record.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard columns.count == 3 else { continue }
                stats.files += 1
                stats.additions += Int(columns[0]) ?? 0
                stats.deletions += Int(columns[1]) ?? 0
                files.append(String(columns[2]))
            }
        }
        return (stats, files)
    }

    public func worktreeFingerprints(workspace: String) async throws -> [String: FileFingerprint] {
        let output = try await git.run(["ls-files", "--cached", "--others", "--exclude-standard", "-z"],
                                       in: workspace, readOnly: true, timeout: .seconds(15))
        var fingerprints: [String: FileFingerprint] = [:]
        for rawPath in output.split(separator: "\0") where !rawPath.isEmpty {
            let path = String(rawPath)
            let full = (workspace as NSString).appendingPathComponent(path)
            var st = stat()
            guard lstat(full, &st) == 0 else { continue }
            fingerprints[path] = FileFingerprint(
                size: Int64(st.st_size),
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                inode: st.st_ino,
                mode: st.st_mode
            )
        }
        return fingerprints
    }

    /// Computes diff statistics between `base` and the live working tree without
    /// writing loose objects to `.git/objects` or touching `.git/index`.
    public func liveDiffStats(workspace: String, from base: String, paths: [String]? = nil) async throws -> DiffStats {
        guard !base.hasPrefix("-"), !base.isEmpty else {
            throw GitError(step: "diff", exitCode: 128, detail: "invalid revision")
        }
        let scopedPaths: [String]?
        if let paths {
            let unique = Array(Set(paths.filter { !$0.isEmpty })).sorted()
            guard !unique.isEmpty else { return DiffStats(files: 0, additions: 0, deletions: 0) }
            scopedPaths = unique
        } else {
            scopedPaths = nil
        }

        let index = (NSTemporaryDirectory() as NSString).appendingPathComponent("veil-live-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: index) }
        let env = ["GIT_INDEX_FILE": index]
        try await git.run(["read-tree", base], in: workspace, extraEnvironment: env, readOnly: true, timeout: .seconds(15))

        var stats = DiffStats(files: 0, additions: 0, deletions: 0)
        if let scopedPaths {
            var seen: Set<String> = []
            for start in stride(from: 0, to: scopedPaths.count, by: 200) {
                let pathspecs = scopedPaths[start..<min(start + 200, scopedPaths.count)].map { ":(literal)\($0)" }
                let output = try await git.run(
                    ["diff", "--numstat", "--no-renames", "-z", "--end-of-options", base, "--"] + pathspecs,
                    in: workspace, extraEnvironment: env, readOnly: true, timeout: .seconds(15)
                )
                for record in output.split(separator: "\0") where !record.isEmpty {
                    let columns = record.split(separator: "\t", maxSplits: 2)
                    guard columns.count == 3, seen.insert(String(columns[2])).inserted else { continue }
                    stats.files += 1
                    stats.additions += Int(columns[0]) ?? 0
                    stats.deletions += Int(columns[1]) ?? 0
                }
                let untracked = try await git.run(
                    ["ls-files", "--others", "--exclude-standard", "-z", "--"] + pathspecs,
                    in: workspace, extraEnvironment: env, readOnly: true, timeout: .seconds(15)
                )
                for rawPath in untracked.split(separator: "\0") where !rawPath.isEmpty {
                    let path = String(rawPath)
                    guard seen.insert(path).inserted else { continue }
                    let full = (workspace as NSString).appendingPathComponent(path)
                    stats.files += 1
                    stats.additions += Self.countNewFileLines(atPath: full)
                }
            }
            return stats
        }

        let output = try await git.run(["diff", "--numstat", "--no-renames", "-z", "--end-of-options", base],
                                       in: workspace, extraEnvironment: env, readOnly: true, timeout: .seconds(15))
        for record in output.split(separator: "\0") where !record.isEmpty {
            let columns = record.split(separator: "\t", maxSplits: 2)
            guard columns.count == 3 else { continue }
            stats.files += 1
            stats.additions += Int(columns[0]) ?? 0
            stats.deletions += Int(columns[1]) ?? 0
        }
        let untracked = try await git.run(["ls-files", "--others", "--exclude-standard", "-z"],
                                          in: workspace, extraEnvironment: env, readOnly: true, timeout: .seconds(15))
        for rawPath in untracked.split(separator: "\0") where !rawPath.isEmpty {
            let full = (workspace as NSString).appendingPathComponent(String(rawPath))
            stats.files += 1
            stats.additions += Self.countNewFileLines(atPath: full)
        }
        return stats
    }

    private static func countNewFileLines(atPath path: String) -> Int {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK { return 1 }
        guard fileType == S_IFREG, st.st_size > 0, st.st_size <= 16 * 1024 * 1024 else { return 0 }
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }

        var buffer = [UInt8](repeating: 0, count: 65_536)
        var totalRead = 0
        var newlines = 0
        var lastByte: UInt8 = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress!, ptr.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return 0
            }
            if count == 0 { break }
            let previousTotal = totalRead
            totalRead += count
            lastByte = buffer[count - 1]
            if previousTotal < 8_000 {
                let probeEnd = min(count, 8_000 - previousTotal)
                if buffer[..<probeEnd].contains(0) { return 0 }
            }
            for byte in buffer[..<count] where byte == 0x0A {
                newlines += 1
            }
        }
        return totalRead == 0 ? 0 : newlines + (lastByte == 0x0A ? 0 : 1)
    }

    public func checkpointRefs(workspace: String, thread: String) async throws -> [String] {
        try await git.run(["for-each-ref", "--format=%(refname)", "refs/veil/checkpoints/\(thread)/"], in: workspace, readOnly: true)
            .split(separator: "\n").map(String.init)
    }

    private struct RestorePlan {
        var canonicalRoot: String
        var targetTree: String
        var targetFiles: Set<String>
        var safetyTree: String
        var safetyFiles: Set<String>
        var conflictingManagedDirs: [String]
    }

    /// Validates that restoring `targetRef` will not collide with unmanaged or
    /// `.gitignore`d files on disk before modifying any provider state or files.
    public func validateRestoreCheckpoint(workspace: String, targetRef: String) async throws {
        _ = try await prepareRestore(workspace: workspace, targetRef: targetRef)
    }

    /// Restores the workspace tree to `targetRef` after capturing a safety
    /// checkpoint at `undoRef` (§9.3). Leaves `.gitignore`d files, `HEAD`, and
    /// the user's `.git/index` untouched.
    @discardableResult
    public func restoreCheckpoint(workspace: String, targetRef: String, undoRef: String) async throws -> String {
        guard !targetRef.isEmpty, !targetRef.hasPrefix("-"),
              !undoRef.isEmpty, !undoRef.hasPrefix("-") else {
            throw GitError(step: "restore", exitCode: 128, detail: "invalid ref")
        }
        let plan = try await prepareRestore(workspace: workspace, targetRef: targetRef)

        let safetyCommit = try await git.run(
            ["commit-tree", plan.safetyTree, "-m", "veil checkpoint \(undoRef)"],
            in: workspace,
            extraEnvironment: Self.checkpointIdentity
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        try await git.run(["update-ref", "--", undoRef, safetyCommit], in: workspace)

        let canonicalRoot = plan.canonicalRoot
        // Remove obsolete managed files and conflicting directories BEFORE checkout-index
        // so file <-> directory swaps never delete newly restored paths.
        for relative in plan.safetyFiles.sorted() where !plan.targetFiles.contains(relative) {
            let full = (canonicalRoot as NSString).appendingPathComponent(relative)
            var info = stat()
            if lstat(full, &info) == 0, (info.st_mode & S_IFMT) != S_IFDIR {
                guard Darwin.unlink(full) == 0 else {
                    throw GitError(step: "restore", exitCode: errno, detail: "failed to remove \(relative)")
                }
                pruneEmptyParents(of: full, inside: canonicalRoot)
            }
        }
        for relative in plan.conflictingManagedDirs.sorted(by: { $0.count > $1.count }) {
            let full = (canonicalRoot as NSString).appendingPathComponent(relative)
            var info = stat()
            if lstat(full, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else { continue }
                try removeEmptyDirectoryTree(at: full, relative: relative)
            }
            pruneEmptyParents(of: full, inside: canonicalRoot)
        }

        let tempIndex = FileManager.default.temporaryDirectory
            .appendingPathComponent("veil-restore-index-\(UUID().uuidString)")
            .path
        defer { try? FileManager.default.removeItem(atPath: tempIndex) }

        try await git.run(["read-tree", plan.targetTree], in: workspace, extraEnvironment: ["GIT_INDEX_FILE": tempIndex])
        if !plan.targetFiles.isEmpty {
            try await git.run(["checkout-index", "-a", "-f"], in: workspace, extraEnvironment: ["GIT_INDEX_FILE": tempIndex])
        }
        return safetyCommit
    }

    private func prepareRestore(workspace: String, targetRef: String) async throws -> RestorePlan {
        guard !targetRef.isEmpty, !targetRef.hasPrefix("-") else {
            throw GitError(step: "restore", exitCode: 128, detail: "invalid ref")
        }
        let targetTree = try await git.run(["rev-parse", "--verify", "--quiet", "\(targetRef)^{tree}"], in: workspace, readOnly: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let targetOutput = try await git.run(["ls-tree", "-r", "-z", targetTree], in: workspace, readOnly: true)
        let targetFiles = Set(Self.nonSubmodulePaths(fromLsTreeZ: targetOutput))

        var targetDirs: Set<String> = []
        for file in targetFiles {
            var current = (file as NSString).deletingLastPathComponent
            while !current.isEmpty, current != "." {
                if !targetDirs.insert(current).inserted { break }
                current = (current as NSString).deletingLastPathComponent
            }
        }

        let safetyTree = try await snapshotTree(workspace: workspace)
        let safetyOutput = try await git.run(["ls-tree", "-r", "-z", "--name-only", safetyTree], in: workspace, readOnly: true)
        let safetyFiles = Set(safetyOutput.split(separator: "\0").map(String.init).filter { !$0.isEmpty })
        let canonicalRoot = PathTools.canonical(workspace) ?? workspace

        var lazyLowercaseIndex: [String: [String]]?
        func isBackedUp(_ relative: String, stat info: stat) -> Bool {
            if safetyFiles.contains(relative) { return true }
            let index: [String: [String]]
            if let existing = lazyLowercaseIndex {
                index = existing
            } else {
                var built: [String: [String]] = [:]
                for path in safetyFiles {
                    built[path.lowercased(), default: []].append(path)
                }
                lazyLowercaseIndex = built
                index = built
            }
            guard let candidates = index[relative.lowercased()] else { return false }
            for candidate in candidates {
                let candidatePath = (canonicalRoot as NSString).appendingPathComponent(candidate)
                var candidateStat = stat()
                if lstat(candidatePath, &candidateStat) == 0,
                   candidateStat.st_dev == info.st_dev,
                   candidateStat.st_ino == info.st_ino {
                    return true
                }
            }
            return false
        }

        func inspectPath(_ fullPath: String, relative: String) throws -> stat? {
            var info = stat()
            if lstat(fullPath, &info) == 0 { return info }
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw GitError(step: "restore", exitCode: code, detail: "cannot inspect \(relative)")
        }

        func verifyDirectoryTreeContainsOnlyBackedUpFiles(_ dirPath: String, relativeDir: String) throws {
            let entries: [String]
            do {
                entries = try FileManager.default.contentsOfDirectory(atPath: dirPath).sorted()
            } catch {
                throw GitError(step: "restore", exitCode: 1, detail: "path conflict: \(relativeDir)")
            }
            for entry in entries {
                let childRel = "\(relativeDir)/\(entry)"
                if entry == ".git" {
                    throw GitError(step: "restore", exitCode: 1, detail: "path conflict: \(childRel)")
                }
                let childFull = (dirPath as NSString).appendingPathComponent(entry)
                guard let childStat = try inspectPath(childFull, relative: childRel) else {
                    throw GitError(step: "restore", exitCode: 1, detail: "path conflict: \(childRel)")
                }
                if (childStat.st_mode & S_IFMT) == S_IFDIR {
                    try verifyDirectoryTreeContainsOnlyBackedUpFiles(childFull, relativeDir: childRel)
                } else if !isBackedUp(childRel, stat: childStat) {
                    throw GitError(step: "restore", exitCode: 1, detail: "path conflict: \(childRel)")
                }
            }
        }

        for dir in targetDirs.sorted() {
            let full = (canonicalRoot as NSString).appendingPathComponent(dir)
            if let info = try inspectPath(full, relative: dir), (info.st_mode & S_IFMT) != S_IFDIR {
                if !isBackedUp(dir, stat: info) {
                    throw GitError(step: "restore", exitCode: 1, detail: "path conflict: \(dir)")
                }
            }
        }

        var conflictingManagedDirs: [String] = []
        for file in targetFiles.sorted() {
            let full = (canonicalRoot as NSString).appendingPathComponent(file)
            guard let info = try inspectPath(full, relative: file) else { continue }
            if (info.st_mode & S_IFMT) == S_IFDIR {
                try verifyDirectoryTreeContainsOnlyBackedUpFiles(full, relativeDir: file)
                conflictingManagedDirs.append(file)
            } else if !isBackedUp(file, stat: info) {
                throw GitError(step: "restore", exitCode: 1, detail: "path conflict: \(file)")
            }
        }

        return RestorePlan(
            canonicalRoot: canonicalRoot,
            targetTree: targetTree,
            targetFiles: targetFiles,
            safetyTree: safetyTree,
            safetyFiles: safetyFiles,
            conflictingManagedDirs: conflictingManagedDirs
        )
    }

    private static func nonSubmodulePaths(fromLsTreeZ output: String) -> [String] {
        var paths: [String] = []
        for entry in output.split(separator: "\0") {
            guard let tab = entry.firstIndex(of: "\t") else { continue }
            let meta = entry[..<tab]
            if meta.hasPrefix("160000 ") { continue }
            let path = String(entry[entry.index(after: tab)...])
            if !path.isEmpty { paths.append(path) }
        }
        return paths
    }

    private func pruneEmptyParents(of fullPath: String, inside canonicalRoot: String) {
        var parent = (fullPath as NSString).deletingLastPathComponent
        let prefix = canonicalRoot == "/" ? "/" : canonicalRoot + "/"
        while parent.count > canonicalRoot.count && parent.hasPrefix(prefix) {
            if Darwin.rmdir(parent) == 0 {
                parent = (parent as NSString).deletingLastPathComponent
            } else {
                break
            }
        }
    }

    private func removeEmptyDirectoryTree(at fullPath: String, relative: String) throws {
        let entries = try FileManager.default.contentsOfDirectory(atPath: fullPath)
        for entry in entries {
            let childFull = (fullPath as NSString).appendingPathComponent(entry)
            let childRel = "\(relative)/\(entry)"
            var info = stat()
            guard lstat(childFull, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw GitError(step: "restore", exitCode: 1, detail: "path conflict: \(childRel)")
            }
            try removeEmptyDirectoryTree(at: childFull, relative: childRel)
        }
        guard Darwin.rmdir(fullPath) == 0 else {
            throw GitError(step: "restore", exitCode: errno, detail: "path conflict: \(relative)")
        }
    }
}
