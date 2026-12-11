import Foundation
import Testing
@testable import VeilWorkspace

@Suite struct ProjectConfigTests {
    private func makeRepo() async throws -> (WorkspaceService, String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pc-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        let root = PathTools.canonical(base)!
        try await service.git.run(["init", "-q", "-b", "main"], in: root)
        try await service.git.run(["config", "user.email", "test@example.com"], in: root)
        try await service.git.run(["config", "user.name", "Test"], in: root)
        try "readme\n".write(toFile: "\(root)/README.md", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "."], in: root)
        try await service.git.run(["commit", "-q", "-m", "init"], in: root)
        return (service, root)
    }

    @Test func decodesProjectConfigIgnoringUnknownBrowserSection() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pc-json-\(UUID().uuidString.prefix(8))").path
        let veilDir = "\(base)/.veil"
        try FileManager.default.createDirectory(atPath: veilDir, withIntermediateDirectories: true)
        let json = """
        {
          "browser": { "access": "ask", "allowedSites": ["example.com"] },
          "worktree": {
            "copyFiles": ["config/local.json"],
            "cloneDirs": ["vendor/cache"],
            "setupScript": "echo ready > .setup-ran"
          },
          "defaults": {
            "driver": "codex",
            "model": "gpt-5.6-luna",
            "runtimeMode": "autoAcceptEdits",
            "workspaceMode": "worktree"
          },
          "actions": [
            { "id": "test", "name": "Run Tests", "command": "swift test" }
          ]
        }
        """
        try json.write(toFile: "\(veilDir)/project.json", atomically: true, encoding: .utf8)
        let loaded = try #require(ProjectConfig.load(projectRoot: base))
        #expect(loaded.worktree?.copyFiles == ["config/local.json"])
        #expect(loaded.worktree?.cloneDirs == ["vendor/cache"])
        #expect(loaded.worktree?.setupScript == "echo ready > .setup-ran")
        #expect(loaded.defaults?.driver == "codex")
        #expect(loaded.defaults?.model == "gpt-5.6-luna")
        #expect(loaded.defaults?.runtimeMode == "autoAcceptEdits")
        #expect(loaded.defaults?.workspaceMode == "worktree")
        #expect(loaded.actions?.first?.command == "swift test")
    }

    @Test func rejectsTraversalAndSymlinkEscapes() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pc-sec-\(UUID().uuidString.prefix(8))").path
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pc-out-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: "\(base)/sub", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try "ok".write(toFile: "\(base)/sub/file.txt", atomically: true, encoding: .utf8)
        try "secret".write(toFile: "\(outside)/secret.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: "\(base)/escape-link.txt", withDestinationPath: "\(outside)/secret.txt")

        #expect(ProjectConfig.validatedRelativePath("sub/file.txt", inside: base) == "sub/file.txt")
        #expect(ProjectConfig.validatedRelativePath("/etc/passwd", inside: base) == nil)
        #expect(ProjectConfig.validatedRelativePath("../secret.txt", inside: base) == nil)
        #expect(ProjectConfig.validatedRelativePath("./sub/file.txt", inside: base) == nil)
        #expect(ProjectConfig.validatedRelativePath("escape-link.txt", inside: base) == nil)
    }

    @Test func clonesFilesAndDirsAndRunsSetupScriptInWorktree() async throws {
        let (service, root) = try await makeRepo()
        try FileManager.default.createDirectory(atPath: "\(root)/.veil", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/config", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/vendor/cache/nested", withIntermediateDirectories: true)
        try "{\"ok\":true}\n".write(toFile: "\(root)/config/local.json", atomically: true, encoding: .utf8)
        try "cached-bin\n".write(toFile: "\(root)/vendor/cache/nested/item.dat", atomically: true, encoding: .utf8)

        let config = ProjectConfig(
            worktree: .init(
                copyFiles: ["config/local.json", "../escape.txt"],
                cloneDirs: ["vendor/cache"],
                setupScript: "pwd > .setup-pwd && echo done > .setup-done"
            )
        )
        let data = try JSONEncoder().encode(config)
        try data.write(to: URL(fileURLWithPath: "\(root)/.veil/project.json"))

        let wt = "\(root)-wt"
        try await service.createWorktree(projectRoot: root, path: wt, branch: "veil/test-cfg")
        #expect(FileManager.default.fileExists(atPath: "\(wt)/config/local.json"))
        #expect(FileManager.default.fileExists(atPath: "\(wt)/vendor/cache/nested/item.dat"))

        let env = ProcessInfo.processInfo.environment
        let output = try await service.runWorktreeSetupScript(projectRoot: root, worktreePath: wt, environment: env)
        #expect(output?.succeeded == true)
        let ran = try String(contentsOfFile: "\(wt)/.setup-done", encoding: .utf8)
        #expect(ran.trimmingCharacters(in: .whitespacesAndNewlines) == "done")
    }
}
