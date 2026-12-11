import Foundation
import GRDB

/// SQLite persistence (WAL, single writer aligned with the command processor).
/// Projection rows are written from the committed events themselves, so there
/// is exactly one implementation of "how a change updates the projections".
public final class EngineStore: Sendable {
    let pool: DatabasePool

    public init(path: String) throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        pool = try DatabasePool(path: path, configuration: configuration)
        try Self.migrator.migrate(pool)
    }

    static let childCandidate = "json_type(CAST(data AS TEXT), '$.toolCall.subagent') = 'object'"

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE event (seq INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, payload BLOB NOT NULL, created_at REAL NOT NULL);
                CREATE TABLE event_thread (thread_id TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY (thread_id, seq)) WITHOUT ROWID;
                CREATE INDEX event_thread_seq ON event_thread(seq);
                CREATE TABLE project (id TEXT PRIMARY KEY, root_path TEXT NOT NULL, data BLOB NOT NULL);
                CREATE TABLE instance (id TEXT PRIMARY KEY, driver TEXT NOT NULL, data BLOB NOT NULL);
                CREATE TABLE session (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, status TEXT NOT NULL, data BLOB NOT NULL);
                CREATE INDEX session_status ON session(status);
                CREATE TABLE thread (id TEXT PRIMARY KEY, project_id TEXT, grp TEXT NOT NULL, lifecycle TEXT NOT NULL,
                                     updated_at REAL NOT NULL, data BLOB NOT NULL);
                CREATE INDEX thread_group ON thread(grp, updated_at);
                CREATE INDEX thread_project_updated ON thread(project_id, updated_at);
                CREATE TABLE turn (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, ordinal INTEGER NOT NULL, status TEXT NOT NULL, data BLOB NOT NULL);
                CREATE INDEX turn_thread ON turn(thread_id, ordinal);
                CREATE INDEX turn_status ON turn(status);
                CREATE TABLE item (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, turn_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL,
                                   data BLOB NOT NULL, text TEXT NOT NULL DEFAULT '');
                CREATE UNIQUE INDEX item_thread_ordinal ON item(thread_id, ordinal);
                CREATE INDEX item_turn ON item(turn_id);
                CREATE INDEX item_status ON item(status);
                CREATE INDEX item_children ON item(thread_id, (status = 'inProgress') DESC, ordinal DESC)
                    WHERE \(Self.childCandidate);
                CREATE TABLE subagent_context (
                    item_id TEXT NOT NULL, ordinal INTEGER NOT NULL, kind TEXT NOT NULL, text TEXT NOT NULL, created_at REAL NOT NULL,
                    PRIMARY KEY (item_id, ordinal)
                ) WITHOUT ROWID;
                CREATE TABLE item_text_chunk (
                    item_id TEXT NOT NULL,
                    seq INTEGER NOT NULL,
                    chunk TEXT NOT NULL,
                    PRIMARY KEY (item_id, seq)
                ) WITHOUT ROWID;
                CREATE TABLE request (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, present_thread_id TEXT NOT NULL, turn_id TEXT,
                                      status TEXT NOT NULL, data BLOB NOT NULL);
                CREATE INDEX request_status ON request(status, present_thread_id);
                CREATE INDEX request_turn ON request(turn_id);
                CREATE TABLE command_receipt (command_id TEXT PRIMARY KEY, seq INTEGER NOT NULL, result BLOB NOT NULL, created_at REAL NOT NULL);
                CREATE INDEX command_receipt_seq ON command_receipt(seq);
                CREATE TABLE outbox (id TEXT PRIMARY KEY, lane TEXT NOT NULL, boot_id TEXT NOT NULL, process_bound INTEGER NOT NULL,
                                     data BLOB NOT NULL, created_at REAL NOT NULL);
                CREATE TABLE setting (key TEXT PRIMARY KEY, value BLOB NOT NULL);
                CREATE TABLE process_record (pid INTEGER NOT NULL, start_sec INTEGER NOT NULL, start_usec INTEGER NOT NULL, kind TEXT NOT NULL,
                                             owner TEXT, boot_id TEXT NOT NULL, PRIMARY KEY (pid, start_sec, start_usec)) WITHOUT ROWID;
                CREATE TABLE browser_space (thread_id TEXT PRIMARY KEY, data BLOB NOT NULL);
                CREATE TABLE browser_page (id TEXT PRIMARY KEY, thread_id TEXT, status TEXT NOT NULL, data BLOB NOT NULL);
                CREATE INDEX browser_page_status ON browser_page(status, thread_id);
                CREATE TABLE host_receipt (
                    op TEXT NOT NULL,
                    command_id TEXT NOT NULL,
                    response BLOB NOT NULL,
                    created_at REAL NOT NULL,
                    PRIMARY KEY (op, command_id)
                ) WITHOUT ROWID;
                """)
        }
        return migrator
    }

    // MARK: Coding

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    // MARK: Commit

    public struct Committed: Sendable {
        public let receipt: CommandReceipt
        public let events: [StoredEvent]
    }

    /// Writes events, projections, the receipt and outbox changes in one
    /// transaction (§6.1 step 3).
    func commit(envelope: CommandEnvelope, decision: Decision) throws -> Committed {
        try pool.write { db in
            var stored: [StoredEvent] = []
            stored.reserveCapacity(decision.events.count)
            var settledItemIDs: Set<String> = []
            var appendedItemIDs: Set<String> = []
            let createdAt = envelope.issuedAt.timeIntervalSince1970
            for payload in decision.events {
                try db.execute(sql: "INSERT INTO event (kind, payload, created_at) VALUES (?, ?, ?)",
                               arguments: [payload.kindName, try Self.encode(payload), createdAt])
                let seq = UInt64(db.lastInsertedRowID)
                for threadID in payload.threadIDs {
                    try db.execute(sql: "INSERT OR IGNORE INTO event_thread (thread_id, seq) VALUES (?, ?)", arguments: [threadID.rawValue, seq])
                }
                try Self.project(payload, into: db)
                switch payload {
                case let .item(record) where record.status != .inProgress:
                    settledItemIDs.insert(record.id.rawValue)
                case let .text(op) where !op.replace && !op.text.isEmpty:
                    appendedItemIDs.insert(op.itemID.rawValue)
                default:
                    break
                }
                stored.append(StoredEvent(seq: seq, payload: payload))
            }
            for itemID in settledItemIDs {
                try Self.consolidateItemTextChunks(itemID: itemID, into: db)
            }
            for itemID in appendedItemIDs where !settledItemIDs.contains(itemID) {
                if try String.fetchOne(db, sql: "SELECT status FROM item WHERE id = ?", arguments: [itemID]) != ItemStatus.inProgress.rawValue {
                    try Self.consolidateItemTextChunks(itemID: itemID, into: db)
                }
            }
            let seq = try stored.last?.seq ?? Self.maxSeq(db)
            let receipt = CommandReceipt(commandID: envelope.id, seq: seq, result: decision.result)
            try db.execute(sql: "INSERT OR REPLACE INTO command_receipt (command_id, seq, result, created_at) VALUES (?, ?, ?, ?)",
                           arguments: [envelope.id.rawValue, seq, try Self.encode(decision.result), createdAt])
            for entry in decision.outbox {
                try db.execute(sql: "INSERT INTO outbox (id, lane, boot_id, process_bound, data, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                               arguments: [entry.id.rawValue, entry.lane, entry.bootID, entry.effect.isProcessBound,
                                           try Self.encode(entry), entry.createdAt.timeIntervalSince1970])
            }
            if let completed = envelope.completesEffect {
                try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [completed.rawValue])
            }
            return Committed(receipt: receipt, events: stored)
        }
    }

    static func fullItemText(id: String, baseText: String, in db: Database) throws -> String {
        let chunks = try String.fetchAll(db, sql: "SELECT chunk FROM item_text_chunk WHERE item_id = ? ORDER BY seq", arguments: [id])
        guard !chunks.isEmpty else { return baseText }
        var combined = baseText
        for chunk in chunks { combined += chunk }
        return combined
    }

    static func consolidateItemTextChunks(itemID: String, into db: Database) throws {
        let chunks = try String.fetchAll(db, sql: "SELECT chunk FROM item_text_chunk WHERE item_id = ? ORDER BY seq", arguments: [itemID])
        guard !chunks.isEmpty else { return }
        var appended = ""
        for chunk in chunks { appended += chunk }
        try db.execute(sql: "UPDATE item SET text = text || ? WHERE id = ?", arguments: [appended, itemID])
        try db.execute(sql: "DELETE FROM item_text_chunk WHERE item_id = ?", arguments: [itemID])
    }

    static func project(_ payload: EventPayload, into db: Database) throws {
        switch payload {
        case let .project(record):
            try db.execute(sql: "INSERT OR REPLACE INTO project (id, root_path, data) VALUES (?, ?, ?)",
                           arguments: [record.id.rawValue, record.rootPath, try encode(record)])
        case let .projectDeleted(id):
            try db.execute(sql: "DELETE FROM project WHERE id = ?", arguments: [id.rawValue])
        case let .instance(record):
            try db.execute(sql: "INSERT OR REPLACE INTO instance (id, driver, data) VALUES (?, ?, ?)",
                           arguments: [record.id.rawValue, record.driver, try encode(record)])
        case let .instanceDeleted(id):
            try db.execute(sql: "DELETE FROM instance WHERE id = ?", arguments: [id.rawValue])
        case let .session(record):
            try db.execute(sql: "INSERT OR REPLACE INTO session (id, thread_id, status, data) VALUES (?, ?, ?, ?)",
                           arguments: [record.id.rawValue, record.threadID.rawValue, record.status.rawValue, try encode(record)])
        case let .thread(record):
            try db.execute(sql: "INSERT OR REPLACE INTO thread (id, project_id, grp, lifecycle, updated_at, data) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [record.id.rawValue, record.projectID?.rawValue, record.group.rawValue, record.lifecycle.rawValue,
                                       record.updatedAt.timeIntervalSince1970, try encode(record)])
        case let .turn(record):
            try db.execute(sql: "INSERT OR REPLACE INTO turn (id, thread_id, ordinal, status, data) VALUES (?, ?, ?, ?, ?)",
                           arguments: [record.id.rawValue, record.threadID.rawValue, record.ordinal, record.status.rawValue, try encode(record)])
        case let .item(record):
            try db.execute(sql: """
                INSERT INTO item (id, thread_id, turn_id, ordinal, status, data) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET status = excluded.status, data = excluded.data
                """, arguments: [record.id.rawValue, record.threadID.rawValue, record.turnID?.rawValue, record.ordinal, record.status.rawValue,
                                 try encode(record)])
        case let .subagentContext(item, content, date):
            // Task and delivery occupy fixed slots outside the numbered steps.
            let ordinal: Int64 = switch content.kind {
            case .task: 0
            case .result: -1
            case .action, .message: Int64(clamping: content.ordinal)
            }
            try db.execute(sql: """
                INSERT INTO subagent_context (item_id, ordinal, kind, text, created_at) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(item_id, ordinal) DO UPDATE SET
                    text = CASE WHEN ? THEN subagent_context.text || excluded.text ELSE excluded.text END
                """, arguments: [item.rawValue, ordinal, content.kind.rawValue, content.text, date.timeIntervalSince1970, content.append])
        case let .text(op):
            if op.replace {
                try db.execute(sql: "DELETE FROM item_text_chunk WHERE item_id = ?", arguments: [op.itemID.rawValue])
                let status = try String.fetchOne(db, sql: "SELECT status FROM item WHERE id = ?", arguments: [op.itemID.rawValue])
                if status == ItemStatus.inProgress.rawValue, !op.text.isEmpty {
                    try db.execute(sql: "UPDATE item SET text = '' WHERE id = ?", arguments: [op.itemID.rawValue])
                    try db.execute(sql: "INSERT INTO item_text_chunk (item_id, seq, chunk) VALUES (?, 1, ?)",
                                   arguments: [op.itemID.rawValue, op.text])
                } else {
                    try db.execute(sql: "UPDATE item SET text = ? WHERE id = ?", arguments: [op.text, op.itemID.rawValue])
                }
            } else if !op.text.isEmpty {
                try db.execute(sql: """
                    INSERT INTO item_text_chunk (item_id, seq, chunk)
                    VALUES (?, COALESCE((SELECT MAX(seq) FROM item_text_chunk WHERE item_id = ?), 0) + 1, ?)
                    """, arguments: [op.itemID.rawValue, op.itemID.rawValue, op.text])
            }
        case let .request(record):
            try db.execute(sql: "INSERT OR REPLACE INTO request (id, thread_id, present_thread_id, turn_id, status, data) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [record.id.rawValue, record.threadID.rawValue, record.presentThreadID.rawValue, record.turnID?.rawValue,
                                       record.status.rawValue, try encode(record)])
        case let .browserSpace(record):
            try db.execute(sql: "INSERT OR REPLACE INTO browser_space (thread_id, data) VALUES (?, ?)", arguments: [record.threadID.rawValue, try encode(record)])
        case let .browserPage(record):
            try db.execute(sql: "INSERT OR REPLACE INTO browser_page (id, thread_id, status, data) VALUES (?, ?, ?, ?)",
                           arguments: [record.id.rawValue, record.threadID?.rawValue, record.status.rawValue, try encode(record)])
        }
    }

    static func maxSeq(_ db: Database) throws -> UInt64 {
        UInt64(try Int64.fetchOne(db, sql: "SELECT seq FROM event ORDER BY seq DESC LIMIT 1") ?? 0)
    }

    public func receipt(for id: CommandID) throws -> CommandReceipt? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT seq, result FROM command_receipt WHERE command_id = ?", arguments: [id.rawValue])
            else { return nil }
            return CommandReceipt(commandID: id, seq: UInt64(row["seq"] as Int64), result: try Self.decode(CommandResult.self, row["result"]))
        }
    }

    // MARK: Loading

    struct Loaded {
        var state: EngineState
        var outbox: [OutboxEntry]
    }

    /// Loads the resident projections and the hot set, and drops effects bound
    /// to processes of an earlier boot (§6.2).
    func load(config: EngineConfig, bootID: String) throws -> Loaded {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM outbox WHERE process_bound = 1 AND boot_id != ?", arguments: [bootID])
            var state = EngineState(config: config, bootID: bootID)
            for data in try Data.fetchAll(db, sql: "SELECT data FROM project") {
                let record = try Self.decode(ProjectRecord.self, data)
                state.projects[record.id] = record
            }
            for data in try Data.fetchAll(db, sql: "SELECT data FROM instance") {
                let record = try Self.decode(InstanceRecord.self, data)
                state.instances[record.id] = record
            }
            for data in try Data.fetchAll(db, sql: "SELECT data FROM session WHERE status != 'closed'") {
                let record = try Self.decode(SessionRecord.self, data)
                state.sessions[record.id] = record
            }
            var hotTurns: Set<String> = []
            for data in try Data.fetchAll(db, sql: "SELECT data FROM thread") {
                let record = try Self.decode(ThreadRecord.self, data)
                state.threads[record.id] = record
                for id in [record.activeTurnID, record.lastTurnID, record.settlingTurnID].compactMap({ $0 }) + record.queuedTurnIDs {
                    hotTurns.insert(id.rawValue)
                }
            }
            let openTurnStatuses = [TurnStatus.queued, .starting, .running, .waitingRequest].map(\.rawValue)
            for data in try Data.fetchAll(db, sql: "SELECT data FROM turn WHERE status IN (\(Self.placeholders(openTurnStatuses.count)))",
                                          arguments: StatementArguments(openTurnStatuses)) {
                let record = try Self.decode(TurnRecord.self, data)
                state.turns[record.id] = record
                hotTurns.insert(record.id.rawValue)
            }
            let missing = hotTurns.filter { state.turns[TurnID($0)] == nil }
            for chunk in Array(missing).chunked(500) {
                for data in try Data.fetchAll(db, sql: "SELECT data FROM turn WHERE id IN (\(Self.placeholders(chunk.count)))",
                                              arguments: StatementArguments(chunk)) {
                    let record = try Self.decode(TurnRecord.self, data)
                    state.turns[record.id] = record
                }
            }
            for data in try Data.fetchAll(db, sql: "SELECT data FROM item WHERE status = 'inProgress'") {
                state.put(item: try Self.decode(ItemRecord.self, data))
            }
            for chunk in Array(hotTurns).chunked(500) {
                let arguments = StatementArguments(chunk)
                for data in try Data.fetchAll(db, sql: "SELECT data FROM item WHERE turn_id IN (\(Self.placeholders(chunk.count)))", arguments: arguments) {
                    state.put(item: try Self.decode(ItemRecord.self, data))
                }
                for data in try Data.fetchAll(db, sql: "SELECT data FROM request WHERE turn_id IN (\(Self.placeholders(chunk.count)))", arguments: arguments) {
                    let record = try Self.decode(RequestRecord.self, data)
                    state.requests[record.id] = record
                }
            }
            for data in try Data.fetchAll(db, sql: "SELECT data FROM browser_space") {
                let record = try Self.decode(BrowserSpaceRecord.self, data)
                state.browserSpaces[record.threadID] = record
            }
            for data in try Data.fetchAll(db, sql: "SELECT data FROM browser_page WHERE status = 'open'") {
                let record = try Self.decode(BrowserPageRecord.self, data)
                state.browserPages[record.id] = record
            }
            for data in try Data.fetchAll(db, sql: "SELECT data FROM request WHERE status = 'open'") {
                let record = try Self.decode(RequestRecord.self, data)
                state.requests[record.id] = record
            }
            let outbox = try Data.fetchAll(db, sql: "SELECT data FROM outbox ORDER BY rowid").map { try Self.decode(OutboxEntry.self, $0) }
            return Loaded(state: state, outbox: outbox)
        }
    }

    public func hostReceipt(op: String, commandID: String) throws -> [UInt8]? {
        guard !commandID.isEmpty else { return nil }
        return try pool.read { db in
            guard let data = try Data.fetchOne(
                db,
                sql: "SELECT response FROM host_receipt WHERE op = ? AND command_id = ?",
                arguments: [op, commandID]
            ) else { return nil }
            return [UInt8](data)
        }
    }

    public func saveHostReceipt(op: String, commandID: String, response: [UInt8]) throws {
        guard !commandID.isEmpty else { return }
        let cutoff = Date().addingTimeInterval(-86_400).timeIntervalSince1970
        try pool.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO host_receipt (op, command_id, response, created_at) VALUES (?, ?, ?, ?)",
                arguments: [op, commandID, Data(response), Date().timeIntervalSince1970]
            )
            try db.execute(sql: "DELETE FROM host_receipt WHERE created_at < ?", arguments: [cutoff])
        }
    }

    /// Loads cold records a command refers to before `decide` runs.
    func hydrate(_ state: inout EngineState, turns: [TurnID], requests: [RequestID],
                 threadTurnsFrom: [(threadID: ThreadID, fromTurnID: TurnID)] = []) throws {
        var missingTurns = Array(Set(turns.filter { state.turns[$0] == nil }))
        let missingRequests = Array(Set(requests.filter { state.requests[$0] == nil }))
        guard !missingTurns.isEmpty || !missingRequests.isEmpty || !threadTurnsFrom.isEmpty else { return }
        var loadedTurns: [TurnRecord] = []
        var loadedItems: [ItemRecord] = []
        var loadedRequests: [RequestRecord] = []
        var rangeTurnIDs: [TurnID] = []
        try pool.read { db in
            if !threadTurnsFrom.isEmpty {
                var seenRangeIDs: Set<TurnID> = []
                for (threadID, fromTurnID) in threadTurnsFrom {
                    let datas = try Data.fetchAll(db, sql: """
                        SELECT data FROM turn
                        WHERE thread_id = ? AND ordinal >= (SELECT ordinal FROM turn WHERE id = ? AND thread_id = ?)
                        ORDER BY ordinal
                        """, arguments: [threadID.rawValue, fromTurnID.rawValue, threadID.rawValue])
                    for data in datas {
                        let turn = try Self.decode(TurnRecord.self, data)
                        if state.turns[turn.id] == nil, seenRangeIDs.insert(turn.id).inserted {
                            loadedTurns.append(turn)
                            rangeTurnIDs.append(turn.id)
                        }
                    }
                }
                missingTurns.removeAll { seenRangeIDs.contains($0) }
            }
            for chunk in missingTurns.chunked(500) {
                let args = StatementArguments(chunk.map(\.rawValue))
                loadedTurns += try Data.fetchAll(db, sql: "SELECT data FROM turn WHERE id IN (\(Self.placeholders(chunk.count)))",
                                                 arguments: args).map { try Self.decode(TurnRecord.self, $0) }
            }
            let itemTurnIDs = Array(Set(missingTurns + rangeTurnIDs))
            for chunk in itemTurnIDs.chunked(500) {
                let args = StatementArguments(chunk.map(\.rawValue))
                loadedItems += try Data.fetchAll(db, sql: "SELECT data FROM item WHERE turn_id IN (\(Self.placeholders(chunk.count)))",
                                                 arguments: args).map { try Self.decode(ItemRecord.self, $0) }
            }
            for chunk in rangeTurnIDs.chunked(500) {
                let args = StatementArguments(chunk.map(\.rawValue))
                loadedRequests += try Data.fetchAll(db, sql: "SELECT data FROM request WHERE turn_id IN (\(Self.placeholders(chunk.count)))",
                                                    arguments: args).map { try Self.decode(RequestRecord.self, $0) }
            }
            for chunk in missingRequests.chunked(500) {
                loadedRequests += try Data.fetchAll(db, sql: "SELECT data FROM request WHERE id IN (\(Self.placeholders(chunk.count)))",
                                                    arguments: StatementArguments(chunk.map(\.rawValue))).map { try Self.decode(RequestRecord.self, $0) }
            }
        }
        for turn in loadedTurns where state.turns[turn.id] == nil { state.turns[turn.id] = turn }
        for item in loadedItems where state.items[item.id] == nil { state.put(item: item) }
        for request in loadedRequests where state.requests[request.id] == nil { state.requests[request.id] = request }
    }

    static func placeholders(_ count: Int) -> String {
        count == 0 ? "NULL" : Array(repeating: "?", count: count).joined(separator: ",")
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
