import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

@Suite struct ProjectDefaultsTests {
    @Test func projectDefaultsAreLoadedOnAddAndRefreshedOnHostRestart() async throws {
        let fixture = Fixture()
        let repo = try await fixture.repository()
        let veilDir = "\(repo)/.veil"
        try FileManager.default.createDirectory(atPath: veilDir, withIntermediateDirectories: true)
        let initialConfig = """
        {
          "defaults": {
            "driver": "claude",
            "model": "claude-sonnet-4",
            "runtimeMode": "full_access",
            "workspaceMode": "worktree"
          }
        }
        """
        try initialConfig.write(toFile: "\(veilDir)/project.json", atomically: true, encoding: .utf8)

        let host1 = try await fixture.start()
        let client1 = try await fixture.client()
        let added: VPProjectAddResponse = try await client1.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repo
        })
        let list1: VPProjectListResponse = try await client1.call(.projectList)
        let project1 = try #require(list1.projects.first { $0.id == added.projectID })
        #expect(project1.hasDefaults)
        #expect(project1.defaults.driver == "claude")
        #expect(project1.defaults.model == "claude-sonnet-4")
        #expect(project1.defaults.runtimeMode == .fullAccess)
        #expect(project1.defaults.workspaceMode == .worktree)

        client1.close()
        await host1.shutdown()

        // Update .veil/project.json on disk and restart the host; startup should sync defaults.
        let updatedConfig = """
        {
          "defaults": {
            "driver": "codex",
            "model": "gpt-5.6-luna",
            "runtimeMode": "supervised",
            "workspaceMode": "main"
          }
        }
        """
        try updatedConfig.write(toFile: "\(veilDir)/project.json", atomically: true, encoding: .utf8)

        let host2 = try await fixture.start()
        defer { Task { await host2.shutdown() } }
        let client2 = try await fixture.client()
        defer { client2.close() }

        let list2: VPProjectListResponse = try await client2.call(.projectList)
        let project2 = try #require(list2.projects.first { $0.id == added.projectID })
        #expect(project2.defaults.driver == "codex")
        #expect(project2.defaults.model == "gpt-5.6-luna")
        #expect(project2.defaults.runtimeMode == .supervised)
        #expect(project2.defaults.workspaceMode == .main)
    }
}
