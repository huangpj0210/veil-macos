import Foundation
import GRDB
import VeilEngine
import VeilProtocol

extension TeamService {
    static let maxRulesPerChat = 32
    static let maxRuleName = 80
    static let maxRuleBytes = 4_096
    static let maxRuleBranch = 200

    /// Something that happened in the project's repository, as `gh` reports it.
    struct SourceEvent: Sendable, Equatable {
        /// What tells one event from another: a pull request's number, a run.
        var id: String
        var atMs: Int64
        var branch: String
        /// How the member is told about it.
        var line: String
    }

    static func installEventRules(in db: Database) throws {
        // Event rules (MA-57), what each of them has brought into its chat
        // already, and how far each project has been looked at.
        try db.execute(sql: """
                CREATE TABLE team_event_rule (
                    id TEXT PRIMARY KEY,
                    chat_id TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE INDEX team_event_rule_chat ON team_event_rule(chat_id);
                CREATE TABLE team_event_seen (
                    rule_id TEXT NOT NULL,
                    event_id TEXT NOT NULL,
                    seen_at_ms INTEGER NOT NULL,
                    PRIMARY KEY (rule_id, event_id)
                );
                CREATE TABLE team_event_cursor (
                    project_id TEXT PRIMARY KEY,
                    at_ms INTEGER NOT NULL
                );
            """)
    }

    // MARK: - The rules

    /// The event rules there are, or those of one chat; only the running ones when asked.
    func eventRules(chatID: String? = nil, includePaused: Bool = true) throws -> [VPEventRule] {
        try pool.read { db in
            var sql = "SELECT data FROM team_event_rule"
            var arguments: [any DatabaseValueConvertible] = []
            if let chatID {
                sql += " WHERE chat_id = ?"
                arguments.append(chatID)
            }
            let rules = try Data.fetchAll(db, sql: sql + " ORDER BY updated_at_ms DESC LIMIT 500", arguments: StatementArguments(arguments))
                .map { try VPEventRule(serializedBytes: $0) }
            return includePaused ? rules : rules.filter { $0.pauseReason == .unspecified }
        }
    }

    func eventRule(id: String) throws -> VPEventRule? {
        try pool.read { db in
            guard let bytes = try Data.fetchOne(db, sql: "SELECT data FROM team_event_rule WHERE id = ?", arguments: [id]) else { return nil }
            return try VPEventRule(serializedBytes: bytes)
        }
    }

    /// Creates an event rule (empty `id`) or replaces what can change in one.
    /// The host owns the identifiers, the times and what a rule has run.
    func put(_ request: VPRulePutRequest, receipt: AtomicHostReceipt<VPEventRule>? = nil) async throws -> VPEventRule {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        var rule = request.rule
        let stored = rule.id.isEmpty ? nil : try eventRule(id: rule.id)
        func refuse(_ field: String) -> DomainError { DomainError(VPErrorCode.invalidArgument, ["field": field]) }
        if rule.id.isEmpty {
            // An event rule is about a project's repository, so it belongs to a group.
            guard let chat = try self.chat(id: rule.chatID), chat.kind == .group else { throw refuse("chat_id") }
            guard try self.member(id: rule.memberID) != nil, chat.memberIds.contains(rule.memberID) else { throw refuse("member_id") }
            guard try eventRules(chatID: chat.id).count < Self.maxRulesPerChat else {
                throw DomainError(VPErrorCode.teamLimitReached, ["limit": "\(Self.maxRulesPerChat)"])
            }
            rule.id = TypeID.make("evr")
            rule.projectID = chat.projectID
            rule.createdAtMs = VPMap.millis(clock())
        } else {
            guard let stored else { throw DomainError(VPErrorCode.teamRuleNotFound, ["rule": rule.id]) }
            rule.chatID = stored.chatID
            rule.projectID = stored.projectID
            rule.createdAtMs = stored.createdAtMs
            rule.lastRunAtMs = stored.lastRunAtMs
            rule.runCount = stored.runCount
        }
        rule.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.instruction = rule.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.branch = rule.branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.name.isEmpty, rule.name.count <= Self.maxRuleName else { throw refuse("name") }
        guard !rule.instruction.isEmpty, rule.instruction.utf8.count <= Self.maxRuleBytes else { throw refuse("instruction") }
        guard rule.kind == .prMerged || rule.kind == .ciFailed else { throw refuse("kind") }
        guard rule.branch.count <= Self.maxRuleBranch, !rule.branch.hasPrefix("-") else { throw refuse("branch") }
        // Only the user pauses and resumes a rule here. The host's reasons are the host's to
        // clear: an edit may carry the reason a rule is paused for back unchanged, nothing else.
        guard rule.pauseReason == .unspecified || rule.pauseReason == .user || rule.pauseReason == stored?.pauseReason else {
            throw refuse("pause_reason")
        }
        try save(rule, receipt: receipt)
        broadcast(updatedRules: [rule])
        return rule
    }

    func deleteEventRule(id: String, receipt: AtomicHostReceipt<Void>? = nil) async throws {
        let deleted = try await pool.write { db -> Bool in
            let exists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM team_event_rule WHERE id = ?", arguments: [id]) ?? 0
            guard exists > 0 else { return false }
            try db.execute(sql: "DELETE FROM team_event_seen WHERE rule_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM team_event_rule WHERE id = ?", arguments: [id])
            try receipt?.write((), in: db)
            return true
        }
        guard deleted else { throw DomainError(VPErrorCode.teamRuleNotFound, ["rule": id]) }
        broadcast(removedRuleIDs: [id])
    }

    /// Pauses a rule for a reason of the host's, or resumes it (`.unspecified`).
    @discardableResult
    func setEventRule(id: String, paused reason: VPEventRulePauseReason) async throws -> VPEventRule {
        guard var rule = try eventRule(id: id) else { throw DomainError(VPErrorCode.teamRuleNotFound, ["rule": id]) }
        guard rule.pauseReason != reason else { return rule }
        rule.pauseReason = reason
        try save(rule)
        broadcast(updatedRules: [rule])
        return rule
    }

    /// The event rules of a chat that are running, paused for a reason of the host's.
    @discardableResult
    func pauseEventRules(chatID: String, reason: VPEventRulePauseReason) async throws -> [VPEventRule] {
        var changed: [VPEventRule] = []
        for var rule in try eventRules(chatID: chatID) where rule.pauseReason == .unspecified {
            rule.pauseReason = reason
            try save(rule)
            changed.append(rule)
        }
        broadcast(updatedRules: changed)
        return changed
    }

    private func save(_ rule: VPEventRule, receipt: AtomicHostReceipt<VPEventRule>? = nil) throws {
        let data = try rule.serializedData()
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO team_event_rule (id, chat_id, updated_at_ms, data) VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET chat_id = excluded.chat_id, updated_at_ms = excluded.updated_at_ms, data = excluded.data
                """, arguments: [rule.id, rule.chatID, VPMap.millis(clock()), data])
            try receipt?.write(rule, in: db)
        }
    }

    // MARK: - What a rule has seen

    /// The events of a list a rule has not brought into its chat yet.
    func unseenEvents(_ events: [SourceEvent], ruleID: String) throws -> [SourceEvent] {
        let seen = try pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT event_id FROM team_event_seen WHERE rule_id = ?", arguments: [ruleID]))
        }
        return events.filter { !seen.contains($0.id) }
    }

    /// Notes that the rule spoke for these events, and that it ran.
    func recordEventRun(ruleID: String, seen eventIDs: [String]) throws {
        let nowMs = VPMap.millis(clock())
        guard var rule = try eventRule(id: ruleID) else { return }
        rule.lastRunAtMs = nowMs
        rule.runCount += 1
        let data = try rule.serializedData()
        try pool.write { db in
            for eventID in eventIDs {
                try db.execute(sql: "INSERT OR IGNORE INTO team_event_seen (rule_id, event_id, seen_at_ms) VALUES (?, ?, ?)",
                               arguments: [ruleID, eventID, nowMs])
            }
            try db.execute(sql: "UPDATE team_event_rule SET data = ? WHERE id = ?", arguments: [data, ruleID])
        }
    }

    static func deleteEventRules(chatID: String? = nil, memberID: String? = nil, in db: Database) throws -> [String] {
        let trimmedChat = chatID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedChat, trimmedChat.isEmpty { return [] }
        let trimmedMember = memberID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedMember, trimmedMember.isEmpty { return [] }
        var sql = "SELECT data FROM team_event_rule"
        var arguments: [any DatabaseValueConvertible] = []
        if let trimmedChat {
            sql += " WHERE chat_id = ?"
            arguments.append(trimmedChat)
        }
        let rules = try Data.fetchAll(db, sql: sql + " ORDER BY updated_at_ms DESC", arguments: StatementArguments(arguments))
            .map { try VPEventRule(serializedBytes: $0) }
        var removed: [String] = []
        for rule in rules where trimmedMember == nil || rule.memberID == trimmedMember {
            try db.execute(sql: "DELETE FROM team_event_seen WHERE rule_id = ?", arguments: [rule.id])
            try db.execute(sql: "DELETE FROM team_event_rule WHERE id = ?", arguments: [rule.id])
            removed.append(rule.id)
        }
        return removed
    }

    /// Removes the rules of a member or of a chat; used when either goes away.
    func removeEventRules(chatID: String? = nil, memberID: String? = nil) throws -> [String] {
        try pool.write { db in
            try Self.deleteEventRules(chatID: chatID, memberID: memberID, in: db)
        }
    }
}
