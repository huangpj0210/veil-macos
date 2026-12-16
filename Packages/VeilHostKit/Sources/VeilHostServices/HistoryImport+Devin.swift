import Darwin
import Foundation
import GRDB
import VeilEngine
import VeilWorkspace

extension HistoryImporter {
    /// Devin keeps sessions in one SQLite store shared by its desktop app and
    /// CLI. It is opened read-only. Only session rows and message nodes are
    /// read; credentials.toml beside it is never touched.
    static func scanDevin(home: String, limit: Int, cache: Cache, next: inout Cache) -> [HistorySessionCandidate] {
        let path = (home as NSString).appendingPathComponent(".local/share/devin/cli/sessions.db")
        guard PathTools.canonical(path) == path else { return [] }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return [] }
        var config = GRDB.Configuration()
        config.readonly = true
        config.busyMode = .timeout(2)
        guard let queue = try? DatabaseQueue(path: path, configuration: config) else { return [] }
        var candidates: [HistorySessionCandidate] = []
        var entries: [String: Cache.Entry] = [:]
        do {
            try queue.read { db in
                let sessions = try Row.fetchAll(db, sql: """
                    SELECT id, working_directory, title, last_activity_at, main_chain_id FROM sessions
                    WHERE hidden = 0 AND main_chain_id IS NOT NULL ORDER BY last_activity_at DESC, id DESC
                    """)
                for session in sessions where candidates.count < limit {
                    try Task.checkCancellation()
                    guard let id = try? session.decode(String.self, forColumn: "id"),
                          let head = try? session.decode(Int64.self, forColumn: "main_chain_id"),
                          let timestamp = try? session.decode(Int64.self, forColumn: "last_activity_at") else { continue }
                    let updatedAt = Date(timeIntervalSince1970: Double(timestamp))
                    let key = path + "#" + id
                    let entry: Cache.Entry
                    if let cached = cache.entries[key], cached.modified == updatedAt, cached.size == Int(head) {
                        entry = cached
                    } else {
                        let parsed = try devinSession(db, id: id, head: head, title: session.decode(String?.self, forColumn: "title"),
                                                      projectPath: session.decode(String?.self, forColumn: "working_directory"),
                                                      path: path, updatedAt: updatedAt)
                        entry = Cache.Entry(modified: updatedAt, size: Int(head), changed: timespec(), inode: 0, candidate: parsed)
                    }
                    entries[key] = entry
                    if let item = entry.candidate { candidates.append(item) }
                }
            }
        } catch { return [] }
        next.entries.merge(entries) { $1 }
        return candidates
    }

    private struct DevinNode {
        let parent: Int64?
        let summarizedFrom: Int64?
        let messageID: String?
        let role: String?
        let text: String?
    }

    /// Nodes form a forest. Compaction starts a new chain whose summary node
    /// points at the previous head, so expand summaries back into the turns
    /// they replaced and drop the copies compaction carries forward.
    private static func devinSession(
        _ db: Database, id: String, head: Int64, title: String?, projectPath: String?, path: String, updatedAt: Date
    ) throws -> HistorySessionCandidate? {
        var nodes: [Int64: DevinNode] = [:]
        let rows = try Row.fetchCursor(db, sql: """
            SELECT node_id, parent_node_id,
                   CASE WHEN json_valid(metadata) THEN json_extract(metadata, '$.summarized_from') END AS summarized_from,
                   json_extract(chat_message, '$.message_id') AS message_id,
                   json_extract(chat_message, '$.role') AS role,
                   CASE WHEN json_type(chat_message, '$.content') = 'text'
                         AND (json_extract(chat_message, '$.role') = 'assistant'
                              OR json_extract(chat_message, '$.metadata.is_user_input') = 1)
                        THEN json_extract(chat_message, '$.content') END AS text
            FROM message_nodes WHERE session_id = ? AND json_valid(chat_message)
            """, arguments: [id])
        while let row = try rows.next() {
            let nodeID = try row.decode(Int64.self, forColumn: "node_id")
            nodes[nodeID] = try DevinNode(
                parent: row.decode(Int64?.self, forColumn: "parent_node_id"),
                summarizedFrom: row.decode(Int64?.self, forColumn: "summarized_from"),
                messageID: row.decode(String?.self, forColumn: "message_id"),
                role: row.decode(String?.self, forColumn: "role"),
                text: row.decode(String?.self, forColumn: "text")
            )
        }
        var visited = Set<Int64>()
        var expanded = Set<Int64>()
        var ordered: [DevinNode] = []
        func expand(_ start: Int64) {
            var chain: [DevinNode] = []
            var cursor: Int64? = start
            while let current = cursor, visited.insert(current).inserted, let node = nodes[current] {
                chain.append(node)
                cursor = node.parent
            }
            for node in chain.reversed() {
                if let prior = node.summarizedFrom {
                    if expanded.insert(prior).inserted { expand(prior) }
                } else {
                    ordered.append(node)
                }
            }
        }
        expand(head)
        var seen = Set<String>()
        let messages = ordered.compactMap { node -> ImportedMessage? in
            guard let role = node.role, role == "user" || role == "assistant", let raw = node.text else { return nil }
            if let messageID = node.messageID, !seen.insert(messageID).inserted { return nil }
            let text = role == "user" ? cleanPrompt(raw) : raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : ImportedMessage(speaker: role == "user" ? .user : .assistant, text: text)
        }
        guard let first = messages.first(where: { $0.speaker == .user }) else { return nil }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = (name.isEmpty ? first.text : name).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return HistorySessionCandidate(
            source: .devinDesktop, sessionID: id, filePath: path, projectPath: projectPath,
            title: String(label.prefix(120)), updatedAt: updatedAt, messageCount: messages.count,
            messages: messages, nativeID: true, incomplete: messages.count > 60_000
        )
    }
}
