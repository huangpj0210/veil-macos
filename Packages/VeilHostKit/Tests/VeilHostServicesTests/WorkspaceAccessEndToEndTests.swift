import Darwin
import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

extension TeamEndToEndTests {
    @Test func deniedGitCheckpointFailsBeforeTheAgentStartsAndCanBeRetried() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "other"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let projectPath = try await fixture.repository()
        defer { _ = chmod(projectPath, 0o700) }
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = projectPath })
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let chat: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .group
            $0.projectID = project.projectID
            $0.memberIds = [fox.id]
            $0.leadMemberID = fox.id
        })
        #expect(chmod(projectPath, 0o000) == 0)
        let failed = try await say(client, chat.threadID, "Hello")
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        let model = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[failed.turnID]?.status == .failed })
        #expect(model.turns[failed.turnID]?.error.code == VPErrorCode.workspaceFolderDenied)
        #expect(model.turns[failed.turnID]?.startedAtMs == 0)
        #expect(agents.fox.opened.isEmpty)
        #expect(agents.fox.spoken.isEmpty)

        #expect(chmod(projectPath, 0o700) == 0)
        let retried = try await say(client, chat.threadID, "Try again")
        _ = try await settle(client, chat.threadID, retried.turnID)
        #expect(agents.fox.spoken.map(\.message) == ["Try again"])
    }

    @Test func deniedProjectIsReportedAndCanBeRetried() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "other"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let projectPath = fixture.directory + "/project"
        try FileManager.default.createDirectory(atPath: projectPath, withIntermediateDirectories: true)
        defer { _ = chmod(projectPath, 0o700) }

        #expect(chmod(projectPath, 0o000) == 0)
        do {
            let _: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = projectPath })
            Issue.record("A project without folder access was accepted")
        } catch let error as VPRemoteError {
            #expect(error.code == VPErrorCode.workspaceFolderDenied)
            #expect(error.error.args["path"] == projectPath)
            #expect(error.error.recovery.contains { if case .retry = $0.kind { true } else { false } })
            #expect(error.error.recovery.contains { if case .openSettings = $0.kind { true } else { false } })
        }
        #expect(chmod(projectPath, 0o700) == 0)
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = projectPath })
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let chat: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .group
            $0.projectID = project.projectID
            $0.memberIds = [fox.id]
            $0.leadMemberID = fox.id
        })
        #expect(chmod(projectPath, 0o000) == 0)
        let failed = try await say(client, chat.threadID, "Hello")
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        let failedModel = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[failed.turnID]?.status == .failed })
        #expect(failedModel.turns[failed.turnID]?.error.code == VPErrorCode.workspaceFolderDenied)
        #expect(failedModel.turns[failed.turnID]?.startedAtMs == 0)
        #expect(agents.fox.spoken.isEmpty)

        #expect(chmod(projectPath, 0o700) == 0)
        let retried = try await say(client, chat.threadID, "Try again")
        _ = try await settle(client, chat.threadID, retried.turnID)
        #expect(agents.fox.spoken.map(\.message) == ["Try again"])
    }
}
