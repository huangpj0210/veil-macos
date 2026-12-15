import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

/// Pins the safety invariant of `EngineState.evictCold`: eviction may only drop
/// terminal state nothing can still need, and every late command or event that
/// arrives afterwards must degrade gracefully instead of throwing or corrupting.
@Suite struct EvictionSafetyTests {
    /// Starts another turn inside an existing thread.
    private func runTurn(_ h: inout Harness, thread: ThreadID, text: String) throws -> TurnID {
        _ = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: text), delivery: .queue, route: nil))
        guard let active = h.thread(thread).activeTurnID else { fatalError("no active turn") }
        return active
    }

    private func complete(_ h: inout Harness, thread: ThreadID, turn: TurnID, native: String) throws {
        let session = h.session(of: turn)
        try h.run(.agentEvents([
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn, event: .turnStarted(nativeTurnID: native)),
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn, event: .turnCompleted(.completed)),
        ]), origin: .system)
        // Turns settle only once their trailing checkpoint effect reports back;
        // the pure harness executes no effects, so feed the completion explicitly.
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(threadID: thread, turnID: turn, phase: .after, ref: "after-\(native)", stats: nil), origin: .system)
        _ = h.takeOutbox()
    }

    @Test func evictionDropsNonLastTerminalTurnsButKeepsActiveWork() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, first) = try h.createThread(project: project)
        let firstTurn = try #require(first)
        try complete(&h, thread: thread, turn: firstTurn, native: "n1")

        let secondTurn = try runTurn(&h, thread: thread, text: "second round")
        try complete(&h, thread: thread, turn: secondTurn, native: "n2")

        // Sanity: both turns terminal before eviction.
        #expect(h.state.turns[firstTurn]?.status.isTerminal == true)
        #expect(h.state.turns[secondTurn]?.status.isTerminal == true)

        var state = h.state
        state.evictCold()
        h.state = state

        // The first turn is neither active nor last nor referenced: evicted.
        #expect(h.state.turns[firstTurn] == nil)
        // The second turn is the thread's last turn: kept.
        #expect(h.state.turns[secondTurn] != nil)
        // The thread record itself is never evicted.
        #expect(h.state.threads[thread] != nil)
    }

    @Test func lateCheckpointForAnEvictedTurnIsGracefullyIgnored() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, first) = try h.createThread(project: project)
        let firstTurn = try #require(first)
        try complete(&h, thread: thread, turn: firstTurn, native: "n1")
        let secondTurn = try runTurn(&h, thread: thread, text: "second round")
        try complete(&h, thread: thread, turn: secondTurn, native: "n2")

        var state = h.state
        state.evictCold()
        h.state = state
        #expect(h.state.turns[firstTurn] == nil)

        // A pathologically late checkpoint command for the evicted turn must not throw.
        let decision = try h.run(.checkpointCaptured(threadID: thread, turnID: firstTurn, phase: .after,
                                                     ref: "deadbeef", stats: ChangeStats(), branch: "main", head: "deadbeef"))
        // The evicted turn stays absent; no phantom state is resurrected.
        #expect(h.state.turns[firstTurn] == nil)
        _ = decision
    }

    @Test func lateAgentEventsForAnEvictedTurnDoNotThrow() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, first) = try h.createThread(project: project)
        let firstTurn = try #require(first)
        let session = h.session(of: firstTurn)
        try complete(&h, thread: thread, turn: firstTurn, native: "n1")
        let secondTurn = try runTurn(&h, thread: thread, text: "second round")
        try complete(&h, thread: thread, turn: secondTurn, native: "n2")

        var state = h.state
        state.evictCold()
        h.state = state
        #expect(h.state.turns[firstTurn] == nil)

        // Trailing output for the evicted turn must degrade instead of poisoning the batch.
        try h.run(.agentEvents([
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: firstTurn, event: .turnCompleted(.completed)),
        ]), origin: .system)
        #expect(h.state.turns[secondTurn] != nil)
    }

    @Test func openRequestsSurviveEvictionEvenWhenTheirTurnIsOld() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, first) = try h.createThread(project: project)
        let firstTurn = try #require(first)

        // Put the first turn into waitingRequest with an open approval.
        let session = h.session(of: firstTurn)
        try h.run(.agentEvents([
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: firstTurn, event: .turnStarted(nativeTurnID: "n1")),
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: firstTurn,
                               event: .requestOpened(AgentRequest(nativeID: "approval-1", kind: .commandApproval, command: "ls"))),
        ]), origin: .system)
        let requestID = try #require(h.state.requests.keys.first)
        #expect(h.state.requests[requestID]?.status == .open)

        // Force several eviction passes; the open request must survive every one.
        for _ in 0..<3 {
            var state = h.state
            state.evictCold()
            h.state = state
        }
        #expect(h.state.requests[requestID]?.status == .open)
        #expect(h.state.turns[firstTurn] != nil, "a turn waiting on a request is not terminal and must be kept")
    }
}
