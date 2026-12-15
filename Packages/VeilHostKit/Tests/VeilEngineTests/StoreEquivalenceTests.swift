import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("StoreEquivalenceTests")
struct StoreEquivalenceTests {
    // MARK: - INV-16: Event Replay ≡ Live SQLite Projection

    @Test("T2.3 / INV-16: Replaying event log through EngineStore.project matches live committed SQLite tables")
    func eventReplayMatchesLiveProjection() async throws {
        let dir = NSTemporaryDirectory() + "veil-inv16-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let storeLive = try EngineStore(path: dir + "/live.sqlite")
        let storeReplay = try EngineStore(path: dir + "/replay.sqlite")
        let cfg = EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch")
        var state = try storeLive.load(config: cfg, bootID: "boot-inv16").state
        var clock: TimeInterval = 1_760_000_000

        func run(_ cmd: Command, origin: Origin = .local) throws -> Decision {
            clock += 1
            let env = CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: clock), command: cmd)
            let d = try Decider.decide(env, state: state)
            _ = try storeLive.commit(envelope: env, decision: d)
            state = d.state
            return d
        }

        let inst = InstanceID.make()
        _ = try run(.upsertInstances([InstanceRecord(
            id: inst, driver: "codex", authMode: .vendorCLI, state: .ready,
            capabilities: Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess]), models: []
        )]), origin: .system)
        let projDec = try run(.addProject(rootPath: dir + "/repo", name: "repo", git: GitInfo(isRepository: true, defaultBranch: "main")))
        guard case let .project(projID, _) = projDec.result else {
            Issue.record("Missing project"); return
        }
        let thrDec = try run(.createThread(NewThread(
            projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: inst),
            runtimeMode: .auto, initialMessage: MessageInput(text: "Build")
        )))
        guard case let .thread(thrID, turn1?) = thrDec.result, let sess1 = state.turns[turn1]?.sessionID else {
            Issue.record("Missing thread/turn"); return
        }

        _ = try run(.checkpointCaptured(threadID: thrID, turnID: turn1, phase: .before, ref: "cp0", stats: nil), origin: .system)
        _ = try run(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .sessionReady(nativeSessionID: "ns1")),
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .turnStarted(nativeTurnID: "nt1")),
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Hello ")),
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "world! 🌍")),
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .itemCompleted(AgentItem(nativeID: "m1", kind: .assistantMessage, status: .completed, text: "Hello world! 🌍"))),
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "swift test"))),
        ]), origin: .system)
        if let reqID = state.openRequests(presentedIn: thrID).first?.id {
            _ = try run(.respondToRequest(requestID: reqID, decision: RequestDecision(kind: .accept)))
            _ = try run(.decisionDelivered(requestID: reqID, delivery: .sent), origin: .system)
        }
        _ = try run(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .turnCompleted(.completed)),
        ]), origin: .system)
        _ = try run(.checkpointCaptured(threadID: thrID, turnID: turn1, phase: .after, ref: "cp1", stats: ChangeStats(files: 1, additions: 3, deletions: 1)), origin: .system)

        // Browser pages (normal + incognito)
        let normalPage = SurfaceID.make()
        let privPage = SurfaceID.make()
        _ = try run(.browser(.pageOpened(BrowserPageSeed(id: normalPage, threadID: thrID, origin: .user, url: "https://example.com", title: "Normal"))))
        _ = try run(.browser(.pageOpened(BrowserPageSeed(id: privPage, threadID: thrID, origin: .user, url: "https://secret.invalid", title: "Secret", incognito: true))))
        _ = try run(.browser(.pageClosed(page: privPage)))

        // Replay all events from live DB into fresh replay DB
        let page = try #require(try storeLive.events(after: 0, limit: 10_000))
        try await storeReplay.pool.write { db in
            for stored in page.events {
                try EngineStore.project(stored.payload, into: db)
            }
        }

        try await expectTableEqual("project", orderCol: "id", as: ProjectRecord.self)
        try await expectTableEqual("instance", orderCol: "id", as: InstanceRecord.self)
        try await expectTableEqual("session", orderCol: "id", as: SessionRecord.self)
        try await expectTableEqual("thread", orderCol: "id", as: ThreadRecord.self)
        try await expectTableEqual("turn", orderCol: "id", as: TurnRecord.self)
        try await expectTableEqual("item", orderCol: "id", as: ItemRecord.self)
        try await expectTableEqual("request", orderCol: "id", as: RequestRecord.self)
        try await expectTableEqual("browser_space", orderCol: "thread_id", as: BrowserSpaceRecord.self)
        try await expectTableEqual("browser_page", orderCol: "id", as: BrowserPageRecord.self)

        func expectTableEqual<T: Decodable & Equatable>(_ table: String, orderCol: String, as type: T.Type) async throws {
            let liveData = try await storeLive.pool.read { db in
                try Data.fetchAll(db, sql: "SELECT data FROM \(table) ORDER BY \(orderCol)")
            }
            let replayData = try await storeReplay.pool.read { db in
                try Data.fetchAll(db, sql: "SELECT data FROM \(table) ORDER BY \(orderCol)")
            }
            #expect(liveData.count == replayData.count, "Table '\(table)' row count diverged")
            let liveRecords = try liveData.map { try EngineStore.decode(type, $0) }
            let replayRecords = try replayData.map { try EngineStore.decode(type, $0) }
            #expect(liveRecords == replayRecords, "Table '\(table)' decoded records diverged between live commit and event replay")
        }
    }

    // MARK: - INV-17: Text Chunk Consolidation Equivalence

    @Test("T2.3 / INV-17: Streaming UTF-8/CJK/emoji chunks consolidate identically to live itemText with zero leftover chunk rows")
    func textChunkConsolidationEquivalence() async throws {
        let dir = NSTemporaryDirectory() + "veil-inv17-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let store = try EngineStore(path: dir + "/host.sqlite")
        let cfg = EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch")
        var state = try store.load(config: cfg, bootID: "boot-inv17").state
        var clock: TimeInterval = 1_760_000_000

        func run(_ cmd: Command, origin: Origin = .local) throws -> Decision {
            clock += 1
            let env = CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: clock), command: cmd)
            let d = try Decider.decide(env, state: state)
            _ = try store.commit(envelope: env, decision: d)
            state = d.state
            return d
        }

        let inst = InstanceID.make()
        _ = try run(.upsertInstances([InstanceRecord(id: inst, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])]), origin: .system)
        let projDec = try run(.addProject(rootPath: "/Users/me/src/app", name: "app", git: GitInfo(isRepository: false, defaultBranch: nil, currentBranch: nil)))
        guard case let .project(projID, _) = projDec.result else {
            Issue.record("Missing project"); return
        }
        let thrDec = try run(.createThread(NewThread(projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: inst), runtimeMode: .auto, initialMessage: MessageInput(text: "hi"))))
        guard case let .thread(thrID, turn1?) = thrDec.result, let sess1 = state.turns[turn1]?.sessionID else {
            Issue.record("Missing thread"); return
        }
        _ = try run(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .sessionReady(nativeSessionID: "ns")),
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .turnStarted(nativeTurnID: "nt")),
        ]), origin: .system)

        let chunks = ["Alpha ", "中文测试 ", "🚀✨ ", "", "\nLine2\t", String(repeating: "z", count: 512), " End."]
        var expected = ""
        for chunk in chunks {
            expected += chunk
            _ = try run(.agentEvents([
                AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .textDelta(nativeItemID: "stream-1", kind: .assistantMessage, text: chunk)),
            ]), origin: .system)
        }

        let itemID = try #require(state.items.values.first(where: { $0.turnID == turn1 && $0.kind == .assistantMessage })?.id)
        #expect(try store.itemText(itemID) == expected)

        _ = try run(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: sess1, turnID: turn1, event: .itemCompleted(AgentItem(nativeID: "stream-1", kind: .assistantMessage, status: .completed, text: nil))),
        ]), origin: .system)

        #expect(try store.itemText(itemID) == expected)
        let remainingChunks = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM item_text_chunk WHERE item_id = ?", arguments: [itemID.rawValue]) ?? -1
        }
        #expect(remainingChunks == 0)
    }

    // MARK: - INV-20 & Suspect-5: Evicted + Hydrated ≡ Un-evicted Differential Oracle

    @Test("T2.3 / INV-20 & Suspect-5: Evict-then-hydrate before Decider matches un-evicted state across turn/request/rollback commands")
    func evictedPlusHydratedMatchesUnevicted() throws {
        let dir = NSTemporaryDirectory() + "veil-inv20-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let store = try EngineStore(path: dir + "/host.sqlite")
        let cfg = EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch")
        var fullState = try store.load(config: cfg, bootID: "boot-inv20").state
        var evictedState = fullState
        var clock: TimeInterval = 1_760_000_000

        @discardableResult
        func lockstep(_ cmd: Command, origin: Origin = .local) throws -> Decision {
            clock += 1
            let id = CommandID.make()
            let now = Date(timeIntervalSince1970: clock)
            let env = CommandEnvelope(id: id, origin: origin, issuedAt: now, command: cmd)

            // Hydrate evictedState exactly as CommandProcessor does before decide
            let refs = cmd.references
            try store.hydrate(&evictedState, turns: refs.turns, requests: refs.requests, threadTurnsFrom: refs.threadTurnsFrom)

            var fullErr: String?
            var evictErr: String?
            var dFull: Decision?
            var dEvict: Decision?
            do { dFull = try Decider.decide(env, state: fullState) } catch let e as DomainError { fullErr = e.code }
            do { dEvict = try Decider.decide(env, state: evictedState) } catch let e as DomainError { evictErr = e.code }

            #expect(fullErr == evictErr, "Error code mismatch on \(cmd): full=\(String(describing: fullErr)) evicted=\(String(describing: evictErr))")
            guard let df = dFull, let de = dEvict else {
                throw DomainError(fullErr ?? "unknown")
            }
            #expect(df.result == de.result, "Result mismatch on \(cmd)")
            #expect(df.events.map(\.kindName) == de.events.map(\.kindName), "Emitted event kinds diverged on \(cmd)")
            #expect(df.outbox.map(\.effect) == de.outbox.map(\.effect), "Outbox effects diverged on \(cmd)")

            _ = try store.commit(envelope: env, decision: df)
            fullState = df.state
            evictedState = de.state
            evictedState.evictCold()
            return df
        }

        let inst = InstanceID.make()
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        caps.rollback = true
        caps.resume = true
        _ = try lockstep(.upsertInstances([InstanceRecord(id: inst, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: caps, models: [])]), origin: .system)
        let proj = try lockstep(.addProject(rootPath: dir + "/repo", name: "repo", git: GitInfo(isRepository: true, defaultBranch: "main")))
        guard case let .project(projID, _) = proj.result else { Issue.record("Missing proj"); return }

        // Turn 1
        let tRes = try lockstep(.createThread(NewThread(projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: inst), runtimeMode: .auto, initialMessage: MessageInput(text: "t1"))))
        guard case let .thread(thrID, turn1?) = tRes.result, let s1 = fullState.turns[turn1]?.sessionID else {
            Issue.record("Missing turn1"); return
        }
        _ = try lockstep(.checkpointCaptured(threadID: thrID, turnID: turn1, phase: .before, ref: "cp0", stats: nil), origin: .system)
        _ = try lockstep(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: s1, turnID: turn1, event: .sessionReady(nativeSessionID: "ns")),
            AgentEventEnvelope(threadID: thrID, sessionID: s1, turnID: turn1, event: .turnStarted(nativeTurnID: "nt1")),
            AgentEventEnvelope(threadID: thrID, sessionID: s1, turnID: turn1, event: .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "ls"))),
        ]), origin: .system)
        let req1 = try #require(fullState.openRequests(presentedIn: thrID).first?.id)
        _ = try lockstep(.respondToRequest(requestID: req1, decision: RequestDecision(kind: .accept)))
        _ = try lockstep(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: s1, turnID: turn1, event: .turnCompleted(.completed)),
        ]), origin: .system)
        _ = try lockstep(.checkpointCaptured(threadID: thrID, turnID: turn1, phase: .after, ref: "cp1", stats: ChangeStats(files: 1, additions: 1, deletions: 0)), origin: .system)

        // Turn 2 & Turn 3 so turn1 becomes cold and gets evicted!
        let t2Send = try lockstep(.sendMessage(threadID: thrID, message: MessageInput(text: "t2"), delivery: .queue, route: nil))
        guard case let .sent(turn2, _, _) = t2Send.result else { Issue.record("Missing turn2"); return }
        _ = try lockstep(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: s1, turnID: turn2, event: .turnStarted(nativeTurnID: "nt2")),
            AgentEventEnvelope(threadID: thrID, sessionID: s1, turnID: turn2, event: .turnCompleted(.completed)),
        ]), origin: .system)
        _ = try lockstep(.checkpointCaptured(threadID: thrID, turnID: turn2, phase: .after, ref: "cp2", stats: nil), origin: .system)

        // Confirm turn1 & req1 ARE actually evicted from evictedState before exercising them via hydrate
        #expect(evictedState.turns[turn1] == nil)
        #expect(evictedState.requests[req1] == nil)

        // Commands targeting cold evicted turn1 & req1 must match fullState identically via hydrate
        _ = try lockstep(.decisionDelivered(requestID: req1, delivery: .sent), origin: .system)
        _ = try lockstep(.agentEvents([
            AgentEventEnvelope(threadID: thrID, sessionID: s1, turnID: turn1, event: .decisionConfirmed(req1)),
        ]), origin: .system)
        _ = try lockstep(.recordRollback(threadID: thrID, targetTurnID: turn1, restoredCheckpoint: "cp0", safetyCheckpoint: "scp", rolledBackTurns: 1), origin: .system)
    }
}
