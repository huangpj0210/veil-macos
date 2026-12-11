import Foundation
import Testing
@testable import VeilWorkspace

private func makeRepository() async throws -> (WorkspaceService, String) {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-ws-\(UUID().uuidString.prefix(8))").path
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

@Suite struct WorkspaceTests {
    @Test func inspectsRepositoriesAndPlainFolders() async throws {
        let (service, root) = try await makeRepository()
        try await service.git.run(["remote", "add", "origin", "https://user:secret-token@example.com/org/repo.git"], in: root)
        let info = await service.inspect(root)
        #expect(info.isRepository)
        #expect(info.root == root)
        #expect(info.currentBranch == "main")
        #expect(info.defaultBranch == "main")
        #expect(info.hasCommits)
        #expect(info.remoteURL == "https://example.com/org/repo.git")

        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("veil-plain-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        #expect(await service.inspect(plain).isRepository == false)
    }

    @Test func checkpointsLeaveTheIndexAndBranchesAlone() async throws {
        let (service, root) = try await makeRepository()
        try "staged\n".write(toFile: "\(root)/staged.txt", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "staged.txt"], in: root)
        let stagedBefore = try await service.git.run(["diff", "--cached", "--name-only"], in: root)
        let headBefore = try await service.git.run(["rev-parse", "HEAD"], in: root)

        let first = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_t/0001-before", parent: nil)
        try "one\nTWO\nthree\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try "new\n".write(toFile: "\(root)/untracked.txt", atomically: true, encoding: .utf8)
        try "noise\n".write(toFile: "\(root)/ignored.log", atomically: true, encoding: .utf8)
        let second = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_t/0001-after", parent: first)

        #expect(try await service.git.run(["diff", "--cached", "--name-only"], in: root) == stagedBefore)
        #expect(try await service.git.run(["rev-parse", "HEAD"], in: root) == headBefore)
        #expect(try await service.git.run(["rev-parse", "\(second)^"], in: root).trimmingCharacters(in: .whitespacesAndNewlines) == first)
        let files = try await service.git.run(["ls-tree", "-r", "--name-only", second], in: root)
        #expect(files.contains("untracked.txt"))
        #expect(!files.contains("ignored.log"))
        #expect(try await service.diffStats(workspace: root, from: first, to: second) == DiffStats(files: 2, additions: 3, deletions: 1))
        #expect(try await service.checkpointRefs(workspace: root, thread: "thr_t").count == 2)
        // Hidden refs are not branches.
        #expect(!(try await service.git.run(["branch", "--list"], in: root)).contains("veil"))
    }

    @Test func checkpointWorksInARepositoryWithoutCommits() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-empty-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        try await service.git.run(["init", "-q"], in: base)
        try "x\n".write(toFile: "\(base)/f.txt", atomically: true, encoding: .utf8)
        let commit = try await service.captureCheckpoint(workspace: base, ref: "refs/veil/checkpoints/thr_e/0001-before", parent: nil)
        #expect(commit.count == 40)
    }

    @Test func worktreeGetsItsOwnBranchAndDirectory() async throws {
        let (service, root) = try await makeRepository()
        let path = "\(root)-worktrees/fix-login-abc123"
        try await service.createWorktree(projectRoot: root, path: path, branch: "veil/fix-login-abc123")
        let info = await service.inspect(path)
        #expect(info.currentBranch == "veil/fix-login-abc123")
        #expect(FileManager.default.fileExists(atPath: "\(path)/a.txt"))
        await #expect(throws: GitError.self) { try await service.createWorktree(projectRoot: root, path: path, branch: "veil/fix-login-abc123") }
    }

    @Test func pathTools() {
        #expect(PathTools.canonical("/tmp") == "/private/tmp")
        #expect(PathTools.canonical("/definitely/not/here") == nil)
        #expect(PathTools.redactRemote("git@github.com:org/repo.git") == "git@github.com:org/repo.git")
        #expect(PathTools.redactRemote("https://github.com/org/repo") == "https://github.com/org/repo")
        #expect(PathTools.redactRemote("https://x-access-token:ghp_abc@github.com/org/repo") == "https://github.com/org/repo")
    }

    @Test func liveDiffStatsMatchesSnapshotWithoutWritingGitObjects() async throws {
        let (service, root) = try await makeRepository()
        try "base\n".write(toFile: "\(root)/delete_me.txt", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "delete_me.txt"], in: root)
        try await service.git.run(["commit", "-q", "-m", "add delete_me"], in: root)

        let base = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_live/0001-before", parent: nil)

        try "one\nTWO\nthree\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: "\(root)/delete_me.txt")
        try "alpha\nbeta\n".write(toFile: "\(root)/new_nl.txt", atomically: true, encoding: .utf8)
        try "no-newline".write(toFile: "\(root)/new_no_nl.txt", atomically: true, encoding: .utf8)
        try Data().write(to: URL(fileURLWithPath: "\(root)/empty.txt"))
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01]).write(to: URL(fileURLWithPath: "\(root)/blob.bin"))
        try FileManager.default.createSymbolicLink(atPath: "\(root)/link.txt", withDestinationPath: "a.txt")
        try "ignored\n".write(toFile: "\(root)/ignored.log", atomically: true, encoding: .utf8)

        let objectsDir = "\(root)/.git/objects"
        let looseCount: () -> Int = {
            let fm = FileManager.default
            guard let items = fm.enumerator(atPath: objectsDir) else { return 0 }
            var total = 0
            for case let rel as String in items {
                if rel.hasPrefix("info") || rel.hasPrefix("pack") { continue }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: "\(objectsDir)/\(rel)", isDirectory: &isDir), !isDir.boolValue {
                    total += 1
                }
            }
            return total
        }

        let objectsBefore = looseCount()
        let live = try await service.liveDiffStats(workspace: root, from: base)
        let objectsAfter = looseCount()
        #expect(objectsAfter == objectsBefore)

        let snapshot = try await service.snapshotTree(workspace: root)
        let expected = try await service.diffStats(workspace: root, from: base, to: snapshot)
        #expect(live == expected)
        #expect(live.files == 7)
    }

    @Test func liveDiffStatsWorksInRepositoryWithoutCommits() async throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-unborn-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        let root = PathTools.canonical(baseDir)!
        try await service.git.run(["init", "-q"], in: root)
        try "initial\n".write(toFile: "\(root)/f.txt", atomically: true, encoding: .utf8)
        let base = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_u/0001-before", parent: nil)

        try "initial\nsecond\n".write(toFile: "\(root)/f.txt", atomically: true, encoding: .utf8)
        try "added\n".write(toFile: "\(root)/g.txt", atomically: true, encoding: .utf8)
        let live = try await service.liveDiffStats(workspace: root, from: base)
        #expect(live == DiffStats(files: 2, additions: 2, deletions: 0))
    }

    @Test func pathScopedDiffStatsAndFingerprintsFilterToAttributedPaths() async throws {
        let (service, root) = try await makeRepository()
        let before = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_s/0001-before", parent: nil)
        let fpBefore = try await service.worktreeFingerprints(workspace: root)

        try "one\ntwo\nthree\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try "owned\nline\n".write(toFile: "\(root)/owned+file.txt", atomically: true, encoding: .utf8)
        try "other\n".write(toFile: "\(root)/other.txt", atomically: true, encoding: .utf8)

        let fpAfter = try await service.worktreeFingerprints(workspace: root)
        #expect(fpAfter["a.txt"] != fpBefore["a.txt"])
        #expect(fpAfter["owned+file.txt"] != nil)

        #expect(try await service.liveDiffStats(workspace: root, from: before, paths: []) == DiffStats(files: 0, additions: 0, deletions: 0))
        #expect(try await service.liveDiffStats(workspace: root, from: before, paths: ["owned+file.txt"]) == DiffStats(files: 1, additions: 2, deletions: 0))

        let after = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_s/0001-after", parent: before)
        #expect(try await service.diffStats(workspace: root, from: before, to: after, paths: []) == DiffStats(files: 0, additions: 0, deletions: 0))
        #expect(try await service.diffStats(workspace: root, from: before, to: after, paths: ["a.txt", "owned+file.txt"]) == DiffStats(files: 2, additions: 3, deletions: 0))
    }
}
