import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct WorkspacePermissionDeciderTests {
    @Test func afterCheckpointPermissionFailureSettlesAndReportsTheError() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let first = try #require(turn)
        try h.agent(thread, first, .turnStarted(nativeTurnID: nil))
        let send = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "Next"), delivery: .queue, route: nil))
        guard case let .sent(second, _, queued) = send.result else { Issue.record("expected queued turn"); return }
        #expect(queued)
        _ = h.takeOutbox()
        try h.agent(thread, first, .turnCompleted(.completed))
        #expect(h.thread(thread).settlingTurnID == first)
        _ = h.takeOutbox()
        let failure = DomainError(VPErrorCode.workspaceFolderDenied, ["path": "/project"])
        #expect(throws: DomainError(VPErrorCode.notAuthorized)) {
            try h.run(.workspaceCheckpointFailed(threadID: thread, turnID: first, error: failure))
        }
        try h.run(.workspaceCheckpointFailed(threadID: thread, turnID: first, error: failure), origin: .system)
        #expect(h.thread(thread).settlingTurnID == nil)
        #expect(h.turn(first).status == .completed)
        #expect(h.turn(second).status == .starting)
        #expect(h.state.items.values.contains { $0.threadID == thread && $0.turnID == first && $0.kind == .error && $0.error == failure })
        #expect(h.takeOutbox().map(\.name) == ["checkpoint.before", "startTurn"])
    }
}
