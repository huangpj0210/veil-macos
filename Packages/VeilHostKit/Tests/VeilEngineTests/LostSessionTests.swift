import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

/// A native session the agent no longer has (pruned transcript, a CLI data
/// directory that was reset). Resuming it fails the same way every time.
@Suite struct LostSessionTests {
    private let lost = DomainError(VPErrorCode.providerSessionLost, ["driver": "codex"])

    private func threadOnCodex() throws -> (Harness, ThreadID, TurnID) {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (thread, turn) = try h.createThread(project: project)
        let first = try #require(turn)
        try h.agent(thread, first, .sessionReady(nativeSessionID: "codex-1"), .turnStarted(nativeTurnID: "t1"),
                    .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Planned it."), .turnCompleted(.completed))
        _ = h.takeOutbox()
        return (h, thread, first)
    }

    private func starts(_ h: inout Harness) -> [StartTurnEffect] {
        h.takeOutbox().compactMap { effect in if case let .startTurn(start) = effect { start } else { nil } }
    }

    private func send(_ h: inout Harness, _ thread: ThreadID, _ text: String) throws -> (TurnID, StartTurnEffect?) {
        let sent = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: text), delivery: .queue, route: nil))
        guard case let .sent(turn, _, _) = sent.result else { throw DomainError("test.no_turn") }
        return (turn, starts(&h).last)
    }

    /// The host passes the turn's input back only when the resume was refused.
    /// The same turn then starts again on a fresh session.
    @Test func aRefusedResumeRestartsTheSameTurnOnceOnAFreshSession() throws {
        var (h, thread, first) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let lostSession = h.session(of: first)

        let (attempt, start) = try send(&h, thread, "Continue")
        let issued = try #require(start)
        #expect(issued.sessionID == lostSession)
        #expect(issued.resumeNativeSessionID == "codex-1")
        let userInput = issued.input
        #expect(userInput.map(\.text) == ["Continue"])

        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: userInput), origin: .system)

        // Not failed: the same turn is starting again, on a new session.
        let restarted = starts(&h)
        #expect(restarted.count == 1)
        let fresh = try #require(restarted.first)
        #expect(fresh.turnID == attempt)
        #expect(fresh.sessionID != lostSession)
        #expect(fresh.resumeNativeSessionID == nil)
        #expect(fresh.input == userInput)
        #expect(h.turn(attempt).status == .starting)
        #expect(h.turn(attempt).error == nil)
        #expect(h.turn(attempt).restartedAfterLostSession == true)
        #expect(h.thread(thread).activeTurnID == attempt)
        #expect(h.thread(thread).queuedTurnIDs.isEmpty)
        // The lost session is never resumed again.
        let record = try #require(h.state.sessions[lostSession])
        #expect(record.status == .closed)
        #expect(record.nativeSessionID == nil)
        // The fresh session has seen nothing of the thread: it gets the context.
        let handoff = try #require(fresh.handoff)
        #expect(!handoff.resumed && handoff.afterOrdinal == 0)
        #expect(h.state.items[handoff.itemID]?.notice?.code == "context.sync")

        try h.agent(thread, attempt, .sessionReady(nativeSessionID: "codex-2"), .turnStarted(nativeTurnID: "t2"),
                    .textDelta(nativeItemID: "m2", kind: .assistantMessage, text: "Continued."), .turnCompleted(.completed))
        #expect(h.turn(attempt).status == .completed)
        #expect(h.state.sessions[fresh.sessionID]?.nativeSessionID == "codex-2")
        #expect(h.thread(thread).activeSessionID == fresh.sessionID)
    }

    /// One restart per turn. A second loss fails it instead of looping, and
    /// the message after that starts fresh.
    @Test func aSecondLossFailsTheTurnAndTheNextMessageStartsFresh() throws {
        var (h, thread, first) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let lostSession = h.session(of: first)
        let (attempt, start) = try send(&h, thread, "Continue")
        let input = try #require(start).input

        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: input), origin: .system)
        #expect(h.turn(attempt).status == .starting)
        let second = try #require(starts(&h).first)

        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: input), origin: .system)
        #expect(h.turn(attempt).status == .failed)
        #expect(h.turn(attempt).error?.code == VPErrorCode.providerSessionLost)
        // The failed turn says what to do next.
        #expect(h.turn(attempt).error?.recovery == [.retry])
        #expect(starts(&h).isEmpty)
        #expect(h.thread(thread).activeTurnID == nil)
        #expect(h.state.sessions[second.sessionID]?.status == .closed)

        // The next message opens another fresh session and carries the thread over.
        let (retry, next) = try send(&h, thread, "Continue again")
        let fresh = try #require(next)
        #expect(fresh.sessionID != lostSession && fresh.sessionID != second.sessionID)
        #expect(fresh.resumeNativeSessionID == nil)
        let handoff = try #require(fresh.handoff)
        #expect(!handoff.resumed && handoff.afterOrdinal == 0)
        try h.agent(thread, retry, .sessionReady(nativeSessionID: "codex-2"), .turnStarted(nativeTurnID: "t2"), .turnCompleted(.completed))
        #expect(h.state.sessions[fresh.sessionID]?.nativeSessionID == "codex-2")
        #expect(h.thread(thread).activeSessionID == fresh.sessionID)
    }

    /// Reported once the session is open, "lost" is about the live process:
    /// the host did not vouch that nothing was sent, and the stored session
    /// may still be resumable. No restart, and the session is kept.
    @Test func aSessionLostAfterTheOpenKeepsTheStoredSession() throws {
        var (h, thread, first) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let session = h.session(of: first)
        let (attempt, _) = try send(&h, thread, "Continue")
        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false), origin: .system)
        #expect(h.turn(attempt).status == .failed)
        #expect(h.turn(attempt).restartedAfterLostSession == nil)
        #expect(h.turn(attempt).error?.recovery.isEmpty == true)
        #expect(h.state.sessions[session]?.nativeSessionID == "codex-1")
        #expect(h.state.sessions[session]?.status == .parked)

        let (_, next) = try send(&h, thread, "Again")
        #expect(next?.sessionID == session)
        #expect(next?.resumeNativeSessionID == "codex-1")
    }

    /// The user pressed stop while the session was opening: stay stopped.
    @Test func aStopRequestedDuringTheOpenIsNotOverriddenByARestart() throws {
        var (h, thread, first) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let lostSession = h.session(of: first)
        let (attempt, start) = try send(&h, thread, "Continue")
        let input = try #require(start).input
        try h.run(.interruptTurn(threadID: thread))
        #expect(h.turn(attempt).interruptRequested)
        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: input), origin: .system)
        #expect(h.turn(attempt).status.isTerminal)
        #expect(starts(&h).isEmpty)
        // The session is gone all the same.
        #expect(h.state.sessions[lostSession]?.status == .closed)
        #expect(h.state.sessions[lostSession]?.nativeSessionID == nil)
    }

    /// A fresh session has nothing to compact, so `/compact` fails instead.
    @Test func aCompactionTurnIsNotRestartedOnAnEmptySession() throws {
        var (h, thread, first) = try threadOnCodex()
        h.state.instances[h.codex]?.capabilities.compaction = true
        try h.run(.recoverAfterRestart, origin: .system)
        let lostSession = h.session(of: first)
        let (attempt, start) = try send(&h, thread, "/compact")
        let issued = try #require(start)
        #expect(issued.compaction)
        #expect(issued.resumeNativeSessionID == "codex-1")

        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: issued.input), origin: .system)
        #expect(h.turn(attempt).status == .failed)
        #expect(h.turn(attempt).error?.code == VPErrorCode.providerSessionLost)
        // Trying the same command again would have nothing to compact either.
        #expect(h.turn(attempt).error?.recovery.isEmpty == true)
        #expect(starts(&h).isEmpty)
        #expect(h.state.sessions[lostSession]?.nativeSessionID == nil)
    }

    /// A restarted turn keeps its place: messages queued behind it stay behind it.
    @Test func aRestartedTurnStaysAheadOfQueuedMessages() throws {
        var (h, thread, _) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let (attempt, start) = try send(&h, thread, "First")
        let input = try #require(start).input
        let (later, laterStart) = try send(&h, thread, "Second")
        #expect(laterStart == nil)
        #expect(h.thread(thread).queuedTurnIDs == [later])

        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: input), origin: .system)
        #expect(h.thread(thread).activeTurnID == attempt)
        #expect(h.thread(thread).queuedTurnIDs == [later])
        #expect(h.turn(later).status == .queued)
        #expect(starts(&h).map(\.turnID) == [attempt])
    }

    /// A turn that already carried a context divider keeps that one: the
    /// restart fills it for the fresh session instead of adding a second.
    @Test func aRestartFillsTheTurnsOwnContextDivider() throws {
        var (h, thread, first) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let session = h.session(of: first)
        // A turn that never reached the agent leaves the session one turn behind.
        let (missed, _) = try send(&h, thread, "Never arrives")
        try h.run(.turnStartFailed(turnID: missed, error: DomainError(VPErrorCode.providerProtocolError), sessionIsLive: false),
                  origin: .system)
        _ = h.takeOutbox()

        let (attempt, start) = try send(&h, thread, "Continue")
        let issued = try #require(start)
        #expect(issued.sessionID == session)
        let catchUp = try #require(issued.handoff)
        #expect(catchUp.resumed)

        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: issued.input), origin: .system)
        let fresh = try #require(starts(&h).first)
        #expect(fresh.sessionID != session)
        #expect(fresh.input == issued.input)
        let handoff = try #require(fresh.handoff)
        #expect(handoff.itemID == catchUp.itemID)
        #expect(!handoff.resumed && handoff.afterOrdinal == 0)
        let dividers = h.state.items.values.filter { $0.turnID == attempt && $0.kind == .agentSwitch }
        #expect(dividers.count == 1)
        #expect(dividers.first?.status == .inProgress)
    }

    /// The handoff block the executor put ahead of the message is its own
    /// addition: a restart builds a new one and must not carry the old.
    @Test func aRestartDropsAHandoffBlockFromTheReturnedInput() throws {
        var (h, thread, _) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let (attempt, start) = try send(&h, thread, "Continue")
        let issued = try #require(start).input
        let marker = try #require(issued.first).itemID
        let sent = [TurnInput(itemID: marker, text: "<veil_handoff>stale</veil_handoff>", handoffFrom: "codex")] + issued

        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: false, restartInput: sent), origin: .system)
        #expect(try #require(starts(&h).first).input == issued)
    }

    /// Any other open failure says nothing about the stored session: keep it.
    @Test func otherOpenFailuresKeepTheResumableSession() throws {
        var (h, thread, first) = try threadOnCodex()
        try h.run(.recoverAfterRestart, origin: .system)
        let session = h.session(of: first)
        for code in [VPErrorCode.providerProtocolError, VPErrorCode.providerProcessExited, VPErrorCode.providerNotLoggedIn,
                     VPErrorCode.providerRateLimited] {
            let (attempt, start) = try send(&h, thread, "Continue")
            #expect(start?.resumeNativeSessionID == "codex-1", "\(code)")
            try h.run(.turnStartFailed(turnID: attempt, error: DomainError(code), sessionIsLive: false), origin: .system)
            #expect(h.turn(attempt).status == .failed, "\(code)")
            #expect(h.state.sessions[session]?.nativeSessionID == "codex-1", "\(code)")
            #expect(h.state.sessions[session]?.status == .parked, "\(code)")
        }
    }

    /// A session that is still live in this host process is not touched,
    /// whatever the failure says.
    @Test func aLiveSessionSurvivesASessionLostError() throws {
        var (h, thread, first) = try threadOnCodex()
        let session = h.session(of: first)
        let (attempt, start) = try send(&h, thread, "Continue")
        let input = try #require(start).input
        try h.run(.turnStartFailed(turnID: attempt, error: lost, sessionIsLive: true, restartInput: input), origin: .system)
        #expect(h.turn(attempt).status == .failed)
        #expect(starts(&h).isEmpty)
        #expect(h.state.sessions[session]?.nativeSessionID == "codex-1")
        #expect(h.state.sessions[session]?.status != .closed)
        #expect(h.state.liveSessions.contains(session))
    }
}
