import Foundation
import VeilProtocol

extension DecisionContext {
    /// A turn whose stored native session cannot be resumed goes back to the
    /// head of its thread's queue with the input it was issued with, and the
    /// scheduler starts it again on a fresh session. Returns false when the
    /// turn has to fail instead.
    ///
    /// Only a refused resume qualifies: the session was rejected before the
    /// agent saw the input, so nothing ran and nothing can run twice. A failure
    /// that leaves that open is never replayed. One restart per turn: a second
    /// loss means the agent cannot open a session at all.
    mutating func restartAfterLostSession(_ record: TurnRecord, input: [TurnInput]) -> Bool {
        var turn = record
        // A fresh session has nothing to compact (§8.7): that turn fails, and
        // the next message carries the thread over instead.
        guard turn.status == .starting, turn.restartedAfterLostSession != true, !turn.interruptRequested,
              !turn.compaction, !input.isEmpty,
              var thread = state.threads[turn.threadID], thread.activeTurnID == turn.id,
              thread.lifecycle != .archived, thread.lifecycle != .done else { return false }

        turn.status = .queued
        turn.restartedAfterLostSession = true
        // The executor adds the handoff block again, for the new session. A
        // divider the turn already has stays its own: `start` reuses it.
        turn.pendingInput = input.filter { $0.handoffFrom == nil }
        turn.sessionID = nil
        turn.startedAt = nil
        put(turn)

        thread.activeTurnID = nil
        thread.queuedTurnIDs.insert(turn.id, at: 0)
        put(thread)
        scheduleAfterSettlement = true
        return true
    }
}
