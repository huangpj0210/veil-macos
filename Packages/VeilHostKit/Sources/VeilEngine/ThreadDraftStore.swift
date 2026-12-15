import Foundation
import GRDB

extension EngineStore {
    /// Private, replaceable client state. Draft text never enters the event log,
    /// command receipts, or agent-facing thread history.
    public struct ThreadDraft: Sendable {
        public var revision: UInt64
        public var data: Data?
        fileprivate var commandID: String
        public var conflict = false
    }

    private static func draft(_ id: ThreadID, in db: Database) throws -> ThreadDraft? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT d.revision, d.command_id, d.data FROM thread t
            LEFT JOIN thread_draft d ON d.thread_id = t.id WHERE t.id = ?
            """, arguments: [id.rawValue]) else { return nil }
        return ThreadDraft(revision: row["revision"] ?? 0, data: row["data"], commandID: row["command_id"] ?? "")
    }

    public func threadDraft(_ id: ThreadID) throws -> ThreadDraft? {
        try pool.read { try Self.draft(id, in: $0) }
    }

    public func putThreadDraft(_ id: ThreadID, data: Data?, expectedRevision: UInt64, commandID: String) throws -> ThreadDraft? {
        try pool.write { db in
            guard var current = try Self.draft(id, in: db) else { return nil }
            if current.commandID == commandID || current.revision != expectedRevision {
                current.conflict = current.commandID != commandID || current.data != data
                return current
            }
            // A cleared draft retains its revision so a delayed save cannot resurrect it.
            let next = current.revision + 1
            try db.execute(sql: """
                INSERT INTO thread_draft (thread_id, revision, command_id, data) VALUES (?, ?, ?, ?)
                ON CONFLICT(thread_id) DO UPDATE SET revision = excluded.revision,
                    command_id = excluded.command_id, data = excluded.data
                """, arguments: [id.rawValue, next, commandID, data])
            return ThreadDraft(revision: next, data: data, commandID: commandID)
        }
    }
}
