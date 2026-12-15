import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct DecisionDeliveryTests {
    private func answer(_ h: inout Harness) throws -> (ThreadID, TurnID, RequestID) {
        let project = try h.addProject()
        let (thread, created) = try h.createThread(project: project)
        let turn = try #require(created)
        try h.agent(thread, turn, .sessionReady(nativeSessionID: "s"), .turnStarted(nativeTurnID: "t"),
                    .requestOpened(AgentRequest(nativeID: "r", kind: .commandApproval, command: "swift test")))
        let request = try #require(h.state.requests.values.first)
        _ = h.takeOutbox()
        try h.run(.respondToRequest(requestID: request.id, decision: .init(kind: .accept)))
        #expect(h.state.requests[request.id]?.resolution?.delivery == .pending)
        #expect(h.thread(thread).pendingRequestCount == 0)
        #expect(h.takeOutbox().count == 1)
        return (thread, turn, request.id)
    }

    @Test(arguments: [true, false])
    func nativeAckWinsRaces(ackFirst: Bool) throws {
        var h = Harness()
        let (thread, turn, id) = try answer(&h)
        if ackFirst { try h.agent(thread, turn, .decisionConfirmed(id)) }
        try h.run(.decisionDelivered(requestID: id, delivery: .sent), origin: .system)
        if !ackFirst { #expect(h.state.requests[id]?.resolution?.delivery == .sent) }
        try h.agent(thread, turn, .decisionConfirmed(id))
        try h.run(.decisionDelivered(requestID: id, delivery: .uncertain), origin: .system)
        #expect(h.state.requests[id]?.resolution?.delivery == .confirmed)
        #expect(h.takeOutbox().isEmpty)
    }

    @Test(arguments: [DecisionDelivery.failed, .uncertain])
    func lostAnswerNeverReopensOrResends(_ delivery: DecisionDelivery) throws {
        var h = Harness()
        let (_, _, id) = try answer(&h)
        try h.run(.decisionDelivered(requestID: id, delivery: delivery), origin: .system)
        #expect(h.state.requests[id]?.resolution?.delivery == delivery)
        #expect(throws: DomainError.self) {
            try h.run(.respondToRequest(requestID: id, decision: .init(kind: .accept)))
        }
        #expect(h.takeOutbox().isEmpty)
    }

    @Test func snapshotShowsTheSameLatestDecisionsToChildAndPresentingThread() throws {
        var h = Harness()
        let (thread, _, id) = try answer(&h)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let parent = h.thread(thread)
        var child = parent
        child.id = .make()
        child.parentThreadID = thread
        let example = try #require(h.state.requests[id])
        try store.pool.write { db in
            try EngineStore.project(.thread(parent), into: db)
            try EngineStore.project(.thread(child), into: db)
            for i in (0..<25).reversed() {
                var request = example
                request.id = RequestID("req_\(i)")
                request.threadID = child.id
                request.resolution?.resolvedAt = Date(timeIntervalSince1970: Double(i))
                request.resolution?.delivery = i == 0 ? .confirmed : .sent
                try EngineStore.project(.request(request), into: db)
            }
        }
        for owner in [child.id, parent.id] {
            let snapshot = try #require(try store.threadSnapshot(owner, window: 1, maxTextBytes: 20))
            #expect(snapshot.recentDecisions.map(\.id) == (5..<25).reversed().map { RequestID("req_\($0)") })
        }
    }

    @Test func secondRestartStillFindsDecisionsAfterProcessOutboxWasDiscarded() async throws {
        var h = Harness()
        let (thread, _, id) = try answer(&h)
        let request = try #require(h.state.requests[id])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let config = EngineConfig(worktreesRoot: root.path, scratchRoot: root.path)
        let owner = h.thread(thread)
        // Simulate the persistence boundary left by a process interrupted during recovery.
        try await store.pool.write { db in
            try EngineStore.project(.thread(owner), into: db)
            try EngineStore.project(.request(request), into: db)
        }
        let first = try store.load(config: config, bootID: "first")
        #expect(first.outbox.isEmpty)
        let restarted = try CommandProcessor(store: store, config: config, bootID: "second", effects: nil)
        try await restarted.submit(.recoverAfterRestart)
        let snapshot = try #require(try store.threadSnapshot(thread, window: 1, maxTextBytes: 20))
        #expect(snapshot.recentDecisions.first?.resolution?.delivery == .uncertain)
        let final = try store.load(config: config, bootID: "last")
        #expect(final.outbox.isEmpty)
    }

    @Test func restartMarksPendingDeliveryUncertain() throws {
        var h = Harness()
        let (_, _, id) = try answer(&h)
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.state.requests[id]?.resolution?.delivery == .uncertain)
        #expect(h.takeOutbox().allSatisfy { if case .deliverDecision = $0 { false } else { true } })
    }
}
