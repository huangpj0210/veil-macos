import Foundation
import GRDB
import VeilEngine
import VeilProtocol

public enum TaskStatus: String, Codable, Sendable, CaseIterable {
    case open
    case inProgress = "in_progress"
    case blocked
    case done
    case canceled

    public var isTerminal: Bool { self == .done || self == .canceled }
}

public enum TaskPriority: String, Codable, Sendable, CaseIterable, Comparable {
    case low, normal, high, urgent

    private var rank: Int {
        switch self {
        case .low: 0
        case .normal: 1
        case .high: 2
        case .urgent: 3
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public struct TaskNote: Codable, Sendable, Equatable {
    public var id: String
    public var author: String
    public var text: String
    public var createdAt: Date

    public init(id: String = UUID().uuidString, author: String, text: String, createdAt: Date = Date()) {
        self.id = id
        self.author = author
        self.text = text
        self.createdAt = createdAt
    }
}

public struct TaskRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var projectID: String?
    public var parentID: String?
    public var title: String
    public var body: String
    public var status: TaskStatus
    public var priority: TaskPriority
    public var blockedBy: [String]
    public var labels: [String]
    public var ownerStatus: String?
    public var claimHolder: String?
    public var claimEpoch: Int
    public var claimedAt: Date?
    public var notes: [TaskNote]
    public var linkedThreads: [String]
    public var linkedCommits: [String]
    public var unreadEdits: [String]
    public var createdAt: Date
    public var updatedAt: Date
}

public struct LaneSlotConfig: Codable, Sendable, Equatable {
    public var laneID: String
    public var limit: Int
    public var driver: String?
    public var model: String?
    public var effort: String?
}

public struct TaskChangeEvent: Sendable, Equatable {
    public var task: TaskRecord
    public var previousStatus: TaskStatus
    public var previousClaimHolder: String?
}

/// Task DAG with dependencies (`blockedBy`), exclusive claims, stale-holder
/// protection, and lane slot scheduling, persisted in `<dataDir>/tasks.sqlite`.
actor TaskBoard {
    private let pool: DatabasePool
    private var listeners: [UUID: @Sendable (TaskChangeEvent) async -> Void] = [:]

    init(path: String) throws {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        pool = try DatabasePool(path: path, configuration: config)
        try Self.migrator.migrate(pool)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("tasks-v1") { db in
            try db.execute(sql: """
                CREATE TABLE task (
                    id TEXT PRIMARY KEY,
                    parent_id TEXT,
                    project_id TEXT,
                    status TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE INDEX task_parent ON task(parent_id, status);
                CREATE INDEX task_project ON task(project_id, status);
                CREATE TABLE lane_slot (
                    lane_id TEXT PRIMARY KEY,
                    data BLOB NOT NULL
                );
                """)
        }
        return migrator
    }

    @discardableResult
    func addListener(_ handler: @escaping @Sendable (TaskChangeEvent) async -> Void) -> UUID {
        let id = UUID()
        listeners[id] = handler
        return id
    }

    func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }

    private func notify(_ event: TaskChangeEvent) {
        let handlers = Array(listeners.values)
        for handler in handlers {
            Task.detached { await handler(event) }
        }
    }

    func get(id: String) throws -> TaskRecord? {
        try pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT data FROM task WHERE id = ?", arguments: [id]) else { return nil }
            return try Self.decode(TaskRecord.self, data)
        }
    }

    func list(parentID: String? = nil, projectID: String? = nil, readyOnly: Bool = false, includeFinished: Bool = false) throws -> [TaskRecord] {
        let all = try loadAll()
        let map = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return all.filter { task in
            if let parentID, task.parentID != parentID { return false }
            if let projectID, task.projectID != projectID { return false }
            if !includeFinished, task.status.isTerminal { return false }
            if readyOnly, !Self.isReady(task, all: map) { return false }
            return true
        }
        .sorted { ($0.priority, $0.createdAt, $0.id) > ($1.priority, $1.createdAt, $1.id) }
    }

    func create(title: String, body: String = "", parentID: String? = nil, projectID: String? = nil,
                priority: TaskPriority = .normal, blockedBy: [String] = [], labels: [String] = []) throws -> TaskRecord {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "title"]) }
        let all = Dictionary(uniqueKeysWithValues: try loadAll().map { ($0.id, $0) })
        if let parentID, all[parentID] == nil {
            throw DomainError("task.not_found", ["task": parentID])
        }
        for dep in blockedBy where all[dep] == nil {
            throw DomainError("task.not_found", ["task": dep])
        }
        let now = Date()
        let id = TypeID.make("tsk")
        let record = TaskRecord(
            id: id, projectID: projectID, parentID: parentID, title: trimmed, body: body, status: .open,
            priority: priority, blockedBy: Array(Set(blockedBy)).sorted(), labels: labels, ownerStatus: nil,
            claimHolder: nil, claimEpoch: 0, claimedAt: nil, notes: [], linkedThreads: [], linkedCommits: [],
            unreadEdits: [], createdAt: now, updatedAt: now
        )
        try save(record)
        return record
    }

    func update(id: String, actor: String, status: TaskStatus? = nil, claim: Bool? = nil, forceTakeover: Bool = false,
                releaseClaim: Bool = false, note: String? = nil, ownerStatus: String? = nil, blockedBy: [String]? = nil,
                body: String? = nil, priority: TaskPriority? = nil, linkThread: String? = nil, linkCommit: String? = nil) throws -> TaskRecord {
        let all = Dictionary(uniqueKeysWithValues: try loadAll().map { ($0.id, $0) })
        guard var task = all[id] else { throw DomainError("task.not_found", ["task": id]) }
        let previousStatus = task.status
        let previousClaim = task.claimHolder
        let now = Date()

        // Exclusive claims and stale-holder protection.
        if claim == true {
            if let holder = task.claimHolder, holder != actor, !forceTakeover {
                throw DomainError("task.already_claimed", ["task": id, "holder": holder])
            }
            if task.claimHolder != actor {
                task.claimHolder = actor
                task.claimEpoch += 1
                task.claimedAt = now
            }
        }
        if let holder = task.claimHolder, holder != actor {
            if status != nil || releaseClaim {
                throw DomainError("task.claim_lost", ["task": id, "holder": holder])
            }
        }
        if releaseClaim {
            task.claimHolder = nil
            task.claimedAt = nil
        }

        if let blockedBy {
            let unique = Array(Set(blockedBy)).sorted()
            for dep in unique {
                guard all[dep] != nil else { throw DomainError("task.not_found", ["task": dep]) }
                if Self.wouldCreateCycle(taskID: id, newDependencies: unique, all: all) {
                    throw DomainError("task.cycle", ["task": id])
                }
            }
            task.blockedBy = unique
        }

        var editedWhileClaimed = false
        if let body, body != task.body {
            task.body = body
            editedWhileClaimed = true
        }
        if let priority, priority != task.priority {
            task.priority = priority
            editedWhileClaimed = true
        }
        if editedWhileClaimed, let holder = task.claimHolder, holder != actor {
            task.unreadEdits.append("[\(ISO8601DateFormatter().string(from: now))] updated by \(actor)")
        }

        if let status {
            task.status = status
            if status.isTerminal {
                task.claimHolder = nil
                task.claimedAt = nil
            }
        }
        if let ownerStatus { task.ownerStatus = ownerStatus }
        if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            task.notes.append(TaskNote(author: actor, text: note, createdAt: now))
        }
        if let linkThread, !linkThread.isEmpty, !task.linkedThreads.contains(linkThread) {
            task.linkedThreads.append(linkThread)
        }
        if let linkCommit, !linkCommit.isEmpty, !task.linkedCommits.contains(linkCommit) {
            task.linkedCommits.append(linkCommit)
        }
        task.updatedAt = now
        try save(task)

        notify(TaskChangeEvent(task: task, previousStatus: previousStatus, previousClaimHolder: previousClaim))
        return task
    }

    func configureSlots(laneID: String, limit: Int, driver: String? = nil, model: String? = nil, effort: String? = nil,
                        preview: Bool = false) throws -> (config: LaneSlotConfig, activeCount: Int, readyToStart: [TaskRecord]) {
        let clampedLimit = max(1, min(limit, 32))
        let all = try loadAll()
        let map = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        guard map[laneID] != nil else { throw DomainError("task.not_found", ["task": laneID]) }

        let config = LaneSlotConfig(laneID: laneID, limit: clampedLimit, driver: driver, model: model, effort: effort)
        if !preview {
            let encoded = try Self.encode(config)
            try pool.write { db in
                try db.execute(sql: "INSERT OR REPLACE INTO lane_slot (lane_id, data) VALUES (?, ?)", arguments: [laneID, encoded])
            }
        }
        let children = all.filter { $0.parentID == laneID }
        let activeCount = children.filter { $0.status == .inProgress || ($0.status == .open && $0.claimHolder != nil) }.count
        let availableSlots = max(0, clampedLimit - activeCount)
        let ready = children
            .filter { Self.isReady($0, all: map) }
            .sorted { ($0.priority, $0.createdAt, $0.id) > ($1.priority, $1.createdAt, $1.id) }
        return (config, activeCount, Array(ready.prefix(availableSlots)))
    }

    static func isReady(_ task: TaskRecord, all: [String: TaskRecord]) -> Bool {
        guard task.status == .open, task.claimHolder == nil else { return false }
        return task.blockedBy.allSatisfy { all[$0]?.status == .done }
    }

    static func wouldCreateCycle(taskID: String, newDependencies: [String], all: [String: TaskRecord]) -> Bool {
        if newDependencies.contains(taskID) { return true }
        var visited: Set<String> = []
        var stack = newDependencies
        while let current = stack.popLast() {
            if current == taskID { return true }
            guard visited.insert(current).inserted else { continue }
            if let deps = all[current]?.blockedBy {
                stack.append(contentsOf: deps)
            }
        }
        return false
    }

    private func loadAll() throws -> [TaskRecord] {
        try pool.read { db in
            try Data.fetchAll(db, sql: "SELECT data FROM task").map { try Self.decode(TaskRecord.self, $0) }
        }
    }

    private func save(_ record: TaskRecord) throws {
        let data = try Self.encode(record)
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO task (id, parent_id, project_id, status, updated_at, data) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [record.id, record.parentID, record.projectID, record.status.rawValue,
                                       record.updatedAt.timeIntervalSince1970, data])
        }
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}
