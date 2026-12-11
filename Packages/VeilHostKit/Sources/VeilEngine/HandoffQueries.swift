import Foundation
import GRDB

extension EngineStore {
    struct TimelineLineageSegment: Sendable {
        var threadID: ThreadID
        var maxOrdinal: UInt64?
    }

    static func timelineLineage(of threadID: ThreadID, in db: Database) throws -> [TimelineLineageSegment] {
        guard let rootData = try Data.fetchOne(db, sql: "SELECT data FROM thread WHERE id = ?", arguments: [threadID.rawValue]) else {
            return [TimelineLineageSegment(threadID: threadID, maxOrdinal: nil)]
        }
        var current = try decode(ThreadRecord.self, rootData)
        var segments = [TimelineLineageSegment(threadID: threadID, maxOrdinal: nil)]
        var seen: Set<ThreadID> = [threadID]
        var ceiling = UInt64(Int64.max)
        while let parentID = current.forkedFromThreadID, seen.insert(parentID).inserted, segments.count < 32 {
            let parentData = try Data.fetchOne(db, sql: "SELECT data FROM thread WHERE id = ?", arguments: [parentID.rawValue])
            let parent = try parentData.map { try decode(ThreadRecord.self, $0) }
            let parentMax = parent.map { $0.nextItemOrdinal > 1 ? $0.nextItemOrdinal - 1 : 0 }
            let rawCutoff = current.forkedUpToOrdinal ?? parentMax ?? UInt64(Int64.max)
            let cutoff = min(ceiling, rawCutoff)
            ceiling = cutoff
            segments.append(TimelineLineageSegment(threadID: parentID, maxOrdinal: cutoff))
            guard let parent else { break }
            current = parent
        }
        return segments
    }

    static func lineagePredicate(_ segments: [TimelineLineageSegment], prefix: String = "") -> (sql: String, arguments: [any DatabaseValueConvertible]) {
        if segments.count == 1, segments[0].maxOrdinal == nil {
            return ("\(prefix)thread_id = ?", [segments[0].threadID.rawValue])
        }
        var clauses: [String] = []
        var args: [any DatabaseValueConvertible] = []
        for segment in segments {
            if let maxOrdinal = segment.maxOrdinal {
                clauses.append("(\(prefix)thread_id = ? AND \(prefix)ordinal <= ?)")
                args.append(segment.threadID.rawValue)
                args.append(Int64(clamping: maxOrdinal))
            } else {
                clauses.append("\(prefix)thread_id = ?")
                args.append(segment.threadID.rawValue)
            }
        }
        return ("(" + clauses.joined(separator: " OR ") + ")", args)
    }

    static func normalizeInherited(_ item: inout ItemRecord, rawText: String, targetThread: ThreadID) {
        guard item.threadID != targetThread, item.status == .inProgress else { return }
        item.status = (item.kind == .assistantMessage || item.kind == .reasoning) && !rawText.isEmpty
            ? .completed
            : .interrupted
    }

    /// All turns across `threadID` and any forked ancestors, oldest lineage first.
    public func lineageTurns(in threadID: ThreadID) throws -> [TurnRecord] {
        try pool.read { db in
            let segments = try Self.timelineLineage(of: threadID, in: db)
            let ids = segments.map(\.threadID.rawValue)
            return try Data.fetchAll(db, sql: "SELECT data FROM turn WHERE thread_id IN (\(Self.placeholders(ids.count))) ORDER BY ordinal",
                                     arguments: StatementArguments(ids))
                .map { try Self.decode(TurnRecord.self, $0) }
        }
    }

    /// The thread's first user message, its original request (§8.3). Looks
    /// only at the start of the timeline, where the first message always is.
    public func firstUserMessage(in threadID: ThreadID, within limit: Int = 200) throws -> String? {
        try pool.read { db in
            let segments = try Self.timelineLineage(of: threadID, in: db)
            let predicate = Self.lineagePredicate(segments)
            let rows = try Row.fetchCursor(db, sql: "SELECT data, status, text FROM item WHERE \(predicate.sql) ORDER BY ordinal LIMIT ?",
                                           arguments: StatementArguments(predicate.arguments + [limit]))
            while let row = try rows.next() {
                let record = try Self.decode(ItemRecord.self, row["data"])
                if record.kind == .userMessage {
                    let baseText: String = row["text"]
                    if (row["status"] as String) == ItemStatus.inProgress.rawValue {
                        return try Self.fullItemText(id: record.id.rawValue, baseText: baseText, in: db)
                    }
                    return baseText
                }
            }
            return nil
        }
    }
}
