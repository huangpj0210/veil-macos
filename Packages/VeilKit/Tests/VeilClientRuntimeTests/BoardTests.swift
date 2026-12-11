import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

private func thread(_ id: String, _ status: VPThreadStatus, lifecycle: VPThreadLifecycle = .active, updated: Int64 = 0,
                    completed: Int64 = 0) -> VPThreadSummary {
    .with {
        $0.id = id
        $0.status = status
        $0.lifecycle = lifecycle
        $0.updatedAtMs = updated
        $0.turnCompletedAtMs = completed
    }
}

@Suite struct BoardTests {
    @Test func columnsFollowTheDerivedStatus() {
        #expect(BoardColumn.of(thread("a", .waitingApproval)) == .needsYou)
        #expect(BoardColumn.of(thread("b", .failed)) == .needsYou)
        #expect(BoardColumn.of(thread("c", .needsReview)) == .review)
        #expect(BoardColumn.of(thread("d", .running)) == .inProgress)
        #expect(BoardColumn.of(thread("e", .idle)) == .inProgress)
        #expect(BoardColumn.of(thread("f", .idle, lifecycle: .done)) == .done)
        #expect(BoardColumn.of(thread("g", .running, lifecycle: .later)) == nil)
        #expect(BoardColumn.of(thread("h", .idle, lifecycle: .archived)) == nil)
    }

    @Test func idleThreadsSinkBelowRunningOnes() {
        let columns = BoardColumn.arrange([thread("idle-new", .idle, updated: 30), thread("run-old", .running, updated: 10),
                                           thread("run-new", .queued, updated: 20), thread("run-new", .queued, updated: 20),
                                           thread("done-1", .idle, lifecycle: .done, completed: 5), thread("done-2", .idle, lifecycle: .done, completed: 9)])
        #expect(columns[.inProgress]?.map(\.id) == ["run-new", "run-old", "idle-new"])
        #expect(columns[.done]?.map(\.id) == ["done-2", "done-1"])
    }

    @Test func durationRunsUntilTheTurnEnds() {
        var running = thread("r", .running)
        running.turnStartedAtMs = 1_000
        #expect(running.turnDuration(now: Date(timeIntervalSince1970: 4)) == .milliseconds(3_000))
        running.turnCompletedAtMs = 2_500
        #expect(running.turnDuration(now: Date(timeIntervalSince1970: 99)) == .milliseconds(1_500))
        #expect(thread("x", .idle).turnDuration(now: Date()) == nil)
    }
}
