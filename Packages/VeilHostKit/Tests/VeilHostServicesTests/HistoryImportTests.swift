import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite("Local agent history import (ONB-18)")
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

    @Test func separatesAgentsAndClientsAndSkipsMirroredOrInternalMessages() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ path: String, _ content: String) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
        try write(".codex/sessions/main.jsonl", """
        {"type":"session_meta","payload":{"id":"shared","originator":"Codex Desktop","source":"vscode"}}
        {"type":"response_item","payload":{"role":"user","content":[{"text":"<environment_context>cwd</environment_context>"}]}}
        {"type":"response_item","payload":{"role":"user","content":[{"text":"# AGENTS.md instructions for demo"}]}}
        {"type":"response_item","payload":{"role":"user","content":[{"text":"# Files mentioned by the user: a.png\\n## My request:\\nFix layout"}]}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Fix layout"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"Done"}}
        {"type":"response_item","payload":{"role":"assistant","content":[{"text":"Done"}]}}
        """)
        try write(".codex/sessions/child.jsonl", """
        {"type":"session_meta","payload":{"source":{"subagent":{"thread_spawn":{}}}}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Subtask"}}
        """)
        try write(".claude/projects/demo/main.jsonl", """
        {"type":"user","entrypoint":"claude-desktop-3p","sessionId":"shared","message":{"content":"Review changes"}}
        {"type":"custom-title","customTitle":"Review"}
        """)
        try write(".claude/projects/demo/cli.jsonl", """
        {"type":"user","entrypoint":"cli","sessionId":"cli","message":{"content":"Hello"}}
        """)
        try write(".codex/sessions/large.jsonl", """
        {"type":"session_meta","payload":{"source":"cli"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Before"}}
        \(String(repeating: "x", count: 2_200_000))
        {"type":"event_msg","payload":{"type":"agent_message","message":"After"}}
        """)
        let found = HistoryImporter.scan(homeDirectory: home.path)
        #expect(found.count == 4)
        #expect(found.filter { $0.sessionID == "shared" }.count == 2)
        let desktop = try #require(found.first { $0.source == .codexDesktop })
        #expect(desktop.title == "Fix layout")
        #expect(desktop.messageCount == 2)
        #expect(!desktop.transcriptPreview.contains("AGENTS"))
        #expect(found.first { $0.source == .claudeDesktop }?.title == "Review")
        #expect(found.first { $0.source == .claudeCLI }?.title == "Hello")
        #expect(found.first { $0.source == .codexCLI }?.transcriptPreview.contains("After") == true)
    }

    @Test func sameIDInFourClientsKeepsSeparateImportTargets() async throws {
        let fixture = Fixture()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }
        let sources: [HistorySource] = [.codexDesktop, .codexCLI, .claudeDesktop, .claudeCLI]
        for source in sources {
            let codex = source.driver == "codex"
            let base = home.appendingPathComponent(codex ? ".codex/sessions" : ".claude/projects/demo")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let record: String
            if codex {
                let origin = source.client == .cli ? "codex_cli_rs" : "Codex Desktop"
                let client = source.client == .cli ? "cli" : "vscode"
                record = """
                {"type":"session_meta","payload":{"id":"shared","source":"\(client)","originator":"\(origin)"}}
                {"type":"event_msg","payload":{"type":"user_message","message":"\(source.rawValue)"}}
                """
            } else {
                let entry = source.client == .cli ? "cli" : "claude-desktop"
                record = """
                {"type":"user","sessionId":"shared","entrypoint":"\(entry)","message":{"content":"\(source.rawValue)"}}
                """
            }
            try Data(record.utf8).write(to: base.appendingPathComponent(source.rawValue + ".jsonl"))
        }
        #expect(HistoryImporter.scan(homeDirectory: home.path, limit: 1).count == 4)
        let host = try await fixture.start(others: [ReplayDriver(kind: "claude"), ReplayDriver(kind: "codex")])
        defer { Task { await host.shutdown() } }
        let sessions = await host.context.scanHistoryImport(homeDirectory: home.path).sessions
        let ids = sources.map { $0.rawValue + ":shared" }
        #expect(Set(sessions.map(\.sessionID)) == Set(ids))
        let result = try await host.context.runHistoryImport(
            .with { $0.sessionIds = ids }, commandID: CommandID.make().rawValue,
            origin: .local, homeDirectory: home.path
        )
        #expect(result.importedThreadIds.count == 4)
        #expect(!result.hasFailure)
        for (id, source) in zip(result.importedThreadIds, sources) {
            let threadID = try #require(ThreadID(validating: id))
            let target = await host.context.processor.read { state -> (String?, String?) in
                guard let thread = state.threads[threadID] else { return (nil, nil) }
                return (thread.title, state.instances[thread.selection.instance]?.driver)
            }
            #expect(target.0 == source.rawValue)
            #expect(target.1 == source.driver)
        }
    }

    @Test func mixedBatchRequiresMatchingAgentsBeforeCreatingThreads() async throws {
        let fixture = Fixture()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }
        for folder in [".claude/projects", ".codex/sessions"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data("""
        {"type":"user","entrypoint":"cli","message":{"content":"First"}}
        """.utf8).write(to: home.appendingPathComponent(".claude/projects/shared.jsonl"))
        try Data("""
        {"type":"event_msg","payload":{"type":"user_message","message":"Second"}}
        """.utf8).write(to: home.appendingPathComponent(".codex/sessions/shared.jsonl"))
        let host = try await fixture.start(others: [ReplayDriver(kind: "claude")])
        defer { Task { await host.shutdown() } }
        let scan = await host.context.scanHistoryImport(homeDirectory: home.path)
        #expect(scan.sessions.allSatisfy { $0.preview.isEmpty })
        let ids = scan.sessions.map(\.sessionID)
        let previews = await host.context.scanHistoryImport(homeDirectory: home.path, includePreview: true)
        #expect(previews.sessions.first { $0.source == "claude_cli" }?.preview.first?.text == "First")
        #expect(previews.sessions.allSatisfy { $0.preview.first?.fromUser == true })
        #expect(Set(ids) == ["claude_cli:shared", "codex_sessions:shared"])
        for (selection, code) in [(ids, VPErrorCode.providerNotFound), (["shared"], VPErrorCode.invalidArgument)] {
            do {
                _ = try await host.context.runHistoryImport(
                    .with { $0.sessionIds = selection }, commandID: CommandID.make().rawValue,
                    origin: .local, homeDirectory: home.path
                )
                Issue.record("Expected batch rejection")
            } catch let error as DomainError {
                #expect(error.code == code)
            }
        }
        #expect(await host.context.processor.read { $0.threads.isEmpty })
        let result = try await host.context.runHistoryImport(
            .with { $0.sessionIds = ["claude:shared"] }, commandID: CommandID.make().rawValue,
            origin: .local, homeDirectory: home.path
        )
        #expect(result.importedThreadIds.count == 1)
        #expect(await host.context.processor.read { $0.threads.values.first?.title } == "First")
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

        let host = try await fixture.start(others: [ReplayDriver(kind: "codex")])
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
        let spec = HandoffSpec(itemID: marker, afterOrdinal: 0, beforeOrdinal: 100, fromDriver: "codex", toDriver: "codex",
                               resumed: false, afterTurnOrdinal: 0)
        let handedOff = try host.context.store.handoffItems(in: importedID, for: turnID, spec: spec, limit: 10, maxTextBytes: 4096)
        #expect(handedOff.items.map(\.text) == history.map(\.text))
    }
}
