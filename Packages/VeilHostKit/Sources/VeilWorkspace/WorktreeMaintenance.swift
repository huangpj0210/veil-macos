import Foundation

extension WorkspaceService {
    /// Count actual allocation without walking through symlinks. An unreadable
    /// directory produces an unknown size instead of a misleading zero.
    public static func allocatedBytes(at path: String) -> UInt64? {
        let keys: Set<URLResourceKey> = [.fileAllocatedSizeKey, .isSymbolicLinkKey, .isRegularFileKey]
        var failed = false
        guard let entries = FileManager.default.enumerator(at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var bytes: UInt64 = 0
        for case let file as URL in entries {
            guard !Task.isCancelled, let info = try? file.resourceValues(forKeys: keys) else { return nil }
            if info.isSymbolicLink == true { entries.skipDescendants(); continue }
            if info.isRegularFile == true {
                guard let size = info.fileAllocatedSize else { return nil }
                bytes += UInt64(max(0, size))
            }
        }
        return failed ? nil : bytes
    }

    public func cleanHead(_ path: String, branch: String, includingIgnored: Bool = false) async throws -> String {
        guard !branch.isEmpty, !branch.hasPrefix("-"),
              await git.value(["symbolic-ref", "--quiet", "HEAD"], in: path) == "refs/heads/" + branch,
              let head = await git.value(["rev-parse", "--verify", "HEAD"], in: path) else {
            throw GitError(step: "branch", exitCode: 1, detail: "branch")
        }
        var args = ["-c", "core.fsmonitor=false", "status", "--porcelain=v1", "--untracked-files=normal", "--ignore-submodules=none", "-z"]
        if includingIgnored { args.append("--ignored") }
        guard try await git.run(args, in: path, readOnly: true).isEmpty else {
            throw GitError(step: "status", exitCode: 1, detail: "dirty")
        }
        return head
    }

    public func managedCheckout(root: String, path: String, branch: String) async -> Bool {
        guard branch.hasPrefix("veil/"), let canonical = PathTools.canonical(path), canonical != PathTools.canonical(root),
              let mainDir = await git.value(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: root),
              let expected = PathTools.canonical(mainDir),
              let childDir = await git.value(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: path),
              PathTools.canonical(childDir) == expected,
              let top = await git.value(["rev-parse", "--show-toplevel"], in: path), PathTools.canonical(top) == canonical,
              await git.value(["symbolic-ref", "--quiet", "HEAD"], in: path) == "refs/heads/" + branch else { return false }
        return true
    }

    public func mergedAndClean(root: String, path: String, branch: String, baseline: String) async -> Bool {
        await mergedCleanHead(root: root, path: path, branch: branch, baseline: baseline) != nil
    }

    public func mergedCleanHead(root: String, path: String, branch: String, baseline: String) async -> String? {
        guard !baseline.isEmpty, branch != baseline, await managedCheckout(root: root, path: path, branch: branch),
              let head = try? await cleanHead(path, branch: branch, includingIgnored: true),
              (try? await git.run(["merge-base", "--is-ancestor", head, "refs/heads/" + baseline], in: root, readOnly: true)) != nil
        else { return nil }
        return head
    }

    /// Reattach a retained branch or recreate a removed one at the pinned tip.
    /// Never reset a branch, replace an occupied directory, or adopt a foreign checkout.
    public func restoreWorktree(root: String, path: String, branch: String, head: String) async throws -> Bool {
        let conflict = GitError(step: "worktree-restore", exitCode: 1, detail: "conflict")
        let parent = (path as NSString).deletingLastPathComponent
        guard PathTools.canonical(parent) == parent, branch.hasPrefix("veil/"),
              (head.count == 40 || head.count == 64), head.allSatisfy(\.isHexDigit) else { throw conflict }
        if FileManager.default.fileExists(atPath: path) {
            guard PathTools.canonical(path) == path, await managedCheckout(root: root, path: path, branch: branch),
                  await git.value(["rev-parse", "--verify", "HEAD"], in: path) == head else { throw conflict }
            return false
        }
        if let existing = await git.value(["rev-parse", "--verify", "--quiet", "refs/heads/" + branch], in: root) {
            guard existing == head else { throw conflict }
            try await git.run(["worktree", "add", "--", path, branch], in: root)
            _ = try? copyWorktreeExtras(projectRoot: root, worktreePath: path)
        } else {
            try await createWorktree(projectRoot: root, path: path, branch: branch, baseBranch: head)
        }
        return true
    }

    /// Rebase a clean, explicitly selected branch onto a pinned local head.
    /// Save the original tip outside branch history. Never stash, force push,
    /// rewrite other branches, or run a project hook.
    public func rebaseForIntegration(path: String, branch: String, expected: String, base: String, recovery: String) async throws -> String {
        guard branch.hasPrefix("veil/"), try await cleanHead(path, branch: branch) == expected,
              base.count >= 40, base.allSatisfy(\.isHexDigit), recovery.hasPrefix("refs/veil/recovery/") else {
            throw GitError(step: "changed", exitCode: 1, detail: "stale")
        }
        try await git.run(["update-ref", recovery, expected, ""], in: path)
        try await git.run(["-c", "core.hooksPath=/dev/null", "-c", "rebase.autoStash=false", "-c", "rebase.updateRefs=false",
                           "-c", "rerere.enabled=false", "rebase", base], in: path)
        return try await cleanHead(path, branch: branch)
    }

    public func fastForward(root: String, baseline: String, expected: String, target: String) async throws {
        guard target.count >= 40, target.allSatisfy(\.isHexDigit), try await cleanHead(root, branch: baseline) == expected else {
            throw GitError(step: "changed", exitCode: 1, detail: "stale")
        }
        try await git.run(["-c", "core.hooksPath=/dev/null", "-c", "merge.autoStash=false",
                           "merge", "--ff-only", "--no-edit", "--no-overwrite-ignore", target], in: root)
        guard await git.value(["rev-parse", "HEAD"], in: root) == target else {
            throw GitError(step: "merge", exitCode: 1, detail: "stale")
        }
    }
}
