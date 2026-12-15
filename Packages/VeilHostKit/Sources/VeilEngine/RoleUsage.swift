import Foundation
import GRDB

extension EngineStore {
    /// MA-18. Read only the role and metering fields, in one database snapshot.
    /// Includes cold turns already evicted from the in-memory projection.
    public func roleUsage(project: ProjectID?, threadIDs: Set<ThreadID>) throws -> [ThreadID: [String: Usage]] {
        try pool.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT t.thread_id, json_extract(CAST(t.data AS TEXT), '$.role.id') AS role,
                       json_extract(CAST(t.data AS TEXT), '$.usage') AS usage
                FROM thread s JOIN turn t ON s.id = t.thread_id
                WHERE s.project_id IS ? AND role IS NOT NULL AND usage IS NOT NULL
                """, arguments: [project?.rawValue])
            var totals: [ThreadID: [String: Usage]] = [:]
            while let row = try rows.next() {
                let id = ThreadID(row["thread_id"])
                guard project != nil || threadIDs.contains(id) else { continue }
                let role: String = row["role"]
                let data: String = row["usage"]
                let usage = try Self.decode(Usage.self, Data(data.utf8))
                var entry = totals[id]?[role] ?? Usage()
                entry.inputTokens &+= usage.inputTokens
                entry.outputTokens &+= usage.outputTokens
                entry.cachedInputTokens &+= usage.cachedInputTokens
                entry.reasoningTokens &+= usage.reasoningTokens
                totals[id, default: [:]][role] = entry
            }
            return totals
        }
    }
}
