import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct AuditTests {
    @Test func onlyControllerChangesAreRecordedAndPaginationIsStable() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try EngineStore(path: url.appendingPathComponent("audit.sqlite").path)
        let thread = ThreadID.make()
        var space = BrowserSpaceRecord(threadID: thread, now: Date())
        let state = EngineState(config: .init(worktreesRoot: "/tmp", scratchRoot: "/tmp"), bootID: "test")
        for next in [BrowserController.none, .agent(thread), .agent(thread), .human(hold: .takeover), .none] {
            space.controller = next
            let envelope = CommandEnvelope(id: .make(), origin: .local, issuedAt: Date(), command: .recoverAfterRestart)
            _ = try store.commit(envelope: envelope, decision: Decision(events: [.browserSpace(space)], outbox: [], result: .none, state: state))
        }
        let first = try store.auditEntries(before: 0, limit: 2)
        #expect(first.entries.map(\.outcome) == ["none", "takeover"] && first.next != 0)
        #expect(first.entries.map(\.previous) == ["takeover", "agent"])
        let second = try store.auditEntries(before: first.next, limit: 2)
        #expect(second.entries.map(\.outcome) == ["agent"] && second.next == 0)
    }

    @Test func neverExportsCommandArgumentsOrArbitraryBinaries() {
        #expect(EngineStore.commandSummary("git push https://secret@server/x") == "git push …")
        #expect(EngineStore.commandSummary("sh -c 'private command'") == "sh …")
        #expect(EngineStore.commandSummary("SECRET=private swift build") == "…")
        #expect(EngineStore.commandSummary("/home/user/folder/private-script") == "…")
        #expect(EngineStore.commandSummary(nil).isEmpty)
    }

    @Test func mobileControlChangesAreAudited() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try EngineStore(path: url.appendingPathComponent("audit.sqlite").path)
        let thread = ThreadID.make()
        let state = EngineState(config: .init(worktreesRoot: "/tmp", scratchRoot: "/tmp"), bootID: "test")
        for (prev, next) in [("human", "agent"), ("agent", "takeover")] {
            let envelope = CommandEnvelope(id: .make(), origin: .local, issuedAt: Date(),
                                           command: .recordMobileControl(threadID: thread, previous: prev, outcome: next))
            let event = EventPayload.mobileControl(MobileControlAuditRecord(threadID: thread, previous: prev, outcome: next))
            _ = try store.commit(envelope: envelope, decision: Decision(events: [event], outbox: [], result: .none, state: state))
        }
        let page = try store.auditEntries(before: 0, limit: 10)
        #expect(page.entries.map(\.kind) == ["deviceControl", "deviceControl"])
        #expect(page.entries.map(\.previous) == ["agent", "human"])
        #expect(page.entries.map(\.outcome) == ["takeover", "agent"])
        #expect(page.entries.map(\.threadID) == [thread.rawValue, thread.rawValue])
    }
}
