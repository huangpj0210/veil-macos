import Foundation
import GRDB

/// Read-side queries for subscriptions and calls. Each runs in one read
/// transaction, so a snapshot and its `seq` cursor are always consistent.
extension EngineStore {
    /// An item with its text. Completed items may be truncated for snapshots;
    /// in-progress items are always whole, read in the same transaction as the
    /// cursor, so later appends land on exactly the text they extend.
    public struct ItemWithText: Sendable, Equatable {
        public var item: ItemRecord
        public var text: String
        public var truncated: Bool
    }

    public struct ThreadSnapshot: Sendable {
        public var seq: UInt64
        public var thread: ThreadRecord
        public var turns: [TurnRecord]
        public var items: [ItemWithText]
        public var earlierTools: [ItemRecord]
        public var requests: [RequestRecord]
        public var recentDecisions: [RequestRecord]
        public var hasMoreBefore: Bool
    }

    public struct ShellSnapshot: Sendable {
        public var seq: UInt64
        public var projects: [ProjectRecord]
        public var threads: [ThreadRecord]
        public var instances: [InstanceRecord]
        public var tasks: [TaskRecord]
    }

    public static let activeGroups: [ThreadGroup] = [.pinned, .needsYou, .inProgress]

    public func currentSeq() throws -> UInt64 { try pool.read { try Self.maxSeq($0) } }

    public func shellSnapshot() throws -> ShellSnapshot {
        try pool.read { db in
            let groups = Self.activeGroups.map(\.rawValue)
            return ShellSnapshot(
                seq: try Self.maxSeq(db),
                projects: try Data.fetchAll(db, sql: "SELECT data FROM project ORDER BY id").map { try Self.decode(ProjectRecord.self, $0) },
                threads: try Data.fetchAll(db, sql: "SELECT data FROM thread WHERE grp IN (?, ?, ?) ORDER BY updated_at DESC",
                                           arguments: StatementArguments(groups)).map { try Self.decode(ThreadRecord.self, $0) },
                instances: try Data.fetchAll(db, sql: "SELECT data FROM instance ORDER BY id").map { try Self.decode(InstanceRecord.self, $0) },
                tasks: try Data.fetchAll(db, sql: "SELECT data FROM task WHERE archived = 0 AND stage NOT IN ('done', 'cancelled') ORDER BY updated_at DESC")
                    .map { try Self.decode(TaskRecord.self, $0) })
        }
    }

    public func threadSnapshot(_ threadID: ThreadID, window: Int, maxTextBytes: Int) throws -> ThreadSnapshot? {
        try pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT data FROM thread WHERE id = ?", arguments: [threadID.rawValue]) else { return nil }
            let thread = try Self.decode(ThreadRecord.self, data)
            let segments = try Self.timelineLineage(from: thread, in: db)
            let rows = try Row.fetchAll(db, Self.timelineWindow(segments, limit: window + 1, maxTextBytes: maxTextBytes))
            let (items, hasMore) = try Self.decodeItems(rows, limit: window, maxTextBytes: maxTextBytes,
                                                       respectInProgress: true, targetThread: threadID, in: db)
            // A long child can start hundreds of items before the visible window.
            // Include older tool metadata in the same read transaction, without
            // pulling their text or changing the cursor used by thread.page.
            var earlierTools: [ItemRecord] = []
            if hasMore, let first = items.first {
                earlierTools = try Data.fetchAll(db, Self.earlierSubagents(segments, before: first.item.ordinal))
                    .map { data in
                        var record = try Self.decode(ItemRecord.self, data)
                        Self.normalizeInherited(&record, rawText: "", targetThread: threadID)
                        return record
                    }
            }
            let turnIDs = Array(Set(items.compactMap(\.item.turnID?.rawValue) + earlierTools.compactMap(\.turnID?.rawValue)
                + [thread.activeTurnID, thread.lastTurnID].compactMap { $0?.rawValue }
                + thread.queuedTurnIDs.map(\.rawValue)))
            let turns = try Self.timelineTurns(turnIDs, for: threadID, in: db)
            let requests = try Data.fetchAll(db, sql: "SELECT data FROM request WHERE status = 'open' AND (present_thread_id = ? OR thread_id = ?) ORDER BY id",
                                             arguments: [threadID.rawValue, threadID.rawValue]).map { try Self.decode(RequestRecord.self, $0) }
            // Match live routing to both the owner and the presenting ancestor.
            // A late acknowledgement replaces a row without moving the decision.
            let recent = try Data.fetchAll(db, sql: """
                SELECT data, \(Self.receiptTime) AS decided, id FROM request
                    WHERE \(Self.receiptPredicate) AND present_thread_id = ?
                UNION ALL
                SELECT data, \(Self.receiptTime) AS decided, id FROM request
                    WHERE \(Self.receiptPredicate) AND thread_id = ? AND present_thread_id <> thread_id
                ORDER BY decided DESC, id DESC LIMIT 20
                """, arguments: [threadID.rawValue, threadID.rawValue]).map { try Self.decode(RequestRecord.self, $0) }
            return ThreadSnapshot(seq: try Self.maxSeq(db), thread: thread, turns: turns, items: items, earlierTools: earlierTools,
                                  requests: requests, recentDecisions: recent, hasMoreBefore: hasMore)
        }
    }

    /// An earlier turn can finish after the next input was queued. Select
    /// by turn before applying the window, preserving each turn's own order.
    public func handoffItems(in threadID: ThreadID, for turnID: TurnID, spec: HandoffSpec, limit: Int, maxTextBytes: Int) throws
        -> (items: [ItemWithText], hasMore: Bool) {
        try pool.read { db in
            let segments = try Self.timelineLineage(of: spec.sourceThreadID ?? threadID, in: db)
            let hasPrefix = segments.count > 1 || segments.first?.importedThroughOrdinal != nil
            if spec.sourceThreadID != nil || (!spec.resumed && (spec.afterTurnOrdinal ?? 0) == 0 && hasPrefix) {
                let rows = try Row.fetchAll(db, Self.timelineWindow(
                    segments, after: Int64(clamping: spec.afterOrdinal), before: Int64(clamping: spec.beforeOrdinal),
                    limit: limit + 1, maxTextBytes: maxTextBytes, localTurnsBefore: spec.sourceThreadID == nil ? turnID : nil))
                return try Self.decodeItems(rows, limit: limit, maxTextBytes: maxTextBytes, targetThread: threadID, in: db)
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT i.data, i.status, CASE WHEN i.status = 'inProgress' THEN i.text ELSE substr(i.text, 1, ?) END AS text, length(CAST(i.text AS BLOB)) AS bytes
                FROM turn t JOIN item i ON i.turn_id = t.id
                WHERE t.thread_id = ? AND t.ordinal > ? AND t.ordinal < (SELECT ordinal FROM turn WHERE id = ?)
                  AND json_extract(CAST(t.data AS TEXT), '$.startedAt') IS NOT NULL AND i.ordinal < ?
                ORDER BY t.ordinal DESC, i.ordinal DESC LIMIT ?
                """, arguments: [maxTextBytes, threadID.rawValue, spec.afterTurnOrdinal ?? 0, turnID.rawValue,
                                 Int64(clamping: spec.beforeOrdinal), limit + 1])
            return try Self.decodeItems(rows, limit: limit, maxTextBytes: maxTextBytes, targetThread: threadID, in: db)
        }
    }

    private static func timelineTurns(_ turnIDs: [String], for threadID: ThreadID, in db: Database) throws -> [TurnRecord] {
        return turnIDs.isEmpty ? [] : try Data.fetchAll(
            db,
            sql: "SELECT data FROM turn WHERE id IN (\(Self.placeholders(turnIDs.count)))",
            arguments: StatementArguments(turnIDs)
        ).map { data in
            var turn = try Self.decode(TurnRecord.self, data)
            if turn.threadID != threadID, !turn.status.isTerminal {
                turn.status = .interrupted
                turn.completedAt = turn.completedAt ?? turn.startedAt ?? turn.queuedAt
            }
            return turn
        }.sorted { lhs, rhs in
            if (lhs.threadID == threadID) != (rhs.threadID == threadID) {
                return lhs.threadID != threadID
            }
            return (lhs.ordinal, lhs.id) < (rhs.ordinal, rhs.id)
        }
    }

    /// Items before `ordinal` (exclusive), newest last.
    public func items(in threadID: ThreadID, before ordinal: UInt64?, limit: Int, maxTextBytes: Int) throws -> (items: [ItemWithText], hasMore: Bool) {
        try pool.read { try Self.timelinePage(in: $0, threadID: threadID, before: ordinal, limit: limit, maxTextBytes: maxTextBytes) }
    }

    /// Read both halves of a page at one cursor, including inherited turns.
    public func threadPage(in threadID: ThreadID, before ordinal: UInt64?, limit: Int, maxTextBytes: Int) throws
        -> (items: [ItemWithText], hasMore: Bool, turns: [TurnRecord]) {
        try pool.read { db in
            let page = try Self.timelinePage(in: db, threadID: threadID, before: ordinal, limit: limit, maxTextBytes: maxTextBytes)
            let ids = Array(Set(page.items.compactMap(\.item.turnID?.rawValue)))
            return (page.items, page.hasMore, try Self.timelineTurns(ids, for: threadID, in: db))
        }
    }

    private static func timelinePage(in db: Database, threadID: ThreadID, before ordinal: UInt64?, limit: Int, maxTextBytes: Int) throws
        -> (items: [ItemWithText], hasMore: Bool) {
        let segments = try Self.timelineLineage(of: threadID, in: db)
        let rows = try Row.fetchAll(db, Self.timelineWindow(segments, before: Int64(clamping: ordinal ?? .max),
                                                           limit: limit + 1, maxTextBytes: maxTextBytes))
        return try Self.decodeItems(rows, limit: limit, maxTextBytes: maxTextBytes, respectInProgress: true, targetThread: threadID, in: db)
    }

    /// Reads timeline items for `veil_thread_read` (§8.6) with optional ordinal bounds and substring search.
    public func readTimeline(in threadID: ThreadID, afterOrdinal: UInt64? = nil, beforeOrdinal: UInt64? = nil,
                             query: String? = nil, limit: Int = 20, maxTextBytes: Int = 4000) throws
        -> (items: [ItemWithText], hasMore: Bool) {
        let clampedLimit = max(1, min(limit, 40))
        let after = Int64(clamping: afterOrdinal ?? 0)
        let before = Int64(clamping: beforeOrdinal ?? UInt64(Int64.max))
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeQuery = (trimmedQuery?.isEmpty == false) ? trimmedQuery : nil
        return try pool.read { db in
            let segments = try Self.timelineLineage(of: threadID, in: db)
            guard let needle = activeQuery else {
                let rows = try Row.fetchAll(db, Self.timelineWindow(segments, after: after, before: before,
                                                                    limit: clampedLimit + 1, maxTextBytes: maxTextBytes))
                return try Self.decodeItems(rows, limit: clampedLimit, maxTextBytes: maxTextBytes, respectInProgress: true, targetThread: threadID, in: db)
            }
            var matched: [Row] = []
            var cursorBefore = before
            let chunkSize = 200
            while matched.count <= clampedLimit {
                let rows = try Row.fetchAll(db, Self.timelineWindow(segments, after: after, before: cursorBefore, limit: chunkSize))
                if rows.isEmpty { break }
                for row in rows {
                    let record = try Self.decode(ItemRecord.self, row["data"])
                    var rawText: String = row["text"]
                    if (row["status"] as String) == ItemStatus.inProgress.rawValue {
                        rawText = try Self.fullItemText(id: record.id.rawValue, baseText: rawText, in: db)
                    }
                    let matchesText = rawText.lowercased().contains(needle)
                    let matchesCommand = record.command?.command.lowercased().contains(needle) == true
                    let matchesFile = record.fileChanges?.contains { $0.path.lowercased().contains(needle) } == true
                    if matchesText || matchesCommand || matchesFile {
                        matched.append(row)
                        if matched.count > clampedLimit { break }
                    }
                }
                guard rows.count == chunkSize, let oldest: Int64 = rows.last?["ordinal"] else { break }
                cursorBefore = oldest
            }
            return try Self.decodeItems(matched, limit: clampedLimit, maxTextBytes: maxTextBytes, respectInProgress: true, targetThread: threadID, in: db)
        }
    }

    /// All threads referenced by `@thread` chips in `threadID`'s timeline.
    public func referencedThreads(in threadID: ThreadID) throws -> Set<ThreadID> {
        try pool.read { db in
            let rows = try Data.fetchAll(db, sql: """
                SELECT data FROM item
                WHERE thread_id = ? AND json_type(CAST(data AS TEXT), '$.threadRefs') = 'array'
                """, arguments: [threadID.rawValue])
            var refs: Set<ThreadID> = []
            for data in rows {
                let item = try Self.decode(ItemRecord.self, data)
                if let list = item.threadRefs { refs.formUnion(list) }
            }
            return refs
        }
    }

    private static func decodeItems(_ rows: [Row], limit: Int, maxTextBytes: Int, respectInProgress: Bool = false,
                                    targetThread: ThreadID? = nil, in db: Database) throws -> (items: [ItemWithText], hasMore: Bool) {
        let items = try rows.prefix(limit).reversed().map { row in
            var rawText: String = row["text"]
            var record = try Self.decode(ItemRecord.self, row["data"])
            var totalBytes: Int = row["bytes"]
            if (row["status"] as String?) == ItemStatus.inProgress.rawValue {
                rawText = try fullItemText(id: record.id.rawValue, baseText: rawText, in: db)
                totalBytes = rawText.utf8.count
            }
            if let targetThread {
                normalizeInherited(&record, rawText: rawText, targetThread: targetThread)
            }
            let text = (respectInProgress && record.status == .inProgress) ? rawText : truncateUTF8(rawText, maxBytes: maxTextBytes)
            return ItemWithText(item: record, text: text,
                                truncated: totalBytes > text.utf8.count)
        }
        return (items, rows.count > limit)
    }

    public static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        let bytes = text.utf8
        var end = bytes.index(bytes.startIndex, offsetBy: maxBytes)
        // Preserve extended graphemes without allocating a string per character.
        while String.Index(end, within: text) == nil { bytes.formIndex(before: &end) }
        return String(text[..<end])
    }

    public struct ChildPage: Sendable {
        public var task: String?
        public var result: String?
        public var steps: [(ordinal: UInt64, date: Date, text: String, isMessage: Bool)] = []
        public var hasMore = false
    }

    public func subagentContext(_ item: ItemID, before: UInt64, limit: Int = 40) throws -> ChildPage? {
        try pool.read { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)", arguments: [item.rawValue]) == true else { return nil }
            var page = ChildPage()
            if before == 0 {
                page.task = try String.fetchOne(db, sql: "SELECT text FROM subagent_context WHERE item_id = ? AND ordinal = 0", arguments: [item.rawValue])
                page.result = try String.fetchOne(db, sql: "SELECT text FROM subagent_context WHERE item_id = ? AND ordinal = -1", arguments: [item.rawValue])
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT ordinal, created_at, text, kind FROM subagent_context
                WHERE item_id = ? AND ordinal > 0 AND ordinal < ? ORDER BY ordinal DESC LIMIT ?
                """, arguments: [item.rawValue, before == 0 ? Int64.max : Int64(clamping: before), limit + 1])
            page.hasMore = rows.count > limit
            page.steps = rows.prefix(limit).reversed().map { row in
                (UInt64(row["ordinal"] as Int64), Date(timeIntervalSince1970: row["created_at"]), row["text"], row["kind"] as String == "message")
            }
            return page
        }
    }

    public func itemText(_ itemID: ItemID) throws -> String? {
        try pool.read { db in
            guard let base = try String.fetchOne(db, sql: "SELECT text FROM item WHERE id = ?", arguments: [itemID.rawValue]) else {
                return nil
            }
            return try Self.fullItemText(id: itemID.rawValue, baseText: base, in: db)
        }
    }

    public func item(_ itemID: ItemID) throws -> ItemWithText? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT data, text FROM item WHERE id = ?", arguments: [itemID.rawValue]) else { return nil }
            let fullText = try Self.fullItemText(id: itemID.rawValue, baseText: row["text"], in: db)
            return ItemWithText(item: try Self.decode(ItemRecord.self, row["data"]), text: fullText, truncated: false)
        }
    }

    /// Where a page of `threads(group:projectID:limit:after:)` ended: the last
    /// row's sort key. Paging by key never repeats or skips a thread when the
    /// list changes between pages, which an offset does.
    public struct ThreadCursor: Sendable, Equatable {
        public var updatedAt: Double
        public var id: String

        public init(updatedAt: Double, id: String) {
            self.updatedAt = updatedAt
            self.id = id
        }

        public init(after record: ThreadRecord) {
            self.init(updatedAt: record.updatedAt.timeIntervalSince1970, id: record.id.rawValue)
        }

        /// An opaque page token: the exact bits of the timestamp, so equal keys compare equal.
        public var token: String { String(updatedAt.bitPattern, radix: 16) + ":" + id }

        public init?(token: String) {
            let parts = token.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let bits = UInt64(parts[0], radix: 16), !parts[1].isEmpty else { return nil }
            self.init(updatedAt: Double(bitPattern: bits), id: String(parts[1]))
        }
    }

    /// Threads newest first, after `cursor` when one is given.
    public func threads(group: ThreadGroup?, projectID: ProjectID?, limit: Int, after cursor: ThreadCursor? = nil) throws -> [ThreadRecord] {
        try pool.read { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let group { clauses.append("grp = ?"); arguments.append(group.rawValue) }
            if let projectID { clauses.append("project_id = ?"); arguments.append(projectID.rawValue) }
            if let cursor {
                clauses.append("(updated_at < ? OR (updated_at = ? AND id < ?))")
                arguments += [cursor.updatedAt, cursor.updatedAt, cursor.id]
            }
            let filter = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            arguments.append(limit)
            return try Data.fetchAll(db, sql: "SELECT data FROM thread \(filter) ORDER BY updated_at DESC, id DESC LIMIT ?",
                                     arguments: StatementArguments(arguments)).map { try Self.decode(ThreadRecord.self, $0) }
        }
    }

    public func thread(_ threadID: ThreadID) throws -> ThreadRecord? {
        try pool.read { db in
            try Data.fetchOne(db, sql: "SELECT data FROM thread WHERE id = ?", arguments: [threadID.rawValue]).map { try Self.decode(ThreadRecord.self, $0) }
        }
    }

    /// A thread's turns in order.
    public func turns(in threadID: ThreadID) throws -> [TurnRecord] {
        try pool.read { db in
            try Data.fetchAll(db, sql: "SELECT data FROM turn WHERE thread_id = ? ORDER BY ordinal", arguments: [threadID.rawValue])
                .map { try Self.decode(TurnRecord.self, $0) }
        }
    }

    /// The turns with these IDs, in any thread, oldest first. A brief reads
    /// the turns its entries belong to, not the whole conversation (§8.3).
    public func turns(ids: some Collection<TurnID>) throws -> [TurnRecord] {
        let unique = Array(Set(ids.map(\.rawValue)))
        guard !unique.isEmpty else { return [] }
        return try pool.read { db in
            var turns: [TurnRecord] = []
            for start in stride(from: 0, to: unique.count, by: 500) {
                let batch = Array(unique[start..<min(start + 500, unique.count)])
                turns += try Data.fetchAll(db, sql: "SELECT data FROM turn WHERE id IN (\(Self.placeholders(batch.count)))",
                                           arguments: StatementArguments(batch)).map { try Self.decode(TurnRecord.self, $0) }
            }
            return turns.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
        }
    }

    /// The thread's latest turn, if it has one.
    public func lastTurn(in threadID: ThreadID) throws -> TurnRecord? {
        try pool.read { db in
            try Data.fetchOne(db, sql: "SELECT data FROM turn WHERE thread_id = ? ORDER BY ordinal DESC LIMIT 1", arguments: [threadID.rawValue])
                .map { try Self.decode(TurnRecord.self, $0) }
        }
    }

    /// Last user-authored turn timestamp and subsequent rule turn count in
    /// `threadID`, read from SQLite so cold eviction never loses track.
    public func chatAttention(in threadID: ThreadID) throws -> (lastUserTurn: Date?, ruleRuns: Int) {
        try pool.read { db in
            var ruleRuns = 0
            let cursor = try Data.fetchCursor(db, sql: "SELECT data FROM turn WHERE thread_id = ? ORDER BY ordinal DESC", arguments: [threadID.rawValue])
            while let data = try cursor.next() {
                let turn = try Self.decode(TurnRecord.self, data)
                guard let cause = turn.cause else { return (turn.queuedAt, ruleRuns) }
                switch cause.kind {
                case .user, .lead, .mention:
                    return (turn.queuedAt, ruleRuns)
                case .rule:
                    ruleRuns += 1
                case .delegationReturn, .memberQuestion:
                    break
                }
            }
            return (nil, ruleRuns)
        }
    }

    public func project(_ projectID: ProjectID) throws -> ProjectRecord? {
        try pool.read { db in
            try Data.fetchOne(db, sql: "SELECT data FROM project WHERE id = ?", arguments: [projectID.rawValue]).map { try Self.decode(ProjectRecord.self, $0) }
        }
    }

    public func projects() throws -> [ProjectRecord] {
        try pool.read { db in try Data.fetchAll(db, sql: "SELECT data FROM project ORDER BY id").map { try Self.decode(ProjectRecord.self, $0) } }
    }

    public func instances() throws -> [InstanceRecord] {
        try pool.read { db in try Data.fetchAll(db, sql: "SELECT data FROM instance ORDER BY id").map { try Self.decode(InstanceRecord.self, $0) } }
    }

    public struct EventPage: Sendable {
        public var events: [StoredEvent]
        /// The global head when the page was read; a subscriber's new cursor.
        public var head: UInt64
    }

    /// Events after `seq`, optionally only those relevant to one thread, read
    /// together with the current head. Returns nil when more than `limit`
    /// events or `maxPayloadBytes` are pending, or when `seq` predates the
    /// retained window; the subscriber then takes a fresh snapshot instead (§11.2).
    public func events(after seq: UInt64, thread threadID: ThreadID? = nil, limit: Int, maxPayloadBytes: Int? = nil) throws -> EventPage? {
        guard seq <= UInt64(Int64.max) else { return nil }
        return try pool.read { db in
            let maxSeq = try Self.maxSeq(db)
            guard seq <= maxSeq else { return nil }
            if let threadID {
                let exists = try Int.fetchOne(db, sql: "SELECT 1 FROM thread WHERE id = ?", arguments: [threadID.rawValue]) != nil
                guard exists else { return nil }
            }
            let oldest = UInt64(try Int64.fetchOne(db, sql: "SELECT seq FROM event ORDER BY seq LIMIT 1") ?? 0)
            if oldest > 0, seq < oldest - 1 { return nil }
            let cursor: RowCursor
            if let threadID {
                cursor = try Row.fetchCursor(db, sql: """
                    SELECT e.seq, e.payload FROM event_thread t JOIN event e ON e.seq = t.seq
                    WHERE t.thread_id = ? AND t.seq > ? ORDER BY t.seq LIMIT ?
                    """, arguments: [threadID.rawValue, Int64(seq), limit + 1])
            } else {
                cursor = try Row.fetchCursor(db, sql: "SELECT seq, payload FROM event WHERE seq > ? ORDER BY seq LIMIT ?", arguments: [Int64(seq), limit + 1])
            }
            var events: [StoredEvent] = []
            var payloadBytes = 0
            while let row = try cursor.next() {
                if events.count >= limit { return nil }
                let data: Data = row["payload"]
                if let maxPayloadBytes {
                    payloadBytes += data.count
                    if payloadBytes > maxPayloadBytes { return nil }
                }
                events.append(StoredEvent(seq: UInt64(row["seq"] as Int64), payload: try Self.decode(EventPayload.self, data)))
            }
            return EventPage(events: events, head: max(seq, maxSeq))
        }
    }

    /// Oldest retained seq; cursors below it can no longer be resumed.
    public func oldestRetainedSeq() throws -> UInt64 {
        try pool.read { UInt64(try Int64.fetchOne($0, sql: "SELECT seq FROM event ORDER BY seq LIMIT 1") ?? 0) }
    }

    /// Deletes up to `batchLimit` expired events and command receipts in one short
    /// write transaction. Returns `true` when additional rows remain past retention.
    @discardableResult
    public func pruneBatch(keepingLastEvents: Int = 50_000, keepingLastReceipts: Int = 10_000, batchLimit: Int = 1_000) throws -> Bool {
        let eventKeep = max(0, keepingLastEvents)
        let receiptKeep = max(0, keepingLastReceipts)
        let limit = max(1, batchLimit)
        return try pool.write { db in
            let maxSeq = try Self.maxSeq(db)
            var hasMore = false

            let eventCutoff = maxSeq > UInt64(eventKeep) ? maxSeq - UInt64(eventKeep) : 0
            if eventCutoff > 0, eventCutoff <= UInt64(Int64.max) {
                let cutoff = Int64(eventCutoff)
                if let oldest = try Int64.fetchOne(db, sql: "SELECT seq FROM event ORDER BY seq ASC LIMIT 1"), oldest <= cutoff {
                    let upper = try Int64.fetchOne(
                        db,
                        sql: "SELECT seq FROM event WHERE seq <= ? ORDER BY seq ASC LIMIT 1 OFFSET ?",
                        arguments: [cutoff, limit - 1]
                    ) ?? cutoff
                    try db.execute(sql: "DELETE FROM event WHERE seq <= ?", arguments: [upper])
                    try db.execute(sql: "DELETE FROM event_thread WHERE seq <= ?", arguments: [upper])
                    if upper < cutoff { hasMore = true }
                }
            }

            let receiptCutoff = maxSeq > UInt64(receiptKeep) ? maxSeq - UInt64(receiptKeep) : 0
            if receiptCutoff > 0, receiptCutoff <= UInt64(Int64.max) {
                let cutoff = Int64(receiptCutoff)
                if let oldest = try Int64.fetchOne(db, sql: "SELECT seq FROM command_receipt ORDER BY seq ASC LIMIT 1"), oldest <= cutoff {
                    let upper = try Int64.fetchOne(
                        db,
                        sql: "SELECT seq FROM command_receipt WHERE seq <= ? ORDER BY seq ASC LIMIT 1 OFFSET ?",
                        arguments: [cutoff, limit - 1]
                    ) ?? cutoff
                    try db.execute(sql: "DELETE FROM command_receipt WHERE seq <= ?", arguments: [upper])
                    if upper < cutoff { hasMore = true }
                }
            }

            return hasMore
        }
    }

    /// Keeps a bounded event window for resume and audit (§6.2).
    public func pruneEvents(keepingLast count: Int) throws {
        while try pruneBatch(keepingLastEvents: count, keepingLastReceipts: Int.max, batchLimit: 2_000) {}
    }

    public func pruneReceipts(keepingLast count: Int) throws {
        while try pruneBatch(keepingLastEvents: Int.max, keepingLastReceipts: count, batchLimit: 2_000) {}
    }

    // MARK: Settings and process records

    public struct ProcessRecord: Sendable, Equatable {
        public var stamp: ProcessStampRow
        public var kind: String
        public var owner: String?
        public var bootID: String
    }

    public struct ProcessStampRow: Sendable, Hashable {
        public var pid: Int32
        public var startSeconds: UInt64
        public var startMicros: UInt64
        public init(pid: Int32, startSeconds: UInt64, startMicros: UInt64) {
            self.pid = pid
            self.startSeconds = startSeconds
            self.startMicros = startMicros
        }
    }

    public func recordProcess(_ stamp: ProcessStampRow, kind: String, owner: String?, bootID: String) throws {
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO process_record (pid, start_sec, start_usec, kind, owner, boot_id) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [stamp.pid, Int64(stamp.startSeconds), Int64(stamp.startMicros), kind, owner, bootID])
        }
    }

    public func removeProcess(_ stamp: ProcessStampRow) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM process_record WHERE pid = ? AND start_sec = ? AND start_usec = ?",
                           arguments: [stamp.pid, Int64(stamp.startSeconds), Int64(stamp.startMicros)])
        }
    }

    /// Records from boots other than `bootID`: candidates for orphan cleanup.
    public func takeStaleProcesses(currentBoot bootID: String) throws -> [ProcessRecord] {
        try pool.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM process_record WHERE boot_id != ?", arguments: [bootID])
            try db.execute(sql: "DELETE FROM process_record WHERE boot_id != ?", arguments: [bootID])
            return rows.map {
                ProcessRecord(stamp: ProcessStampRow(pid: Int32($0["pid"] as Int64), startSeconds: UInt64($0["start_sec"] as Int64),
                                                     startMicros: UInt64($0["start_usec"] as Int64)),
                              kind: $0["kind"], owner: $0["owner"], bootID: $0["boot_id"])
            }
        }
    }

    public func setting<T: Codable>(_ key: String, as type: T.Type) throws -> T? {
        try pool.read { db in try Data.fetchOne(db, sql: "SELECT value FROM setting WHERE key = ?", arguments: [key]).map { try Self.decode(T.self, $0) } }
    }

    public func setSetting(_ key: String, _ value: some Codable) throws {
        let data = try Self.encode(value)
        try pool.write { db in try db.execute(sql: "INSERT OR REPLACE INTO setting (key, value) VALUES (?, ?)", arguments: [key, data]) }
    }
}
