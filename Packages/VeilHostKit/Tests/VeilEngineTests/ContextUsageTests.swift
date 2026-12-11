import Testing
@testable import VeilEngine

@Suite struct ContextUsageTests {
    private let original = ContextUsage(usedTokens: 800, windowTokens: 1000, autoCompactTokens: 900)
    private let recent = ContextUsage(usedTokens: 200, windowTokens: 1000)

    private func setUp() throws -> (Harness, ThreadID, TurnID) {
        var h = Harness()
        h.state.instances[h.codex]?.capabilities.compaction = true
        let project = try h.addProject(git: false)
        let (thread, first) = try h.createThread(project: project)
        let turn = try #require(first)
        try h.agent(thread, turn, .sessionReady(nativeSessionID: "main"), .turnStarted(nativeTurnID: "one"),
                    .usageUpdated(Usage(inputTokens: 4200)), .contextUpdated(original), .turnCompleted(.completed))
        return (h, thread, turn)
    }

    private func send(_ text: String, to thread: ThreadID, in h: inout Harness, route: ModelSelection? = nil) throws -> TurnID {
        let decision = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: text), delivery: .queue, route: route))
        guard case let .sent(turn, _, _) = decision.result else { throw DomainError("no_turn") }
        return turn
    }

    @Test func occupancyStaysWithTheDefaultSessionAcrossRoutesAndSwitches() throws {
        var (h, thread, first) = try setUp()
        let other = ModelSelection(instance: h.kiro)
        let route = try send("One-off", to: thread, in: &h, route: other)
        try h.agent(thread, route, .sessionReady(nativeSessionID: "other"), .turnStarted(nativeTurnID: "two"),
                    .contextUpdated(recent), .turnCompleted(.completed))
        #expect(h.thread(thread).context?.usage == original)
        #expect(h.turn(first).usage?.inputTokens == 4200)
        try h.run(.setSelection(threadID: thread, selection: other, runtimeMode: nil, workMode: nil))
        #expect(h.thread(thread).context == nil)
        let next = try send("Switch", to: thread, in: &h)
        #expect(h.thread(thread).context?.usage == recent)
        try h.agent(thread, next, .turnCompleted(.completed))
        try h.run(.setSelection(threadID: thread, selection: ModelSelection(instance: h.codex), runtimeMode: nil, workMode: nil))
        _ = try send("Resume", to: thread, in: &h)
        #expect(h.thread(thread).context?.usage == original)
        try h.run(.setSelection(threadID: thread, selection: ModelSelection(instance: h.codex, model: "different"), runtimeMode: nil, workMode: nil))
        #expect(h.thread(thread).context == nil)
    }

    @Test func compactionKeepsANewReadingOrWaitsForALateUpdate() throws {
        var (h, thread, first) = try setUp()
        let compact = try send("/compact", to: thread, in: &h)
        try h.agent(thread, compact, .turnStarted(nativeTurnID: "compact"), .turnCompleted(.completed))
        #expect(h.thread(thread).context == nil)
        try h.agent(thread, compact, .contextUpdated(recent))
        try h.agent(thread, first, .contextUpdated(original))
        #expect(h.thread(thread).context?.usage == recent)
        let second = try send("/compact", to: thread, in: &h)
        let empty = ContextUsage(usedTokens: 0)
        try h.agent(thread, second, .turnStarted(nativeTurnID: "again"), .contextUpdated(empty), .turnCompleted(.completed))
        #expect(h.thread(thread).context?.usage == empty)
        try h.agent(thread, second, .contextUpdated(nil))
        #expect(h.thread(thread).context == nil)
    }

    @Test func unsuccessfulCompactionDoesNotDiscardTheLastMeasurement() throws {
        var (h, thread, _) = try setUp()
        let compact = try send("/compact", to: thread, in: &h)
        try h.agent(thread, compact, .turnStarted(nativeTurnID: "compact"), .turnCompleted(.interrupted))
        #expect(h.thread(thread).context?.usage == original)
    }

    @Test func delayedUpdatesCannotUndoAResetAfterARoutedTurn() throws {
        var (h, thread, first) = try setUp()
        let route = try send("One-off", to: thread, in: &h, route: ModelSelection(instance: h.kiro))
        try h.agent(thread, route, .turnStarted(nativeTurnID: "other"), .turnCompleted(.completed))
        let compact = try send("/compact", to: thread, in: &h)
        try h.agent(thread, compact, .turnStarted(nativeTurnID: "compact"), .turnCompleted(.completed))
        try h.agent(thread, first, .contextUpdated(original))
        #expect(h.thread(thread).context == nil)
        try h.agent(thread, compact, .contextUpdated(recent))
        #expect(h.thread(thread).context?.usage == recent)
    }
}
