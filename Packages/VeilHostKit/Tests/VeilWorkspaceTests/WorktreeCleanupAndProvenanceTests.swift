import Foundation
import Testing
@testable import VeilWorkspace

private func makeTestRepo() async throws -> (WorkspaceService, String) {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-ws-cap-\(UUID().uuidString.prefix(8))").path
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
    let root = PathTools.canonical(base)!
    try await service.git.run(["init", "-q", "-b", "main"], in: root)
    try await service.git.run(["config", "user.email", "test@example.com"], in: root)
    try await service.git.run(["config", "user.name", "Test"], in: root)
    try "one\ntwo\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
    try "ignored.log\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
    try await service.git.run(["add", "."], in: root)
    try await service.git.run(["commit", "-q", "-m", "init"], in: root)
    return (service, root)
}

@Suite struct WorktreeCleanupAndProvenanceTests {
    @Test func preserveRecoverySnapshotCapturesDirtyWorktreeWithoutTouchingIndexOrBranch() async throws {
        let (service, root) = try await makeTestRepo()
        let worktree = "\(root)-wt/dirty"
        try await service.createWorktree(projectRoot: root, path: worktree, branch: "veil/dirty-1")

        try "staged\n".write(toFile: "\(worktree)/staged.txt", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "staged.txt"], in: worktree)
        try "modified\n".write(toFile: "\(worktree)/a.txt", atomically: true, encoding: .utf8)
        try "untracked\n".write(toFile: "\(worktree)/extra.txt", atomically: true, encoding: .utf8)
        try "ignored\n".write(toFile: "\(worktree)/ignored.log", atomically: true, encoding: .utf8)

        let stagedBefore = try await service.git.run(["diff", "--cached", "--name-only"], in: worktree)
        let headBefore = try await service.git.run(["rev-parse", "HEAD"], in: worktree)

        let snapshot = try await service.preserveRecoverySnapshot(workspace: worktree, label: "thr_abc/1")
        #expect(snapshot.ref == "refs/veil/recovery/thr_abc/1")
        #expect(snapshot.hadUncommittedChanges)
        #expect(snapshot.branch == "veil/dirty-1")
        #expect(snapshot.commit.count == 40)

        #expect(try await service.git.run(["diff", "--cached", "--name-only"], in: worktree) == stagedBefore)
        #expect(try await service.git.run(["rev-parse", "HEAD"], in: worktree) == headBefore)

        let treeFiles = try await service.git.run(["ls-tree", "-r", "--name-only", snapshot.commit], in: root)
        #expect(treeFiles.contains("staged.txt"))
        #expect(treeFiles.contains("extra.txt"))
        #expect(!treeFiles.contains("ignored.log"))

        let listed = try await service.listRecoverySnapshots(workspace: root)
        #expect(listed.contains("refs/veil/recovery/thr_abc/1"))

        await #expect(throws: GitError.self) {
            try await service.preserveRecoverySnapshot(workspace: worktree, label: "../bad")
        }
    }

    @Test func restorationProtectsOccupiedPathsAndChangedBranches() async throws {
        let (service, root) = try await makeTestRepo()
        let directory = root + "-wt"
        defer {
            try? FileManager.default.removeItem(atPath: directory)
            try? FileManager.default.removeItem(atPath: root)
        }
        let path = directory + "/review"
        let branch = "veil/review-1"
        try await service.createWorktree(projectRoot: root, path: path, branch: branch)
        let head = try await service.cleanHead(path, branch: branch)
        _ = try await service.removeWorktree(projectRoot: root, path: path, recoveryLabel: "clean", deleteBranch: false)

        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try "keep".write(toFile: path + "/existing.txt", atomically: true, encoding: .utf8)
        await #expect(throws: GitError.self) {
            try await service.restoreWorktree(root: root, path: path, branch: branch, head: head)
        }
        #expect(try String(contentsOfFile: path + "/existing.txt", encoding: .utf8) == "keep")
        try FileManager.default.removeItem(atPath: path)
        #expect(try await service.restoreWorktree(root: root, path: path, branch: branch, head: head))
        #expect(try await service.restoreWorktree(root: root, path: path, branch: branch, head: head) == false)
        _ = try await service.removeWorktree(projectRoot: root, path: path, recoveryLabel: "again", deleteBranch: false)
        try await service.git.run(["commit", "--allow-empty", "-m", "later"], in: root)
        try await service.git.run(["branch", "-f", branch, "HEAD"], in: root)
        await #expect(throws: GitError.self) {
            try await service.restoreWorktree(root: root, path: path, branch: branch, head: head)
        }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func removeWorktreeGuardsPrimaryCheckoutSnapshotsDirtyAndRespectsBranches() async throws {
        let (service, root) = try await makeTestRepo()

        // Primary checkout is always refused.
        await #expect(throws: GitError.self) {
            try await service.removeWorktree(projectRoot: root, path: root, recoveryLabel: "never")
        }

        // Clean worktree removes without creating a recovery snapshot.
        let cleanPath = "\(root)-wt/clean"
        try await service.createWorktree(projectRoot: root, path: cleanPath, branch: "veil/clean-1")
        let cleanResult = try await service.removeWorktree(projectRoot: root, path: cleanPath, recoveryLabel: "thr_clean/1", deleteBranch: true)
        #expect(cleanResult.recovery == nil)
        #expect(cleanResult.removedBranch)
        #expect(!FileManager.default.fileExists(atPath: cleanPath))

        // Dirty worktree fails when forceIfDirty == false.
        let dirtyPath = "\(root)-wt/dirty"
        try await service.createWorktree(projectRoot: root, path: dirtyPath, branch: "veil/dirty-2")
        try "uncommitted work\n".write(toFile: "\(dirtyPath)/wip.txt", atomically: true, encoding: .utf8)
        await #expect(throws: GitError.self) {
            try await service.removeWorktree(projectRoot: root, path: dirtyPath, recoveryLabel: "thr_dirty/1", forceIfDirty: false)
        }
        #expect(FileManager.default.fileExists(atPath: dirtyPath))

        // Dirty worktree snapshots BEFORE removal, and snapshot survives in main repo.
        let dirtyResult = try await service.removeWorktree(projectRoot: root, path: dirtyPath, recoveryLabel: "thr_dirty/1", forceIfDirty: true, deleteBranch: true)
        let recovery = try #require(dirtyResult.recovery)
        #expect(recovery.ref == "refs/veil/recovery/thr_dirty/1")
        #expect(recovery.hadUncommittedChanges)
        #expect(!FileManager.default.fileExists(atPath: dirtyPath))
        let recoveredContent = try await service.git.run(["show", "\(recovery.commit):wip.txt"], in: root)
        #expect(recoveredContent == "uncommitted work\n")

        // Unmerged veil/* branch is preserved even when deleteBranch == true.
        let unmergedPath = "\(root)-wt/unmerged"
        try await service.createWorktree(projectRoot: root, path: unmergedPath, branch: "veil/unmerged-1")
        try "feature\n".write(toFile: "\(unmergedPath)/feat.txt", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "feat.txt"], in: unmergedPath)
        try await service.git.run(["commit", "-q", "-m", "feat"], in: unmergedPath)
        let unmergedResult = try await service.removeWorktree(projectRoot: root, path: unmergedPath, recoveryLabel: "thr_unmerged/1", deleteBranch: true)
        #expect(!unmergedResult.removedBranch)
        let branchCheck = await service.git.value(["rev-parse", "--verify", "--quiet", "refs/heads/veil/unmerged-1"], in: root)
        #expect(branchCheck != nil)
    }

    @Test func inspectWorktreesReportsMainAndDirtyFlags() async throws {
        let (service, root) = try await makeTestRepo()
        let wt1 = "\(root)-wt/one"
        let wt2 = "\(root)-wt/two"
        try await service.createWorktree(projectRoot: root, path: wt1, branch: "veil/one")
        try await service.createWorktree(projectRoot: root, path: wt2, branch: "veil/two")
        try "dirty\n".write(toFile: "\(wt2)/dirty.txt", atomically: true, encoding: .utf8)

        let drifts = try await service.inspectWorktrees(projectRoot: root)
        #expect(drifts.count == 3)
        let mainEntry = try #require(drifts.first { $0.isMain })
        #expect(mainEntry.branch == "main")
        #expect(!mainEntry.dirty)

        let wt1Canon = PathTools.canonical(wt1)
        let wt2Canon = PathTools.canonical(wt2)
        let entry1 = try #require(drifts.first { PathTools.canonical($0.path) == wt1Canon })
        let entry2 = try #require(drifts.first { PathTools.canonical($0.path) == wt2Canon })
        #expect(entry1.branch == "veil/one")
        #expect(!entry1.dirty)
        #expect(entry2.branch == "veil/two")
        #expect(entry2.dirty)
    }

    @Test func provenanceNotesTrailersAndLineBlame() async throws {
        let (service, root) = try await makeTestRepo()
        let headBefore = await service.currentHead(workspace: root)

        try "first\nsecond\n".write(toFile: "\(root)/code.swift", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "code.swift"], in: root)
        try await service.git.run(["commit", "-q", "-m", "add code.swift"], in: root)
        let headAfter = try #require(await service.currentHead(workspace: root))

        let commits = try await service.newCommits(workspace: root, from: headBefore, to: headAfter)
        #expect(commits == [headAfter])

        let prov = CommitProvenance(threadID: "thr_123", turnID: "trn_456", driver: "codex", model: "gpt-5.6-luna",
                                    prompt: "Add code.swift helper", recordedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let wrote = try await service.recordProvenance(prov, for: commits, in: root)
        #expect(wrote == 1)
        // Idempotent: second write does not overwrite existing note.
        let wroteAgain = try await service.recordProvenance(
            CommitProvenance(threadID: "thr_other", driver: "claude", recordedAt: Date()),
            for: commits,
            in: root
        )
        #expect(wroteAgain == 0)

        let read = try await service.readProvenance(commit: headAfter, in: root)
        #expect(read.sha == headAfter)
        #expect(read.subject == "add code.swift")
        #expect(read.provenance?.threadID == "thr_123")
        #expect(read.provenance?.turnID == "trn_456")
        #expect(read.provenance?.driver == "codex")
        #expect(read.provenance?.model == "gpt-5.6-luna")
        #expect(read.provenance?.prompt == "Add code.swift helper")

        let lineAttr = try await service.whyLine(file: "code.swift", line: 2, in: root)
        #expect(lineAttr.sha == headAfter)
        #expect(lineAttr.file == "code.swift")
        #expect(lineAttr.line == 2)
        #expect(lineAttr.lineText == "second")
        #expect(lineAttr.provenance?.threadID == "thr_123")

        // Uncommitted line returns empty sha and nil provenance.
        try "first\nsecond\nuncommitted\n".write(toFile: "\(root)/code.swift", atomically: true, encoding: .utf8)
        let uncommittedAttr = try await service.whyLine(file: "code.swift", line: 3, in: root)
        #expect(uncommittedAttr.sha.isEmpty)
        #expect(uncommittedAttr.provenance == nil)
        #expect(uncommittedAttr.lineText == "uncommitted")

        // commitsAttributed lists matching commits.
        let attributed = try await service.commitsAttributed(to: "thr_123", in: root)
        #expect(attributed.map(\.sha) == [headAfter])

        // Fallback to commit trailers when no git note exists.
        try "trailer\n".write(toFile: "\(root)/trailer.txt", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "trailer.txt"], in: root)
        try await service.git.run(["commit", "-q", "-m", "trailer commit\n\nVeil-Thread: thr_trailer\nVeil-Driver: claude\nVeil-Model: opus"], in: root)
        let trailerHead = try #require(await service.currentHead(workspace: root))
        let trailerAttr = try await service.readProvenance(commit: trailerHead, in: root)
        #expect(trailerAttr.provenance?.threadID == "thr_trailer")
        #expect(trailerAttr.provenance?.driver == "claude")
        #expect(trailerAttr.provenance?.model == "opus")
    }

    @Test func createWorktreeClonesEnvAndIncludeEntriesAndHonorsShowUntrackedFiles() async throws {
        let (service, root) = try await makeTestRepo()
        try "SECRET=1\n".write(toFile: "\(root)/.env", atomically: true, encoding: .utf8)
        try "LOCAL=2\n".write(toFile: "\(root)/.env.local", atomically: true, encoding: .utf8)
        try "EXAMPLE=0\n".write(toFile: "\(root)/.env.example", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: "\(root)/vendor/cache", withIntermediateDirectories: true)
        try "cached\n".write(toFile: "\(root)/vendor/cache/item.txt", atomically: true, encoding: .utf8)
        try "# comment\nvendor/cache\n../escape\n/abs/path\n".write(toFile: "\(root)/.worktreeinclude", atomically: true, encoding: .utf8)

        let wt = "\(root)-wt/extras"
        try await service.createWorktree(projectRoot: root, path: wt, branch: "veil/extras")
        #expect((try? String(contentsOfFile: "\(wt)/.env", encoding: .utf8)) == "SECRET=1\n")
        #expect((try? String(contentsOfFile: "\(wt)/.env.local", encoding: .utf8)) == "LOCAL=2\n")
        #expect(!FileManager.default.fileExists(atPath: "\(wt)/.env.example"))
        #expect((try? String(contentsOfFile: "\(wt)/vendor/cache/item.txt", encoding: .utf8)) == "cached\n")

        // Even if repo config sets status.showUntrackedFiles=no, hasUncommittedChanges detects untracked files.
        try await service.git.run(["config", "status.showUntrackedFiles", "no"], in: wt)
        #expect(try await service.hasUncommittedChanges(workspace: wt))
    }
}
