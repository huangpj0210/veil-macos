import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilHostServices

struct WorkspaceSkillsTests {
    @Test func discoversPrioritizesDeduplicatesAndRejectsSymlinkEscapes() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ws-skills-" + UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ws-outside-" + UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        func addSkill(_ relDir: String, _ folder: String, content: String) throws {
            let dir = root.appendingPathComponent(relDir).appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try content.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        }

        // Priority 1: .agents/skills
        try addSkill(".agents/skills", "deploy-app", content: "---\nname: deploy-app\ndescription: Deploy from agents dir\n---\n")
        // Plain markdown without frontmatter falls back to folder name
        try addSkill(".agents/skills", "plain-folder", content: "# Plain Skill\n")
        // Priority 2: .claude/skills (same name `deploy-app` should be deduplicated in favor of .agents/skills)
        try addSkill(".claude/skills", "deploy-app", content: "---\nname: deploy-app\ndescription: Duplicate claude dir\n---\n")
        try addSkill(".claude/skills", "lint-fix", content: "---\nname: lint-fix\ndescription: Lint helper\n---\n")

        // Symlink escape outside workspace root must be ignored
        try "---\nname: escaped\ndescription: Bad\n---\n".write(
            to: outside.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8
        )
        let escapeLink = root.appendingPathComponent(".agents/skills/escaped-link")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outside)

        let discovered = WorkspaceSkills.discover(in: root.path)
        #expect(discovered.map(\.name) == ["deploy-app", "plain-folder", "lint-fix"])
        #expect(discovered.first?.summary == "Deploy from agents dir")
        #expect(discovered.first?.relativePath == ".agents/skills/deploy-app")
        #expect(discovered[1].summary.isEmpty)
        #expect(discovered[2].relativePath == ".claude/skills/lint-fix")

        let capped = WorkspaceSkills.discover(in: root.path, maxSkills: 2)
        #expect(capped.count == 2)
    }

    @Test func vpSkillWorkspaceListResolvesByProjectAndThread() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let repo = try await fixture.repository()
        let skillDir = URL(fileURLWithPath: repo).appendingPathComponent(".agents/skills/repo-check")
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try "---\nname: repo-check\ndescription: Check repository\n---\nBody".write(
            to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8
        )

        let host = try await fixture.start()
        let client = try await fixture.client()
        let added: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first)

        // By project_id before creating any thread
        let byProject: VPWorkspaceSkillListResponse = try await client.call(.skillWorkspaceList, VPWorkspaceSkillListRequest.with {
            $0.projectID = added.projectID
        })
        #expect(byProject.skills.map(\.name) == ["repo-check"])
        #expect(byProject.skills.first?.relativePath == ".agents/skills/repo-check")

        // Create thread and query by thread_id
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = added.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = replay.id }
        })
        let byThread: VPWorkspaceSkillListResponse = try await client.call(.skillWorkspaceList, VPWorkspaceSkillListRequest.with {
            $0.threadID = created.threadID
        })
        #expect(byThread.skills.map(\.name) == ["repo-check"])

        client.close()
        await host.shutdown()
    }
}
