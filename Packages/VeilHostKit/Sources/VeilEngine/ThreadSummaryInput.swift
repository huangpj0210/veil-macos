import Foundation
import GRDB

extension EngineStore {
    /// Only the first user prompt and final assistant answer of this turn.
    /// Avoid materializing the rest of a large command or a long transcript.
    public func summaryInput(_ id: TurnID) throws -> (prompt: String, reply: String) {
        try pool.read { db in
            func excerpt(_ kind: ItemKind, first: Bool) throws -> String {
                try String.fetchOne(db, sql: """
                    SELECT substr(text,1,1800) FROM item
                    WHERE turn_id=? AND status='completed' AND text<>''
                      AND json_extract(CAST(data AS TEXT),'$.kind')=?
                    ORDER BY ordinal \(first ? "ASC" : "DESC") LIMIT 1
                    """, arguments: [id.rawValue, kind.rawValue]) ?? ""
            }
            return (try excerpt(.userMessage, first: true), try excerpt(.assistantMessage, first: false))
        }
    }
}
