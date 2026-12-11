import Foundation
import Testing
@testable import VeilEngine

/// THR-04: `@thread` references ride on the message item and the turn input,
/// self-references and duplicates drop, unknown threads are rejected.
@Suite("ThreadRefTests")
struct ThreadRefTests {
    @Test("references are recorded on the item and carried into the turn input")
    func refsRideOnItemAndInput() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (referenced, _) = try harness.createThread(project: project, message: "First thread")
        let (thread, _) = try harness.createThread(project: project, message: nil)

        let decision = try harness.run(.sendMessage(threadID: thread, message: MessageInput(text: "look at that", threadRefs: [referenced]), delivery: .queue, route: nil))
        guard case let .sent(turn, item, _) = decision.result else { fatalError("not sent") }
        #expect(harness.state.items[item]?.threadRefs == [referenced])
        // The turn starts at once in the harness, so its input already moved
        // into its startTurn effect (earlier effects belong to other threads).
        guard case let .startTurn(effect) = harness.takeOutbox().last(where: { $0.name == "startTurn" }) else { fatalError("no startTurn") }
        #expect(effect.turnID == turn)
        #expect(effect.input.first?.threadRefs == [referenced])
    }

    @Test("steered messages carry references too")
    func steerCarriesRefs() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (referenced, _) = try harness.createThread(project: project, message: "First thread")
        let (thread, turn) = try harness.createThread(project: project, message: "go")
        guard let turn else { fatalError("no turn") }
        try harness.agent(thread, turn, .turnStarted(nativeTurnID: nil))
        _ = harness.takeOutbox()

        let decision = try harness.run(.sendMessage(threadID: thread, message: MessageInput(text: "and that", threadRefs: [referenced]), delivery: .steer, route: nil))
        guard case .sent = decision.result else { fatalError("not sent") }
        guard case let .steerTurn(_, _, input) = harness.takeOutbox().last else { fatalError("no steer effect") }
        #expect(input.threadRefs == [referenced])
    }

    @Test("self-references and duplicates drop, unknown threads are rejected")
    func validation() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (referenced, _) = try harness.createThread(project: project, message: "First thread")
        let (thread, _) = try harness.createThread(project: project, message: nil)

        let decision = try harness.run(.sendMessage(threadID: thread, message: MessageInput(text: "x", threadRefs: [thread, referenced, referenced]), delivery: .queue, route: nil))
        guard case let .sent(_, item, _) = decision.result else { fatalError("not sent") }
        #expect(harness.state.items[item]?.threadRefs == [referenced])

        let ghost = ThreadID("thr_01jf3q6z9ve2s8x4tqk5m7c0bd")
        #expect(throws: (any Error).self) {
            _ = try harness.run(.sendMessage(threadID: thread, message: MessageInput(text: "y", threadRefs: [ghost]), delivery: .queue, route: nil))
        }
    }
}
