import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

@Suite struct ProjectAutomationTests {
    @Test func commandAndSetupTrustAreBoundToReviewedBytes() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        let client = try await fixture.client()
        let path = try await fixture.repository()
        let config = path + "/.veil/project.json"
        try FileManager.default.createDirectory(atPath: path + "/.veil", withIntermediateDirectories: true)
        let source = #"{"worktree":{"setupScript":"printf ready > ready.txt"},"verify":"printf checked > checked.txt"}"#
        try source.write(toFile: config, atomically: true, encoding: .utf8)
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        let scope = VPProjectAutomationRequest.with { $0.projectID = project.projectID }
        let preview: VPProjectAutomation = try await client.call(.projectAutomation, scope)
        #expect(!preview.setupTrusted)
        let approval = VPProjectSetupTrust.with {
            $0.projectID = project.projectID
            $0.digest = preview.setupDigest
            $0.trusted = true
        }
        let _: VPEmpty = try await client.call(.projectSetupTrust, approval)
        let trusted: VPProjectAutomation = try await client.call(.projectAutomation, scope)
        #expect(trusted.setupTrusted)
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let agent = try #require(providers.providers.first { $0.driver == "replay" })
        let thread: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .worktree
            $0.selection.instanceID = agent.id
        })
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        let id = try #require(ThreadID(validating: thread.threadID))
        while clock.now < deadline {
            if try host.context.store.thread(id)?.workspace.path != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let workspace = try #require(try host.context.store.thread(id)?.workspace.path)
        #expect(try String(contentsOfFile: workspace + "/ready.txt", encoding: .utf8) == "ready")
        let action = try #require(preview.actions.first)
        let input = VPProjectRunRequest.with {
            $0.threadID = thread.threadID
            $0.actionID = action.id
            $0.digest = action.digest
        }
        let output: VPTerminalOpenResponse = try await client.call(.projectRun, input)
        #expect(output.terminal.threadID == thread.threadID)
        let changed = source.replacingOccurrences(of: "printf", with: "echo")
        try changed.write(toFile: config, atomically: true, encoding: .utf8)
        let stale: VPProjectAutomation = try await client.call(.projectAutomation, scope)
        #expect(!stale.setupTrusted)
        await #expect(throws: VPRemoteError.self) {
            let _: VPTerminalOpenResponse = try await client.call(.projectRun, input)
        }
        await #expect(throws: VPRemoteError.self) {
            let _: VPEmpty = try await client.call(.projectSetupTrust, approval)
        }
        while clock.now < deadline && !FileManager.default.fileExists(atPath: workspace + "/checked.txt") {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try String(contentsOfFile: workspace + "/checked.txt", encoding: .utf8) == "checked")
        #expect(!FileManager.default.fileExists(atPath: path + "/checked.txt"))
        client.close()
        await host.shutdown()
    }
}
