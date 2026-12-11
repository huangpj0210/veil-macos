import Darwin
import Foundation

public struct RecoverySnapshot: Sendable, Equatable {
    public var ref: String
    public var commit: String
    public var branch: String?
    public var hadUncommittedChanges: Bool

    public init(ref: String, commit: String, branch: String?, hadUncommittedChanges: Bool) {
        self.ref = ref
        self.commit = commit
        self.branch = branch
        self.hadUncommittedChanges = hadUncommittedChanges
    }
}

public struct WorktreeCleanupResult: Sendable, Equatable {
    public var removedPath: String
    public var recovery: RecoverySnapshot?
    public var removedBranch: Bool

    public init(removedPath: String, recovery: RecoverySnapshot?, removedBranch: Bool) {
        self.removedPath = removedPath
        self.recovery = recovery
        self.removedBranch = removedBranch
    }
}

public struct WorktreeDrift: Sendable, Equatable {
    public var path: String
    public var branch: String?
    public var head: String?
    public var dirty: Bool
    public var unpushedCommits: Int
    public var isMain: Bool

    public init(path: String, branch: String?, head: String?, dirty: Bool, unpushedCommits: Int, isMain: Bool) {
        self.path = path
        self.branch = branch
        self.head = head
        self.dirty = dirty
        self.unpushedCommits = unpushedCommits
        self.isMain = isMain
    }
}

extension WorkspaceService {
    public static let recoveryRefPrefix = "refs/veil/recovery/"

    public func hasUncommittedChanges(workspace: String) async throws -> Bool {
        let output = try await git.run(["-c", "status.showUntrackedFiles=normal", "status", "--porcelain=v1", "-z"],
                                       in: workspace, readOnly: true)
        return !output.isEmpty
    }

    public func preserveRecoverySnapshot(workspace: String, label: String) async throws -> RecoverySnapshot {
        let suffix: String
        if label.hasPrefix(Self.recoveryRefPrefix) {
            suffix = String(label.dropFirst(Self.recoveryRefPrefix.count))
        } else {
            suffix = label
        }
        guard Self.isValidRefSuffix(suffix) else {
            throw GitError(step: "update-ref", exitCode: 128, detail: "invalid recovery ref")
        }
        let ref = Self.recoveryRefPrefix + suffix
        let head = await git.value(["rev-parse", "--verify", "--quiet", "HEAD"], in: workspace)
        let branch = await currentBranch(workspace: workspace)
        let dirty = try await hasUncommittedChanges(workspace: workspace)
        let commit = try await captureCheckpoint(workspace: workspace, ref: ref, parent: head)
        return RecoverySnapshot(ref: ref, commit: commit, branch: branch, hadUncommittedChanges: dirty)
    }

    public func listRecoverySnapshots(workspace: String, prefix: String? = nil) async throws -> [String] {
        let suffix = prefix ?? ""
        guard !suffix.hasPrefix("-") else {
            throw GitError(step: "for-each-ref", exitCode: 128, detail: "invalid recovery ref prefix")
        }
        if !suffix.isEmpty {
            let candidate = suffix.hasSuffix("/") ? String(suffix.dropLast()) : suffix
            if !candidate.isEmpty, !Self.isValidRefSuffix(candidate) {
                throw GitError(step: "for-each-ref", exitCode: 128, detail: "invalid recovery ref prefix")
            }
        }
        let pattern = Self.recoveryRefPrefix + suffix
        let output = try await git.run(["for-each-ref", "--sort=-committerdate", "--format=%(refname)", pattern], in: workspace, readOnly: true)
        return output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    }

    public func removeWorktree(projectRoot: String, path: String, recoveryLabel: String, forceIfDirty: Bool = true,
                               deleteBranch: Bool = false) async throws -> WorktreeCleanupResult {
        let canonicalRoot = PathTools.canonical(projectRoot) ?? (projectRoot as NSString).standardizingPath
        let canonicalPath = PathTools.canonical(path) ?? (path as NSString).standardizingPath
        guard canonicalPath != canonicalRoot, !Self.isSameInode(canonicalRoot, canonicalPath) else {
            throw GitError(step: "worktree-remove", exitCode: 128, detail: "cannot remove primary checkout")
        }
        guard FileManager.default.fileExists(atPath: path) else {
            _ = try? await git.run(["worktree", "prune"], in: projectRoot)
            return WorktreeCleanupResult(removedPath: path, recovery: nil, removedBranch: false)
        }

        let branch = await currentBranch(workspace: path)
        let dirty = try await hasUncommittedChanges(workspace: path)
        var recovery: RecoverySnapshot?
        if dirty {
            guard forceIfDirty else {
                throw GitError(step: "worktree-remove", exitCode: 1, detail: "dirty worktree")
            }
            recovery = try await preserveRecoverySnapshot(workspace: path, label: recoveryLabel)
        }

        let removeArgs = dirty
            ? ["-c", "status.showUntrackedFiles=normal", "worktree", "remove", "--force", "--", path]
            : ["-c", "status.showUntrackedFiles=normal", "worktree", "remove", "--", path]
        try await git.run(removeArgs, in: projectRoot)

        var removedBranch = false
        if deleteBranch, let branch, branch.hasPrefix("veil/") {
            if (try? await git.run(["branch", "-d", "--", branch], in: projectRoot)) != nil {
                removedBranch = true
            }
        }
        return WorktreeCleanupResult(removedPath: path, recovery: recovery, removedBranch: removedBranch)
    }

    public func inspectWorktrees(projectRoot: String) async throws -> [WorktreeDrift] {
        let output = try await git.run(["worktree", "list", "--porcelain"], in: projectRoot, readOnly: true)
        let canonicalRoot = PathTools.canonical(projectRoot) ?? (projectRoot as NSString).standardizingPath

        struct Entry {
            var path: String
            var head: String?
            var branch: String?
        }

        var entries: [Entry] = []
        var current: Entry?
        for line in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.isEmpty {
                if let finished = current {
                    entries.append(finished)
                    current = nil
                }
                continue
            }
            if line.hasPrefix("worktree ") {
                if let finished = current { entries.append(finished) }
                current = Entry(path: String(line.dropFirst("worktree ".count)))
            } else if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let raw = String(line.dropFirst("branch ".count))
                current?.branch = raw.hasPrefix("refs/heads/") ? String(raw.dropFirst("refs/heads/".count)) : raw
            } else if line == "detached" {
                current?.branch = nil
            }
        }
        if let finished = current { entries.append(finished) }

        let defaultBase = await inspect(projectRoot).defaultBranch ?? "HEAD"
        var results: [WorktreeDrift] = []
        results.reserveCapacity(entries.count)
        for entry in entries {
            let canonicalEntry = PathTools.canonical(entry.path) ?? (entry.path as NSString).standardizingPath
            let exists = FileManager.default.fileExists(atPath: entry.path)
            let dirty = exists ? ((try? await hasUncommittedChanges(workspace: entry.path)) ?? false) : false
            let unpushed: Int
            if exists {
                if let upstreamCount = await git.value(["rev-list", "--count", "@{upstream}..HEAD"], in: entry.path).flatMap(Int.init) {
                    unpushed = upstreamCount
                } else if canonicalEntry != canonicalRoot {
                    unpushed = await git.value(["rev-list", "--count", "\(defaultBase)..HEAD"], in: entry.path).flatMap(Int.init) ?? 0
                } else {
                    unpushed = 0
                }
            } else {
                unpushed = 0
            }
            results.append(WorktreeDrift(path: entry.path, branch: entry.branch, head: entry.head, dirty: dirty,
                                         unpushedCommits: unpushed, isMain: canonicalEntry == canonicalRoot))
        }
        return results
    }

    private static func isValidRefSuffix(_ suffix: String) -> Bool {
        guard !suffix.isEmpty,
              !suffix.hasPrefix("-"),
              !suffix.hasPrefix("/"),
              !suffix.hasSuffix("/"),
              !suffix.hasSuffix("."),
              !suffix.hasSuffix(".lock"),
              !suffix.contains(".."),
              !suffix.contains("//"),
              !suffix.contains("@{")
        else { return false }
        let forbidden: Set<Character> = ["~", "^", ":", "?", "*", "[", "\\", " ", "\t", "\r", "\n"]
        for scalar in suffix.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7f { return false }
            let ch = Character(scalar)
            if forbidden.contains(ch) { return false }
        }
        for component in suffix.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component.hasPrefix(".") || component.hasSuffix(".lock") { return false }
        }
        return true
    }

    private static func isSameInode(_ lhs: String, _ rhs: String) -> Bool {
        var leftStat = stat()
        var rightStat = stat()
        guard lstat(lhs, &leftStat) == 0, lstat(rhs, &rightStat) == 0 else { return false }
        return leftStat.st_dev == rightStat.st_dev && leftStat.st_ino == rightStat.st_ino
    }
}
