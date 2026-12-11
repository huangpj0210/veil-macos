import CryptoKit
import Foundation
import GRDB
import VeilEngine
import VeilProtocol

public enum ShareMetricTone: String, Codable, Sendable {
    case neutral, positive, negative
}

public struct ShareMetricItem: Codable, Sendable, Equatable {
    public var label: String
    public var value: String
    public var delta: String?
    public var tone: ShareMetricTone

    public init(label: String, value: String, delta: String? = nil, tone: ShareMetricTone = .neutral) {
        self.label = label
        self.value = value
        self.delta = delta
        self.tone = tone
    }
}

/// Safe allowlisted interactive/display blocks for shared cards (`SEC-06`).
/// No raw HTML or scripts are ever accepted or executed.
public enum ShareBlock: Codable, Sendable, Equatable {
    case markdown(text: String)
    case metrics(columns: Int, items: [ShareMetricItem])
    case choices(id: String, prompt: String, options: [String], multiSelect: Bool)
    case yesNo(id: String, prompt: String, yesLabel: String, noLabel: String)
    case attachment(path: String, mediaType: String, caption: String?)
    case localhostPreview(port: Int, path: String?, title: String?)
}

public enum ShareStatus: String, Codable, Sendable {
    case open, answered, dismissed
}

public struct ShareRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var threadID: String
    public var key: String?
    public var title: String
    public var blocks: [ShareBlock]
    public var contentDigest: String
    public var status: ShareStatus
    public var answerText: String?
    public var answerData: [String: [String]]
    public var answeredDigest: String?
    public var answeredAt: Date?
    public var createdAt: Date
    public var updatedAt: Date
}

/// Interactive review shares and non-blocking inbox cards (`<dataDir>/shares.sqlite`).
actor ShareInbox {
    private let pool: DatabasePool
    private var waiters: [String: [UUID: CheckedContinuation<ShareRecord?, Never>]] = [:]
    private var onAnswered: (@Sendable (ShareRecord) async -> Void)?

    init(path: String, onAnswered: (@Sendable (ShareRecord) async -> Void)? = nil) throws {
        self.onAnswered = onAnswered
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        pool = try DatabasePool(path: path, configuration: config)
        try Self.migrator.migrate(pool)
    }

    func setOnAnswered(_ handler: @escaping @Sendable (ShareRecord) async -> Void) {
        onAnswered = handler
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("shares-v1") { db in
            try db.execute(sql: """
                CREATE TABLE share (
                    id TEXT PRIMARY KEY,
                    thread_id TEXT NOT NULL,
                    share_key TEXT,
                    status TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE INDEX share_thread_key ON share(thread_id, share_key);
                CREATE INDEX share_status ON share(status, updated_at);
                """)
        }
        return migrator
    }

    func post(threadID: String, key: String? = nil, title: String, blocks: [ShareBlock]) throws -> ShareRecord {
        let trimmedKey = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        let now = Date()
        let digest = Self.computeDigest(title: title, blocks: blocks)

        let existingID: String? = try pool.read { db in
            guard let normalizedKey else { return nil }
            return try String.fetchOne(
                db,
                sql: "SELECT id FROM share WHERE thread_id = ? AND share_key = ? AND status = 'open' ORDER BY updated_at DESC LIMIT 1",
                arguments: [threadID, normalizedKey]
            )
        }
        let id = existingID ?? TypeID.make("shr")
        let createdAt: Date
        if let existingID, let existing = try get(id: existingID) {
            createdAt = existing.createdAt
        } else {
            createdAt = now
        }
        let record = ShareRecord(
            id: id, threadID: threadID, key: normalizedKey, title: title, blocks: blocks,
            contentDigest: digest, status: .open, answerText: nil, answerData: [:],
            answeredDigest: nil, answeredAt: nil, createdAt: createdAt, updatedAt: now
        )
        try save(record)
        return record
    }

    func get(id: String) throws -> ShareRecord? {
        try pool.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT data FROM share WHERE id = ?", arguments: [id]) else { return nil }
            return try Self.decode(ShareRecord.self, data)
        }
    }

    func list(threadID: String? = nil, unreadOnly: Bool = false) throws -> [ShareRecord] {
        try pool.read { db in
            var clauses: [String] = []
            var args: [any DatabaseValueConvertible] = []
            if let threadID, !threadID.isEmpty {
                clauses.append("thread_id = ?")
                args.append(threadID)
            }
            if unreadOnly {
                clauses.append("status = 'open'")
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Data.fetchAll(db, sql: "SELECT data FROM share \(whereSQL) ORDER BY updated_at DESC LIMIT 200",
                                         arguments: StatementArguments(args))
            return try rows.map { try Self.decode(ShareRecord.self, $0) }
        }
    }

    func answer(id: String, text: String?, data: [String: [String]] = [:], dismiss: Bool = false) throws -> ShareRecord {
        guard var record = try get(id: id) else {
            throw DomainError("share.not_found", ["share": id])
        }
        guard record.status == .open else {
            return record
        }
        let now = Date()
        record.status = dismiss ? .dismissed : .answered
        record.answerText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        record.answerData = data
        record.answeredDigest = record.contentDigest
        record.answeredAt = now
        record.updatedAt = now
        try save(record)

        if let pending = waiters.removeValue(forKey: id), !pending.isEmpty {
            for continuation in pending.values {
                continuation.resume(returning: record)
            }
        } else if !dismiss, let handler = onAnswered {
            // Non-blocking shares (or already-detached calls) forward the reply to the thread.
            let answeredRecord = record
            Task.detached { await handler(answeredRecord) }
        }
        return record
    }

    func waitForAnswer(id: String, timeout: Duration) async -> ShareRecord? {
        if let current = try? get(id: id), current.status != .open {
            return current
        }
        let token = UUID()
        return await withTaskGroup(of: ShareRecord?.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    await self.awaitResolution(id: id, token: token)
                } onCancel: {
                    Task { await self.cancelWaiter(id: id, token: token) }
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil {
                self.cancelWaiter(id: id, token: token)
            }
            return first
        }
    }

    private func awaitResolution(id: String, token: UUID) async -> ShareRecord? {
        if Task.isCancelled { return nil }
        if let current = try? get(id: id), current.status != .open {
            return current
        }
        return await withCheckedContinuation { continuation in
            if Task.isCancelled {
                continuation.resume(returning: nil)
                return
            }
            waiters[id, default: [:]][token] = continuation
        }
    }

    private func cancelWaiter(id: String, token: UUID) {
        guard let continuation = waiters[id]?.removeValue(forKey: token) else { return }
        if waiters[id]?.isEmpty == true { waiters.removeValue(forKey: id) }
        continuation.resume(returning: nil)
    }

    func stop() {
        let all = waiters
        waiters.removeAll()
        for map in all.values {
            for continuation in map.values {
                continuation.resume(returning: nil)
            }
        }
    }

    static func computeDigest(title: String, blocks: [ShareBlock]) -> String {
        struct Payload: Encodable {
            let title: String
            let blocks: [ShareBlock]
        }
        let data = (try? encode(Payload(title: title, blocks: blocks))) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func save(_ record: ShareRecord) throws {
        let data = try Self.encode(record)
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO share (id, thread_id, share_key, status, updated_at, data) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [record.id, record.threadID, record.key, record.status.rawValue,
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
