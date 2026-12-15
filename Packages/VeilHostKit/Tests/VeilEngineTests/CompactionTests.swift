import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

private func temporaryStore() throws -> EngineStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-tests-\(UUID().uuidString)").path
    return try EngineStore(path: (directory as NSString).appendingPathComponent("host.sqlite"))
}

private let config = EngineConfig(worktreesRoot: "/tmp/wt", scratchRoot: "/tmp/scratch")
private let agy = InstanceID("pin_02jf3q6z9ve2s8x4tqk5m7c0bd")

private func compactingInstance() -> InstanceRecord {
    var capabilities = Capabilities(permissionModes: [.supervised])
    capabilities.compaction = true
    return InstanceRecord(id: agy, driver: "antigravity", authMode: .vendorCLI, state: .ready, capabilities: capabilities, models: [])
}

/// THR-13: a bare `/compact` is a maintenance turn routed to the agent's own
/// compaction, guarded by capability and by there being anything to compact.
@Suite struct CompactionTests {
    private func threadWithContent(_ processor: CommandProcessor) async throws -> (ThreadID, SessionID) {
        try await processor.submit(.upsertInstances([compactingInstance()]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: agy),
                                                                       initialMessage: MessageInput(text: "Hello"))), origin: .local)
        guard case let .thread(threadID, turn?) = created.result else { throw DomainError("test.setup") }
        // The scratch workspace is preparing; finish preparation so the turn starts.
        try await processor.submit(.workspacePrepared(threadID: threadID, result: .success(PreparedWorkspace(path: "/tmp/scratch/x", branch: nil, isGit: false, baseCheckpoint: nil))))
        let sessionID = try #require(await processor.read { $0.turns[turn]?.sessionID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .sessionReady(nativeSessionID: "native-1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .turnStarted(nativeTurnID: "n1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .turnCompleted(.completed)),
        ]))
        return (threadID, sessionID)
    }

    @Test func compactionTurnRunsThroughTheAgentWithAMarker() async throws {
        let store = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        let (threadID, _) = try await threadWithContent(processor)
        let sent = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: " /compact\n"), delivery: .queue, route: nil),
                                              origin: .local)
        guard case let .sent(turn, _, _) = sent.result else { Issue.record("not sent"); return }
        let state = await processor.read { $0 }
        let record = try #require(state.turns[turn])
        #expect(record.compaction)
        // The maintenance turn starts like any other and the effect carries the flag.
        let reloaded = try store.load(config: config, bootID: "b")
        let effect = try #require(reloaded.outbox.compactMap { entry -> StartTurnEffect? in
            guard case let .startTurn(start) = entry.effect else { return nil }
            return start
        }.last)
        #expect(effect.compaction)
        // The timeline row is an in-progress notice that settles with the turn.
        let marker = try #require(state.items.values.first { $0.kind == .notice && $0.turnID == turn })
        #expect(marker.notice?.code == "compaction")
        #expect(marker.status == .inProgress)
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: record.sessionID!, turnID: turn, event: .turnStarted(nativeTurnID: "n2")),
            AgentEventEnvelope(threadID: threadID, sessionID: record.sessionID!, turnID: turn, event: .contextUpdated(ContextUsage(usedTokens: 18_000, windowTokens: 200_000))),
            AgentEventEnvelope(threadID: threadID, sessionID: record.sessionID!, turnID: turn, event: .turnCompleted(.completed)),
        ]))
        let settled = await processor.read { $0.items[marker.id] }
        #expect(settled?.status == .completed)
        #expect(settled?.notice?.args["after"] == "18000")
        #expect(settled?.notice?.args["window"] == "200000")
    }

    @Test func compactionNoticeCapturesBeforeAndAfterTokens() async throws {
        let store = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        let (threadID, sessionID) = try await threadWithContent(processor)
        let firstTurn = try #require(await processor.read { $0.threads[threadID]?.lastTurnID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn,
                               event: .contextUpdated(ContextUsage(usedTokens: 120_000, windowTokens: 200_000))),
        ]))

        let sent = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "/compact"), delivery: .queue, route: nil),
                                              origin: .local)
        guard case let .sent(turn, _, _) = sent.result else { Issue.record("not sent"); return }
        let markerBefore = try #require(await processor.read { $0.items.values.first { $0.kind == .notice && $0.turnID == turn } })
        #expect(markerBefore.notice?.args["before"] == "120000")
        #expect(markerBefore.notice?.args["window"] == "200000")

        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .turnStarted(nativeTurnID: "n2")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn,
                               event: .contextUpdated(ContextUsage(usedTokens: 24_000, windowTokens: 200_000))),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .turnCompleted(.completed)),
        ]))
        let markerAfter = try #require(await processor.read { $0.items[markerBefore.id] })
        #expect(markerAfter.notice?.args["before"] == "120000")
        #expect(markerAfter.notice?.args["after"] == "24000")
        #expect(markerAfter.notice?.args["window"] == "200000")
    }

    @Test func compactionRequiresTheCapability() async throws {
        let processor = try CommandProcessor(store: temporaryStore(), config: config, bootID: "b", effects: nil)
        var capabilities = Capabilities(permissionModes: [.supervised])
        capabilities.compaction = false
        try await processor.submit(.upsertInstances([InstanceRecord(id: agy, driver: "kiro", authMode: .vendorCLI, state: .ready,
                                                                    capabilities: capabilities, models: [])]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: agy))),
                                                 origin: .local)
        guard case let .thread(threadID, _) = created.result else { Issue.record("no thread"); return }
        do {
            _ = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "/compact"), delivery: .queue, route: nil), origin: .local)
            Issue.record("compaction without capability was accepted")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.turnCompactionUnsupported)
        }
    }

    @Test func compactionWithNothingToCompactIsRejected() async throws {
        let processor = try CommandProcessor(store: temporaryStore(), config: config, bootID: "b", effects: nil)
        try await processor.submit(.upsertInstances([compactingInstance()]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: agy))),
                                                 origin: .local)
        guard case let .thread(threadID, _) = created.result else { Issue.record("no thread"); return }
        do {
            _ = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "/compact"), delivery: .queue, route: nil), origin: .local)
            Issue.record("compaction of an empty session was accepted")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.turnNothingToCompact)
        }
    }

    @Test func compactionWithArgumentsStaysANormalTurn() async throws {
        let processor = try CommandProcessor(store: temporaryStore(), config: config, bootID: "b", effects: nil)
        let (threadID, _) = try await threadWithContent(processor)
        let sent = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "/compact focus on the parser"),
                                                           delivery: .queue, route: nil), origin: .local)
        guard case let .sent(turn, _, _) = sent.result else { Issue.record("not sent"); return }
        let record = await processor.read { $0.turns[turn] }
        #expect(record?.compaction == false)
    }

    @Test func compactionTurnRefusesSteers() async throws {
        let processor = try CommandProcessor(store: temporaryStore(), config: config, bootID: "b", effects: nil)
        var profile = compactingInstance()
        profile.capabilities.steer = true
        try await processor.submit(.upsertInstances([profile]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: agy),
                                                                       initialMessage: MessageInput(text: "Hello"))), origin: .local)
        guard case let .thread(threadID, firstTurn?) = created.result else { throw DomainError("test.setup") }
        try await processor.submit(.workspacePrepared(threadID: threadID, result: .success(PreparedWorkspace(path: "/tmp/scratch/x", branch: nil, isGit: false, baseCheckpoint: nil))))
        let sessionID = try #require(await processor.read { $0.turns[firstTurn]?.sessionID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .sessionReady(nativeSessionID: "native-1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .turnStarted(nativeTurnID: "n1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .turnCompleted(.completed)),
        ]))
        let sent = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "/compact"), delivery: .queue, route: nil),
                                              origin: .local)
        guard case let .sent(compactionTurn, _, _) = sent.result else { Issue.record("not sent"); return }
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: compactionTurn, event: .turnStarted(nativeTurnID: "n2")),
        ]))
        do {
            _ = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "wait"), delivery: .steer, route: nil), origin: .local)
            Issue.record("steering into a compaction turn was accepted")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.turnSteerUnsupported)
        }
    }

    @Test func queuedMessageSkipsPendingCompaction() async throws {
        let processor = try CommandProcessor(store: temporaryStore(), config: config, bootID: "b", effects: nil)
        try await processor.submit(.upsertInstances([compactingInstance()]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: agy),
                                                                       initialMessage: MessageInput(text: "First"))), origin: .local)
        guard case let .thread(threadID, firstTurn?) = created.result else { throw DomainError("test.setup") }
        try await processor.submit(.workspacePrepared(threadID: threadID, result: .success(PreparedWorkspace(path: "/tmp/scratch/x", branch: nil, isGit: false, baseCheckpoint: nil))))
        let sessionID = try #require(await processor.read { $0.turns[firstTurn]?.sessionID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .sessionReady(nativeSessionID: "native-1")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .turnStarted(nativeTurnID: "n1")),
        ]))
        // While turn 1 is running, queue `/compact` and then a real user message.
        let compactSent = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "/compact"), delivery: .queue, route: nil),
                                                     origin: .local)
        let followUpSent = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "Actually run tests"), delivery: .queue, route: nil),
                                                      origin: .local)
        guard case let .sent(compactTurn, _, true) = compactSent.result,
              case let .sent(followUpTurn, _, true) = followUpSent.result else {
            Issue.record("expected both turns to queue")
            return
        }
        // Completing turn 1 triggers schedule(): leading queued compaction is skipped so the user message starts right away.
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .turnCompleted(.completed)),
        ]))
        let state = await processor.read { $0 }
        #expect(state.turns[compactTurn]?.status == .interrupted)
        #expect(state.turns[followUpTurn]?.status == .starting)
        #expect(state.threads[threadID]?.activeTurnID == followUpTurn)
        #expect(state.threads[threadID]?.queuedTurnIDs.isEmpty == true)
    }
}
