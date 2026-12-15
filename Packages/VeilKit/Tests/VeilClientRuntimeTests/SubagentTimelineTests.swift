import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct SubagentTimelineTests {
    private func item(_ id: String, _ start: Int64, _ end: Int64, turn: String = "parent") -> VPItem {
        .with {
            $0.id = id
            $0.turnID = turn
            $0.createdAtMs = start
            $0.updatedAtMs = end
            $0.status = end == 0 ? .inProgress : .completed
        }
    }

    @Test func overlapCountsWallTimeOnceAndIgnoresHandoffs() throws {
        let children = [item("c", 30, 50), item("b", 20, 40), item("a", 10, 40), item("d", 40, 60)]
        let parent = VPTurn.with {
            $0.id = "parent"
            $0.startedAtMs = 1
            $0.completedAtMs = 80
            $0.usage.inputTokens = 123
        }
        let result = SubagentTimeline.sections(native: children, turns: [parent], delegated: [], nowMs: 200)
        let group = try #require(result.first)
        #expect(group.lanes.map(\.id) == ["a", "b", "c", "d"])
        #expect(group.bounds == 1..<80)
        #expect(group.peak == 3)
        #expect(group.parallelMs == 30)
        #expect(!group.isLive)
        #expect(group.turn?.usage.inputTokens == 123)
    }

    @Test func childCanFinishAfterTheParentAndDuplicatesAreReplaced() {
        let parent = VPTurn.with { $0.id = "parent"; $0.startedAtMs = 5; $0.completedAtMs = 40 }
        let children = [item("a", 10, 0), item("b", 30, 0), item("a", 10, 30), item("c", 80, 90, turn: "other")]
        let groups = SubagentTimeline.sections(native: children, turns: [parent], delegated: [], nowMs: 100)
        #expect(groups.map(\.id) == [.turn("other"), .turn("parent")])
        #expect(groups.last?.bounds == 5..<100)
        #expect(groups.last?.lanes.count == 2)
        #expect(groups.last?.peak == 1)
        #expect(groups.last?.parallelMs == 0)
        #expect(groups.last?.isLive == true)
    }

    @Test func untimedRowsAreKeptWithoutInventingActivity() throws {
        let thread = VPThreadSummary.with {
            $0.id = "child"
            $0.turnStartedAtMs = 21
            $0.status = .waitingApproval
        }
        let idle = VPThreadSummary.with {
            $0.id = "idle"
            $0.turnStartedAtMs = 20
            $0.status = .idle
        }
        let invalid = [item("x", 0, 25), item("y", 21, 10)]
        let results = SubagentTimeline.sections(native: invalid, turns: [], delegated: [thread, idle], nowMs: 50)
        let native = try #require(results.first)
        #expect(native.bounds == nil && native.lanes.count == 2 && native.peak == 0)
        let delegated = try #require(results.last)
        #expect(delegated.id == .delegated)
        #expect(delegated.bounds == 21..<50)
        #expect(delegated.peak == 1)
        #expect(delegated.lanes.first?.interval == nil)
    }
}
