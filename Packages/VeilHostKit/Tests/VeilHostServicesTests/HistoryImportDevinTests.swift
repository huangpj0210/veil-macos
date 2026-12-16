import Foundation
import GRDB
import Testing
import VeilProtocol
@testable import VeilHostServices

@Suite("Devin session store import")
struct HistoryImportDevinTests {
    @Test func expandsCompactedChainsAndSkipsInternalNodes() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent(".local/share/devin/cli")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("token = \"secret-devin-token\"".utf8).write(to: home.appendingPathComponent(".local/share/devin/credentials.toml"))
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("sessions.db").path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE sessions (id TEXT PRIMARY KEY, working_directory TEXT NOT NULL, last_activity_at INTEGER,
                                       title TEXT, main_chain_id INTEGER, hidden INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE message_nodes (session_id TEXT NOT NULL, node_id INTEGER NOT NULL, parent_node_id INTEGER,
                                            chat_message TEXT NOT NULL, metadata TEXT);
                """)
            func node(_ session: String, _ id: Int, _ parent: Int?, _ message: String, _ role: String, _ text: String,
                      user: Bool = false, summarizedFrom: Int? = nil) throws {
                let chat: [String: Any] = ["message_id": message, "role": role, "content": text,
                                           "metadata": ["is_user_input": user ? true as Any : NSNull()]]
                let meta: [String: Any] = ["summarized_from": summarizedFrom.map { $0 as Any } ?? NSNull()]
                try db.execute(sql: "INSERT INTO message_nodes VALUES (?, ?, ?, ?, ?)", arguments: [
                    session, id, parent,
                    String(decoding: try JSONSerialization.data(withJSONObject: chat), as: UTF8.self),
                    String(decoding: try JSONSerialization.data(withJSONObject: meta), as: UTF8.self)
                ])
            }
            try node("compact", 0, nil, "s", "system", "You are Devin")
            try node("compact", 1, 0, "u1", "user", "First question", user: true)
            try node("compact", 2, 1, "a1", "assistant", "First answer")
            try node("compact", 3, 2, "t1", "user", "tool output")
            try node("compact", 4, 3, "u2", "user", "Second question", user: true)
            try node("compact", 5, 4, "a2", "assistant", "Second answer")
            try node("compact", 6, 2, "u-branch", "user", "Abandoned edit", user: true)
            try node("compact", 10, nil, "s", "system", "You are Devin")
            try node("compact", 11, 10, "u1", "user", "First question", user: true)
            try node("compact", 12, 11, "sum", "system", "Summary of the previous thread", summarizedFrom: 5)
            try node("compact", 13, 12, "u3", "user", "Third question", user: true)
            try node("compact", 14, 13, "a3", "assistant", "Third answer")
            try node("undated", 0, nil, "u", "user", "Missing timestamp", user: true)
            try node("hidden", 0, nil, "h", "user", "Hidden", user: true)
            try db.execute(sql: """
                INSERT INTO sessions VALUES ('compact', '/tmp/demo', 1800000000, 'Compacted work', 14, 0),
                                            ('hidden', '/tmp/demo', 1800000001, NULL, 0, 1),
                                            ('undated', '/tmp/demo', NULL, NULL, 0, 0)
                """)
        }

        let found = HistoryImporter.scan(homeDirectory: home.path)
        let item = try #require(found.only)
        #expect(item.source == .devinDesktop && item.source.driver == "devin" && item.source.client == .desktop)
        #expect(item.sessionID == "compact" && item.title == "Compacted work" && item.projectPath == "/tmp/demo")
        #expect(item.updatedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(item.messages.map(\.text) == [
            "First question", "First answer", "Second question", "Second answer", "Third question", "Third answer"
        ])
        #expect(!item.transcriptPreview.contains("secret-devin-token"))
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
