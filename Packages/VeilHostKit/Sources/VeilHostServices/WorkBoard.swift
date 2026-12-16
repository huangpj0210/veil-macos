import Foundation
import GRDB
import VeilEngine
import VeilProtocol

public enum WorkItemStatus: String, Codable, Sendable, CaseIterable {
    case open
    case inProgress = "in_progress"
    case blocked
    case done
    case canceled

    public var isTerminal: Bool { self == .done || self == .canceled }
}

public enum WorkItemPriority: String, Codable, Sendable, CaseIterable, Comparable {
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

public struct WorkItemNote: Codable, Sendable, Equatable {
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

public struct WorkItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var projectID: String?
    public var parentID: String?
    public var title: String
    public var body: String
    public var status: WorkItemStatus
    public var priority: WorkItemPriority
    public var blockedBy: [String]
    public var labels: [String]
    public var ownerStatus: String?
    public var claimHolder: String?
    public var claimEpoch: Int
    public var claimedAt: Date?
    public var notes: [WorkItemNote]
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

public struct WorkChangeEvent: Sendable, Equatable {
    public var item: WorkItem
    public var previousStatus: WorkItemStatus
    public var previousClaimHolder: String?
}

/// Agent collaboration checklist (DAG with dependencies `blockedBy`, exclusive
/// claims, stale-holder protection, and lane slot scheduling), persisted in the
/// host database separately from engineering tasks (doc 06 §6.5).
actor WorkBoard {
    private let pool: DatabasePool
    private var listeners: [UUID: @Sendable (WorkChangeEvent) async -> Void] = [:]

    /// Tables live in the host database (`EngineStore.database`); one file, one writer.
    init(database: DatabasePool) throws {
        pool = database
        try Self.migrator.migrate(pool)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("work-v1") { db in
            try db.execute(sql: """
                CREATE TABLE work_item (
                    id TEXT PRIMARY KEY,
                    parent_id TEXT,
                    project_id TEXT,
                    status TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE INDEX work_item_parent ON work_item(parent_id, status);
                CREATE INDEX work_item_project ON work_item(project_id, status);
                CREATE TABLE work_lane_slot (
                    lane_id TEXT PRIMARY KEY,
                    data BLOB NOT NULL
                );
                """)
        }
        return migrator
    }

    @discardableResult
    func addListener(_ handler: @escaping @Sendable (WorkChangeEvent) async -> Void) -> UUID {
        let id = UUID()
        listeners[id] = handler
        return id
    }

    func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }

    private func notify(_ event: WorkChangeEvent) {
        let handlers = Array(listeners.values)
        for handler in handlers {
            Task.detached { await handler(event) }
        }
    }

    func get(id: String) throws -> WorkItem? {
        try pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT data FROM work_item WHERE id = ?", arguments: [id]) else { return nil }
            return try Self.decode(WorkItem.self, data)
        }
    }

    func list(parentID: String? = nil, projectID: String? = nil, readyOnly: Bool = false, includeFinished: Bool = false) throws -> [WorkItem] {
        let all = try loadAll()
        let map = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return all.filter { item in
            if let parentID, item.parentID != parentID { return false }
            if let projectID, item.projectID != projectID { return false }
            if !includeFinished, item.status.isTerminal { return false }
            if readyOnly, !Self.isReady(item, all: map) { return false }
            return true
        }
        .sorted { ($0.priority, $0.createdAt, $0.id) > ($1.priority, $1.createdAt, $1.id) }
    }

    func create(title: String, body: String = "", parentID: String? = nil, projectID: String? = nil,
                priority: WorkItemPriority = .normal, blockedBy: [String] = [], labels: [String] = []) throws -> WorkItem {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "title"]) }
        let all = Dictionary(uniqueKeysWithValues: try loadAll().map { ($0.id, $0) })
        if let parentID, all[parentID] == nil {
            throw DomainError(VPErrorCode.workNotFound, ["work": parentID])
        }
        for dep in blockedBy where all[dep] == nil {
            throw DomainError(VPErrorCode.workNotFound, ["work": dep])
        }
        let now = Date()
        let id = TypeID.make("wrk")
        let record = WorkItem(
            id: id, projectID: projectID, parentID: parentID, title: trimmed, body: body, status: .open,
            priority: priority, blockedBy: Array(Set(blockedBy)).sorted(), labels: labels, ownerStatus: nil,
            claimHolder: nil, claimEpoch: 0, claimedAt: nil, notes: [], linkedThreads: [], linkedCommits: [],
            unreadEdits: [], createdAt: now, updatedAt: now
        )
        try save(record)
        return record
    }

    func update(id: String, actor: String, status: WorkItemStatus? = nil, claim: Bool? = nil, forceTakeover: Bool = false,
                releaseClaim: Bool = false, note: String? = nil, ownerStatus: String? = nil, blockedBy: [String]? = nil,
                body: String? = nil, priority: WorkItemPriority? = nil, linkThread: String? = nil, linkCommit: String? = nil) throws -> WorkItem {
        let all = Dictionary(uniqueKeysWithValues: try loadAll().map { ($0.id, $0) })
        guard var item = all[id] else { throw DomainError(VPErrorCode.workNotFound, ["work": id]) }
        let previousStatus = item.status
        let previousClaim = item.claimHolder
        let now = Date()

        // Exclusive claims and stale-holder protection.
        if claim == true {
            if let holder = item.claimHolder, holder != actor, !forceTakeover {
                throw DomainError(VPErrorCode.workAlreadyClaimed, ["work": id, "holder": holder])
            }
            if item.claimHolder != actor {
                item.claimHolder = actor
                item.claimEpoch += 1
                item.claimedAt = now
            }
        }
        if let holder = item.claimHolder, holder != actor {
            if status != nil || releaseClaim {
                throw DomainError(VPErrorCode.workClaimLost, ["work": id, "holder": holder])
            }
        }
        if releaseClaim {
            item.claimHolder = nil
            item.claimedAt = nil
        }

        if let blockedBy {
            let unique = Array(Set(blockedBy)).sorted()
            for dep in unique {
                guard all[dep] != nil else { throw DomainError(VPErrorCode.workNotFound, ["work": dep]) }
                if Self.wouldCreateCycle(workID: id, newDependencies: unique, all: all) {
                    throw DomainError(VPErrorCode.workCycle, ["work": id])
                }
            }
            item.blockedBy = unique
        }

        var editedWhileClaimed = false
        if let body, body != item.body {
            item.body = body
            editedWhileClaimed = true
        }
        if let priority, priority != item.priority {
            item.priority = priority
            editedWhileClaimed = true
        }
        if editedWhileClaimed, let holder = item.claimHolder, holder != actor {
            item.unreadEdits.append("[\(ISO8601DateFormatter().string(from: now))] updated by \(actor)")
        }

        if let status {
            item.status = status
            if status.isTerminal {
                item.claimHolder = nil
                item.claimedAt = nil
            }
        }
        if let ownerStatus { item.ownerStatus = ownerStatus }
        if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            item.notes.append(WorkItemNote(author: actor, text: note, createdAt: now))
        }
        if let linkThread, !linkThread.isEmpty, !item.linkedThreads.contains(linkThread) {
            item.linkedThreads.append(linkThread)
        }
        if let linkCommit, !linkCommit.isEmpty, !item.linkedCommits.contains(linkCommit) {
            item.linkedCommits.append(linkCommit)
        }
        item.updatedAt = now
        try save(item)

        notify(WorkChangeEvent(item: item, previousStatus: previousStatus, previousClaimHolder: previousClaim))
        return item
    }

    func configureSlots(laneID: String, limit: Int, driver: String? = nil, model: String? = nil, effort: String? = nil,
                        preview: Bool = false) throws -> (config: LaneSlotConfig, activeCount: Int, readyToStart: [WorkItem]) {
        let clampedLimit = max(1, min(limit, 32))
        let all = try loadAll()
        let map = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        guard map[laneID] != nil else { throw DomainError(VPErrorCode.workNotFound, ["work": laneID]) }

        let config = LaneSlotConfig(laneID: laneID, limit: clampedLimit, driver: driver, model: model, effort: effort)
        if !preview {
            let encoded = try Self.encode(config)
            try pool.write { db in
                try db.execute(sql: "INSERT OR REPLACE INTO work_lane_slot (lane_id, data) VALUES (?, ?)", arguments: [laneID, encoded])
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

    static func isReady(_ item: WorkItem, all: [String: WorkItem]) -> Bool {
        guard item.status == .open, item.claimHolder == nil else { return false }
        return item.blockedBy.allSatisfy { all[$0]?.status == .done }
    }

    static func wouldCreateCycle(workID: String, newDependencies: [String], all: [String: WorkItem]) -> Bool {
        if newDependencies.contains(workID) { return true }
        var visited: Set<String> = []
        var stack = newDependencies
        while let current = stack.popLast() {
            if current == workID { return true }
            guard visited.insert(current).inserted else { continue }
            if let deps = all[current]?.blockedBy {
                stack.append(contentsOf: deps)
            }
        }
        return false
    }

    private func loadAll() throws -> [WorkItem] {
        try pool.read { db in
            try Data.fetchAll(db, sql: "SELECT data FROM work_item").map { try Self.decode(WorkItem.self, $0) }
        }
    }

    private func save(_ record: WorkItem) throws {
        let data = try Self.encode(record)
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO work_item (id, parent_id, project_id, status, updated_at, data) VALUES (?, ?, ?, ?, ?, ?)",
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
