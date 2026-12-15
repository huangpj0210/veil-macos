import Foundation
import Testing
@testable import VeilEngine

@Suite struct ResumeTests {
    @Test func summaryIsBoundToCompletedTurnAndCannotReplaceExplicitTitle() throws {
        var h = Harness()
        h.state.config.summaryEffects = true
        let project = try h.addProject(git: false)
        let spec = NewThread(projectID: project, title: "Mine", workspaceMode: .main, selection: .init(instance: h.codex),
                             initialMessage: .init(text: "request"))
        guard case let .thread(id, first?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        try h.agent(id, first, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
        #expect(h.takeOutbox().contains(.summarize(id, first)))
        let summary = Command.summaryReady(id, first, title: "replacement", summary: "complete")
        #expect(throws: DomainError.self) { try h.run(summary, origin: .agent(id)) }
        try h.run(summary, origin: .system)
        #expect(h.thread(id).title == "Mine")
        #expect(h.thread(id).completionSummary == "complete")
        try h.run(.sendMessage(threadID: id, message: .init(text: "next"), delivery: .queue, route: nil))
        try h.run(summary, origin: .system)
        #expect(h.thread(id).completionSummary == nil)
    }

    @Test func interruptedTurnCanResumeOnlyOnce() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (id, first) = try h.createThread(project: project)
        let turn = try #require(first)
        try h.agent(id, turn, .turnStarted(nativeTurnID: "start"))
        let resume = Command.resumeAfterRestart(id, turn, "context")
        #expect(throws: DomainError.self) { try h.run(resume) }
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(throws: DomainError.self) { try h.run(resume, origin: .agent(id)) }
        try h.run(resume)
        let next = try #require(h.thread(id).activeTurnID)
        #expect(next != turn)
        #expect(h.state.items[h.turn(next).inputItemIDs[0]]?.notice?.code == "turn.resumed")
        #expect(throws: DomainError.self) { try h.run(resume) }
    }
}
