import Foundation
import Testing
@testable import VeilWorkspace

@Suite struct SourceControlTests {
    private func makeRepoWithBareRemote() async throws -> (WorkspaceService, String, String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-sc-\(UUID().uuidString.prefix(8))").path
        let repo = "\(base)/repo"
        let remote = "\(base)/remote.git"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: remote, withIntermediateDirectories: true)
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        try await service.git.run(["init", "-q", "--bare", "-b", "main"], in: remote)
        try await service.git.run(["init", "-q", "-b", "main"], in: repo)
        try await service.git.run(["config", "user.email", "test@example.com"], in: repo)
        try await service.git.run(["config", "user.name", "Test"], in: repo)
        try "hello\n".write(toFile: "\(repo)/file.txt", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "."], in: repo)
        try await service.git.run(["commit", "-q", "-m", "init"], in: repo)
        try await service.git.run(["remote", "add", "origin", remote], in: repo)
        try await service.git.run(["push", "-q", "-u", "origin", "main"], in: repo)
        return (service, PathTools.canonical(repo) ?? repo, PathTools.canonical(remote) ?? remote)
    }

    @Test func statusCommitHookBypassAndPushAgainstBareRemote() async throws {
        let (service, repo, _) = try await makeRepoWithBareRemote()
        let env = ProcessInfo.processInfo.environment

        // Install a failing pre-commit hook to verify noVerify safety (§9.1).
        let hookPath = "\(repo)/.git/hooks/pre-commit"
        try "#!/bin/sh\nexit 1\n".write(toFile: hookPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookPath)

        // Nothing to commit throws nothingToCommit.
        await #expect(throws: SourceControlError.nothingToCommit) {
            _ = try await service.gitCommit(workspace: repo, message: "empty", stageAll: true, noVerify: true)
        }

        // Modify + untracked file.
        try "updated\n".write(toFile: "\(repo)/file.txt", atomically: true, encoding: .utf8)
        try "new\n".write(toFile: "\(repo)/extra.txt", atomically: true, encoding: .utf8)

        let before = try await service.gitStatus(workspace: repo, baseBranch: "main", includePR: false, environment: env)
        #expect(before.branch == "main")
        #expect(before.unstaged == 1)
        #expect(before.untracked == 1)
        #expect(before.hasRemote)
        #expect(before.hasUpstream)

        // With noVerify: false, the failing pre-commit hook blocks commit.
        await #expect(throws: GitError.self) {
            _ = try await service.gitCommit(workspace: repo, message: "should fail hook", stageAll: true, noVerify: false)
        }

        // With noVerify: true, commit succeeds cleanly.
        let committed = try await service.gitCommit(workspace: repo, message: "feat: add extra", stageAll: true, noVerify: true)
        #expect(committed.sha.count == 40)
        #expect(committed.subject == "feat: add extra")

        let afterCommit = try await service.gitStatus(workspace: repo, baseBranch: "main", includePR: false, environment: env)
        #expect(afterCommit.ahead == 1)
        #expect(afterCommit.staged == 0 && afterCommit.unstaged == 0 && afterCommit.untracked == 0)

        let pushed = try await service.gitPush(workspace: repo, setUpstream: false, noVerify: true)
        #expect(pushed.remote == "origin")
        #expect(pushed.branch == "main")

        let afterPush = try await service.gitStatus(workspace: repo, baseBranch: "main", includePR: false, environment: env)
        #expect(afterPush.ahead == 0)
    }
}
