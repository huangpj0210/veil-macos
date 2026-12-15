import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct ResetResumeTests {
    @Test func limitedThreadSchedulesAndAutoResumesAfterResetTimestamp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-reset-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = try EngineStore(path: (dir as NSString).appendingPathComponent("host.sqlite"))
        let config = EngineConfig(worktreesRoot: "/tmp/wt", scratchRoot: "/tmp/scratch")
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        let inst = InstanceID("pin_01")
        try await processor.submit(.upsertInstances([
            InstanceRecord(id: inst, driver: "codex", authMode: .vendorCLI, state: .ready,
                           capabilities: Capabilities(permissionModes: [.supervised]), models: []),
        ]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: inst),
                                                                       initialMessage: MessageInput(text: "Start"))), origin: .local)
        guard case let .thread(threadID, turnID?) = created.result else { Issue.record("no thread"); return }
        try await processor.submit(.workspacePrepared(threadID: threadID, result: .success(PreparedWorkspace(path: "/tmp/scratch/s", branch: nil, isGit: false, baseCheckpoint: nil))))
        let sessionID = try #require(await processor.read { $0.turns[turnID]?.sessionID })
        let resetAt = Date(timeIntervalSinceNow: 120)
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .sessionReady(nativeSessionID: "n1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .turnStarted(nativeTurnID: "t1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .turnCompleted(.limited(resetAt: resetAt))),
        ]))

        let limited = try #require(await processor.read { $0.threads[threadID] })
        #expect(limited.status == .limited)
        #expect(limited.limitResetAt == resetAt)
        #expect(limited.resumeAfterResetAt == nil)

        try await processor.submit(CommandEnvelope(
            id: .make(),
            origin: .local,
            issuedAt: Date(timeIntervalSinceNow: 10),
            command: .setResumeAfterReset(threadID: threadID, enabled: true)
        ))
        let armed = try #require(await processor.read { $0 })
        #expect(armed.threads[threadID]?.resumeAfterResetAt == resetAt)
        #expect(!armed.resetResumesDue(at: Date(timeIntervalSinceNow: 60)))
        #expect(armed.resetResumesDue(at: resetAt.addingTimeInterval(1)))

        try await processor.submit(CommandEnvelope(
            id: .make(),
            origin: .system,
            issuedAt: resetAt.addingTimeInterval(1),
            command: .triggerDueResetResumes
        ))
        let resumed = try #require(await processor.read { $0.threads[threadID] })
        #expect(resumed.resumeAfterResetAt == nil)
        #expect(resumed.activeTurnID != nil)
        #expect(resumed.activeTurnID != turnID)
    }
}
