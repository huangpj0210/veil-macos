import Foundation
import GRDB

extension EngineStore {
    /// THR-09. Keep only the inverted index. Tool output, reasoning, notices,
    /// attachments and uncommitted streaming chunks are never searchable.
    private static func searchable(_ prefix: String) -> String {
        """
        \(prefix)status <> 'inProgress' AND \(prefix)text <> '' AND
        CASE WHEN json_valid(CAST(\(prefix)data AS TEXT)) THEN
            json_extract(CAST(\(prefix)data AS TEXT), '$.kind') IN ('userMessage', 'assistantMessage')
        ELSE 0 END
        """
    }

    static func installThreadSearch(in db: Database) throws {
        try db.execute(sql: "CREATE TABLE thread_pr(thread_id TEXT PRIMARY KEY, label TEXT NOT NULL)")
        // Some system SQLite builds omit the trigram tokenizer. A missing
        // optional search accelerator must never prevent host startup.
        do {
            try db.execute(sql: "CREATE VIRTUAL TABLE message_fts USING fts5(text, content='item', content_rowid='rowid', tokenize='trigram')")
        } catch let error as DatabaseError where error.message?.contains("no such tokenizer") == true
            || error.message?.contains("no such module") == true { return }
        try db.execute(sql: """
            INSERT INTO message_fts(rowid, text) SELECT rowid, text FROM item WHERE \(searchable(""));
            CREATE TRIGGER search_insert AFTER INSERT ON item WHEN \(searchable("new.")) BEGIN
                INSERT INTO message_fts(rowid, text) VALUES (new.rowid, new.text);
            END;
            CREATE TRIGGER search_delete BEFORE DELETE ON item WHEN \(searchable("old.")) BEGIN
                INSERT INTO message_fts(message_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
            END;
            CREATE TRIGGER search_before BEFORE UPDATE OF status,text ON item
                WHEN (old.text <> new.text OR old.status <> new.status) AND \(searchable("old.")) BEGIN
                INSERT INTO message_fts(message_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
            END;
            CREATE TRIGGER search_after AFTER UPDATE OF status,text ON item
                WHEN (old.text <> new.text OR old.status <> new.status) AND \(searchable("new.")) BEGIN
                INSERT INTO message_fts(rowid, text) VALUES (new.rowid, new.text);
            END;
            """)
    }

    /// Cache only the PR metadata already returned by a user-initiated Git
    /// operation. Typing in search never contacts the repository or GitHub.
    public func indexPullRequest(thread: ThreadID, label: String?) throws {
        try pool.write { db in
            if let label {
                try db.execute(sql: """
                    INSERT INTO thread_pr(thread_id, label) VALUES (?, ?)
                    ON CONFLICT(thread_id) DO UPDATE SET label=excluded.label WHERE label<>excluded.label
                    """, arguments: [thread.rawValue, String(label.prefix(1024))])
            } else {
                try db.execute(sql: "DELETE FROM thread_pr WHERE thread_id=?", arguments: [thread.rawValue])
            }
        }
    }

    public func searchExcerpts(_ query: String) throws -> [ThreadID: String] {
        guard !query.isEmpty, !query.contains("\0"), query.utf8.count <= 512 else { return [:] }
        return try pool.read { db in
            var result = [ThreadID: String]()
            let pr = try Row.fetchCursor(db, sql: """
                SELECT thread_id, label FROM thread_pr WHERE instr(lower(label), lower(?))>0 LIMIT 100
                """, arguments: [query])
            while let row = try pr.next() { result[ThreadID(row["thread_id"])] = row["label"] }
            let indexed = try db.tableExists("message_fts")
            let useIndex = indexed && query.unicodeScalars.count >= 3
            // Quote all FTS operators and punctuation. Short CJK queries cannot
            // form a trigram, so use a literal substring comparison for them.
            let constraint = useIndex ? "JOIN message_fts ON message_fts.rowid=i.rowid WHERE message_fts MATCH ?"
                : "WHERE instr(lower(i.text),lower(?))>0 AND " + Self.searchable("i.")
            let needle = useIndex ? "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : query
            let rows = try Row.fetchCursor(db, sql: """
                SELECT i.thread_id, substr(i.text, max(1, instr(lower(i.text),lower(?))-28), 140) AS excerpt,
                       max(i.ordinal) FROM item i \(constraint)
                GROUP BY i.thread_id ORDER BY max(i.rowid) DESC LIMIT 100
                """, arguments: [query, needle])
            while let row = try rows.next() {
                let key = ThreadID(row["thread_id"])
                if result[key] == nil { result[key] = row["excerpt"] }
            }
            return result
        }
    }
}
