import Foundation
import GRDB

extension EngineStore {
    public struct TaskDetailSnapshot: Sendable {
        public var task: TaskRecord
        public var rounds: [TaskRoundRecord]
        public var deliveries: [TaskDeliveryRecord]
        public var reviews: [TaskReviewRecord]
        public var subtasks: [TaskRecord]
    }

    public struct TaskSubtaskCounts: Sendable, Equatable {
        public var total: UInt32 = 0
        public var done: UInt32 = 0
        public var needsYou: UInt32 = 0
        public var awaitingReview: UInt32 = 0

        public init(total: UInt32 = 0, done: UInt32 = 0, needsYou: UInt32 = 0, awaitingReview: UInt32 = 0) {
            self.total = total
            self.done = done
            self.needsYou = needsYou
            self.awaitingReview = awaitingReview
        }
    }

    public struct TaskPage: Sendable {
        public var tasks: [TaskRecord]
        public var nextPageToken: String?
    }

    public func task(_ id: TaskID) throws -> TaskRecord? {
        try pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT data FROM task WHERE id = ?", arguments: [id.rawValue]) else { return nil }
            return try Self.decode(TaskRecord.self, data)
        }
    }

    public func task(forThread threadID: ThreadID) throws -> TaskRecord? {
        try pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT data FROM task WHERE thread_id = ? LIMIT 1", arguments: [threadID.rawValue]) else { return nil }
            return try Self.decode(TaskRecord.self, data)
        }
    }

    public func taskDetail(_ id: TaskID) throws -> TaskDetailSnapshot? {
        try pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT data FROM task WHERE id = ?", arguments: [id.rawValue]) else { return nil }
            let task = try Self.decode(TaskRecord.self, data)
            let rounds = try Data.fetchAll(db, sql: "SELECT data FROM task_round WHERE task_id = ? ORDER BY number DESC, id DESC",
                                           arguments: [id.rawValue]).map { try Self.decode(TaskRoundRecord.self, $0) }
            let deliveries = try Data.fetchAll(db, sql: "SELECT data FROM task_delivery WHERE task_id = ? ORDER BY created_at DESC, id DESC",
                                               arguments: [id.rawValue]).map { try Self.decode(TaskDeliveryRecord.self, $0) }
            let reviews = try Data.fetchAll(db, sql: "SELECT data FROM task_review WHERE task_id = ? ORDER BY created_at DESC, id DESC",
                                            arguments: [id.rawValue]).map { try Self.decode(TaskReviewRecord.self, $0) }
            let subtasks = try Data.fetchAll(db, sql: "SELECT data FROM task WHERE parent_task_id = ? ORDER BY id ASC",
                                             arguments: [id.rawValue]).map { try Self.decode(TaskRecord.self, $0) }
            return TaskDetailSnapshot(task: task, rounds: rounds, deliveries: deliveries, reviews: reviews, subtasks: subtasks)
        }
    }

    public func subtaskCounts(for parentIDs: [TaskID]) throws -> [TaskID: TaskSubtaskCounts] {
        guard !parentIDs.isEmpty else { return [:] }
        return try pool.read { db in
            var result: [TaskID: TaskSubtaskCounts] = [:]
            for chunk in parentIDs.chunked(500) {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT parent_task_id, stage FROM task
                    WHERE parent_task_id IN (\(Self.placeholders(chunk.count))) AND archived = 0
                    """, arguments: StatementArguments(chunk.map(\.rawValue)))
                for row in rows {
                    guard let rawParent: String = row["parent_task_id"], let rawStage: String = row["stage"],
                          let stage = TaskStage(rawValue: rawStage) else { continue }
                    let parent = TaskID(rawParent)
                    var counts = result[parent, default: TaskSubtaskCounts()]
                    counts.total += 1
                    switch stage {
                    case .done: counts.done += 1
                    case .needsYou: counts.needsYou += 1
                    case .awaitingReview: counts.awaitingReview += 1
                    default: break
                    }
                    result[parent] = counts
                }
            }
            return result
        }
    }

    public func listTasks(projectID: ProjectID? = nil, assigneeMemberID: String? = nil, parentTaskID: TaskID? = nil,
                          stage: TaskStage? = nil, includeTerminal: Bool = false, onlyTerminal: Bool = false,
                          includeArchived: Bool = false, search: String? = nil,
                          limit: Int = 50, pageToken: String? = nil) throws -> TaskPage {
        let clamped = max(1, min(limit, 200))
        let query = search?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var clauses: [String] = []
        var args: [any DatabaseValueConvertible] = []
        if !includeArchived {
            clauses.append("archived = 0")
        }
        if let projectID {
            clauses.append("project_id = ?")
            args.append(projectID.rawValue)
        }
        if let parentTaskID {
            clauses.append("parent_task_id = ?")
            args.append(parentTaskID.rawValue)
        }
        if let stage {
            clauses.append("stage = ?")
            args.append(stage.rawValue)
        } else if onlyTerminal {
            clauses.append("stage IN ('done', 'cancelled')")
        } else if !includeTerminal {
            clauses.append("stage NOT IN ('done', 'cancelled')")
        }
        if let token = pageToken, !token.isEmpty,
           let sep = token.firstIndex(of: "|"),
           let ts = Double(token[..<sep]) {
            let cursorID = String(token[token.index(after: sep)...])
            clauses.append("(updated_at < ? OR (updated_at = ? AND id < ?))")
            args.append(ts)
            args.append(ts)
            args.append(cursorID)
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        return try pool.read { db in
            let sql = "SELECT data FROM task \(whereSQL) ORDER BY updated_at DESC, id DESC"
            let all = try Data.fetchAll(db, sql: sql, arguments: StatementArguments(args))
                .map { try Self.decode(TaskRecord.self, $0) }
            let filtered = all.filter { task in
                if let assigneeMemberID, !assigneeMemberID.isEmpty, task.assignee?.memberID != assigneeMemberID {
                    return false
                }
                if !query.isEmpty {
                    let matchesTitle = task.title.lowercased().contains(query)
                    let matchesReq = task.requirements.lowercased().contains(query)
                    if !matchesTitle && !matchesReq { return false }
                }
                return true
            }
            let page = Array(filtered.prefix(clamped))
            let next: String? = filtered.count > clamped ? page.last.map { "\($0.updatedAt.timeIntervalSince1970)|\($0.id.rawValue)" } : nil
            return TaskPage(tasks: page, nextPageToken: next)
        }
    }

    /// Extracts command items and the final assistant reply from a task round's turns (HS-08).
    public func roundEvidence(threadID: ThreadID, startTurnID: TurnID?, endTurnID: TurnID?) throws
        -> (commands: [TaskCommandEvidence], finalReplyItemID: ItemID?, finalReplyText: String?) {
        try pool.read { db in
            let startOrd: Int64
            if let startTurnID, let ord = try Int64.fetchOne(db, sql: "SELECT ordinal FROM turn WHERE id = ?", arguments: [startTurnID.rawValue]) {
                startOrd = ord
            } else {
                startOrd = 1
            }
            let endOrd: Int64
            if let endTurnID, let ord = try Int64.fetchOne(db, sql: "SELECT ordinal FROM turn WHERE id = ?", arguments: [endTurnID.rawValue]) {
                endOrd = ord
            } else {
                endOrd = Int64.max
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT i.data, i.text FROM item i
                JOIN turn t ON t.id = i.turn_id
                WHERE i.thread_id = ? AND t.ordinal >= ? AND t.ordinal <= ?
                ORDER BY i.ordinal ASC
                """, arguments: [threadID.rawValue, startOrd, endOrd])

            var decoded: [(ItemRecord, String)] = []
            var lastFileChangeOrdinal: UInt64 = 0
            for row in rows {
                let item = try Self.decode(ItemRecord.self, row["data"])
                let text = try Self.fullItemText(id: item.id.rawValue, baseText: row["text"] ?? "", in: db)
                decoded.append((item, text))
                if item.kind == .fileChange {
                    lastFileChangeOrdinal = max(lastFileChangeOrdinal, item.ordinal)
                }
            }

            var commands: [TaskCommandEvidence] = []
            var finalReplyID: ItemID?
            var finalReplyText: String?
            for (item, text) in decoded {
                if item.kind == .command, let details = item.command, let code = details.exitCode {
                    let afterChange = lastFileChangeOrdinal == 0 || item.ordinal > lastFileChangeOrdinal
                    commands.append(TaskCommandEvidence(
                        itemID: item.id,
                        command: details.command,
                        exitCode: code,
                        durationMs: details.durationMillis ?? 0,
                        afterLastFileChange: afterChange
                    ))
                } else if item.kind == .assistantMessage, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finalReplyID = item.id
                    finalReplyText = text
                }
            }
            return (commands, finalReplyID, finalReplyText)
        }
    }
}
