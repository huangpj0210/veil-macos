import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite("Local CLI history import (ONB-18)")
struct HistoryImportTests {
    @Test func scansJsonlTranscriptsAndNeverTouchesAuthFiles() throws {
        let fm = FileManager.default
        let home = NSTemporaryDirectory() + "veil-history-\(UUID().uuidString)"
        defer { try? fm.removeItem(atPath: home) }

        let claudeDir = (home as NSString).appendingPathComponent(".claude/projects/demo-app")
        let codexDir = (home as NSString).appendingPathComponent(".codex/sessions/2026/12/12")
        try fm.createDirectory(atPath: claudeDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: codexDir, withIntermediateDirectories: true)

        // Decoy auth/credentials file that must never be picked up as a session.
        try Data("{\"apiKey\":\"sk-secret-must-never-leak\"}".utf8)
            .write(to: URL(fileURLWithPath: (home as NSString).appendingPathComponent(".codex/auth.json")))
        try Data("{\"token\":\"secret-claude-token\"}".utf8)
            .write(to: URL(fileURLWithPath: (home as NSString).appendingPathComponent(".claude/.credentials.json")))

        let claudeTranscript = """
        {"type":"user","sessionId":"cl-ses-1","cwd":"/tmp/demo-app","message":{"role":"user","content":"Audit the authentication middleware"}}
        {"type":"assistant","sessionId":"cl-ses-1","message":{"role":"assistant","content":[{"type":"text","text":"Checked auth middleware and found 0 blockers."}]}}
        """
        try Data(claudeTranscript.utf8)
            .write(to: URL(fileURLWithPath: (claudeDir as NSString).appendingPathComponent("cl-ses-1.jsonl")))

        let codexTranscript = """
        {"type":"session_meta","payload":{"id":"cx-ses-1","cwd":"/tmp/demo-app"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Refactor database migrations"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"Consolidated migration steps."}}
        """
        try Data(codexTranscript.utf8)
            .write(to: URL(fileURLWithPath: (codexDir as NSString).appendingPathComponent("rollout.jsonl")))

        let found = HistoryImporter.scan(homeDirectory: home)
        #expect(found.count == 2)
        #expect(Set(found.map(\.sessionID)) == ["cl-ses-1", "cx-ses-1"])
        for entry in found {
            #expect(!entry.transcriptPreview.contains("sk-secret-must-never-leak"))
            #expect(!entry.transcriptPreview.contains("secret-claude-token"))
        }
    }

    @Test func importsSelectedCandidateIntoNewThread() async throws {
        let fm = FileManager.default
        let home = NSTemporaryDirectory() + "veil-history-host-\(UUID().uuidString)"
        let fixture = Fixture()
        defer {
            try? fm.removeItem(atPath: home)
            try? fm.removeItem(atPath: fixture.directory)
            try? fm.removeItem(atPath: fixture.socket)
        }

        let codexDir = (home as NSString).appendingPathComponent(".codex/sessions")
        let projectDir = (home as NSString).appendingPathComponent("repos/demo")
        try fm.createDirectory(atPath: codexDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
        try Data("""
        {"type":"session_meta","payload":{"id":"import-1","cwd":"\(projectDir)"}}
        {"type":"response_item","payload":{"role":"developer","content":[{"text":"hidden instructions"}]}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Explain the sync engine"}}
        {"type":"event_msg","payload":{"id":"message-2","type":"agent_message","message":"Original response."}}
        """.utf8).write(to: URL(fileURLWithPath: (codexDir as NSString).appendingPathComponent("import-1.jsonl")))

        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "m1", text: "Continued imported session.")]]))
        defer { Task { await host.shutdown() } }

        let response = try await host.context.runHistoryImport(
            VPHistoryImportRunRequest.with { $0.sessionIds = ["import-1"] },
            commandID: CommandID.make().rawValue,
            origin: .local,
            homeDirectory: home
        )
        #expect(response.importedThreadIds.count == 1)
        let importedID = try #require(ThreadID(validating: response.importedThreadIds[0]))
        let thread = await host.context.processor.read { $0.threads[importedID] }
        #expect(thread?.title == "Explain the sync engine")
        #expect(thread?.projectID != nil)
        #expect(thread?.workspaceMode == .main)
        #expect(thread?.activeTurnID == nil)
        #expect(thread?.queuedTurnIDs.isEmpty == true)
        #expect(try host.context.store.turns(in: importedID).isEmpty)
        let history = try host.context.store.items(in: importedID, before: nil, limit: 10, maxTextBytes: 4096).items
        #expect(history.map(\.item.kind) == [.userMessage, .assistantMessage])
        #expect(history.map(\.text) == ["Explain the sync engine", "Original response."])
        #expect(history.allSatisfy { $0.item.turnID == nil && $0.item.status == .completed })
        let receipt = try await host.context.processor.submit(.sendMessage(threadID: importedID, message: .init(text: "Continue"),
                                                                           delivery: .queue, route: nil), origin: .local)
        guard case let .sent(turnID, _, _) = receipt.result else { throw CancellationError() }
        let turn = try #require(try host.context.store.turns(in: importedID).first)
        let marker = try #require(turn.handoffItemID)
        let spec = HandoffSpec(itemID: marker, afterOrdinal: 0, beforeOrdinal: 100, fromDriver: "codex", toDriver: "replay",
                               resumed: false, afterTurnOrdinal: 0)
        let handedOff = try host.context.store.handoffItems(in: importedID, for: turnID, spec: spec, limit: 10, maxTextBytes: 4096)
        #expect(handedOff.items.map(\.text) == history.map(\.text))
    }
}
