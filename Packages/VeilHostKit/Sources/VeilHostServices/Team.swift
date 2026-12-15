import Foundation
import GRDB
import os
import VeilEngine
import VeilProtocol

/// Persistent host-owned team (MA-50): long-lived members and the chats they
/// speak in, in the host database. The engine records which member a
/// turn belongs to. Who the members are, what they are told and who is in a
/// chat live here and are read again for every turn, so an edit takes effect
/// even on a turn that was already waiting.
actor TeamService {
    private var removingInstances = Set<String>()

    // Member writes share this actor. Reserve across the processor await so
    // an edit cannot bind a member after the check and before removal.
    func whileUnassigned<T: Sendable>(_ id: InstanceID, remove: @Sendable () async throws -> T) async throws -> T {
        guard !removingInstances.contains(id.rawValue), try !members().contains(where: { member in
            ([member.selection] + member.fallbacks).contains { $0.instanceID == id.rawValue }
        }) else { throw DomainError(VPErrorCode.providerInstanceInUse, ["instance": id.rawValue]) }
        removingInstances.insert(id.rawValue)
        defer { removingInstances.remove(id.rawValue) }
        return try await remove()
    }

    static let maxMembers = 64
    static let maxMembersPerChat = 16
    static let maxTitleLength = 80
    static let rolePrefix = "member:"

    let pool: DatabasePool
    let processor: CommandProcessor
    /// Where the chats' messages are read from for their previews; nil keeps none.
    let store: EngineStore?
    let clock: @Sendable () -> Date
    /// The timeline position of each chat's preview, to notice "start fresh" passing it.
    var previewOrdinals: [String: UInt64] = [:]
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "team")

    private var subscribers: [UUID: AsyncStream<VPTeamUpdate>.Continuation] = [:]
    var openingDirectChats: [String: Task<VPChatResponse, any Error>] = [:]
    private var busTask: Task<Void, Never>?
    private var busSubID: UUID?
    private(set) var stopped = false

    /// Tables live in the host database (`EngineStore.database`); one file, one writer.
    init(database: DatabasePool, processor: CommandProcessor, store: EngineStore? = nil, clock: @escaping @Sendable () -> Date = { Date() }) throws {
        self.processor = processor
        self.store = store
        self.clock = clock
        pool = database
        try Self.migrator.migrate(pool)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("team-v1") { db in
            try db.execute(sql: """
                CREATE TABLE team_member (
                    id TEXT PRIMARY KEY,
                    sort INTEGER NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE TABLE team_chat (
                    id TEXT PRIMARY KEY,
                    kind INTEGER NOT NULL,
                    member_id TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    data BLOB NOT NULL
                );
                CREATE INDEX team_chat_direct ON team_chat(kind, member_id);
                CREATE TABLE team_memory (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    member_id TEXT NOT NULL,
                    project_id TEXT NOT NULL DEFAULT '',
                    text TEXT NOT NULL,
                    created_at_ms INTEGER NOT NULL,
                    by_member INTEGER NOT NULL DEFAULT 0,
                    undone INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX team_memory_owner ON team_memory(member_id, project_id, seq);
                """)
            try installEventRules(in: db)
        }
        return migrator
    }

    // MARK: - Lifecycle

    func start() {
        guard busTask == nil, !stopped else { return }
        let sub = processor.bus.subscribe()
        busSubID = sub.id
        busTask = Task { [weak self] in
            // Chats said things while the host was away, or before it kept their previews.
            await self?.refreshAllPreviews()
            for await note in sub.stream {
                guard !Task.isCancelled else { break }
                await self?.handleCommittedEvents(note.events)
            }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        busTask?.cancel()
        busTask = nil
        if let busSubID {
            processor.bus.unsubscribe(busSubID)
            self.busSubID = nil
        }
        for continuation in subscribers.values {
            continuation.finish()
        }
        subscribers.removeAll()
    }

    /// A chat whose thread was archived by another path (a CLI call, a
    /// rollback) leaves the team page with it.
    private func handleCommittedEvents(_ events: [StoredEvent]) async {
        for event in events {
            guard case let .thread(record) = event.payload, record.lifecycle == .archived, record.chat != nil,
                  let forgotten = try? forget(threadID: record.id), forgotten.chat else { continue }
            broadcast(removedChatIDs: [record.id.rawValue], removedRuleIDs: forgotten.rules)
        }
        for chat in await chatsWithNewMessages(in: events).sorted() { await refreshPreview(chat) }
    }

    // MARK: - Subscriptions

    func watch() async -> AsyncStream<VPTeamUpdate> {
        let id = UUID()
        // Read the snapshot and register the subscriber without yielding the
        // actor in between. Otherwise a concurrent member edit can be missed.
        let instances = await processor.read { $0.instances }
        let snapshotMembers = Self.decorate((try? members()) ?? [], instances: instances, now: clock())
        let snapshotChats = (try? chats()) ?? []
        let snapshotRules = (try? eventRules()) ?? []
        return AsyncStream { continuation in
            continuation.yield(.with {
                $0.snapshot = .with {
                    $0.members = snapshotMembers
                    $0.chats = snapshotChats
                    $0.eventRules = snapshotRules
                }
            })
            if stopped {
                continuation.finish()
                return
            }
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    func broadcast(updated members: [VPTeamMember] = [], removed memberIDs: [String] = [],
                   updatedChat chats: [VPTeamChat] = [], removedChatIDs: [String] = [],
                   updatedRules rules: [VPEventRule] = [], removedRuleIDs: [String] = [],
                   updatedMemories memories: [VPMemory] = []) {
        guard !subscribers.isEmpty,
              !members.isEmpty || !memberIDs.isEmpty || !chats.isEmpty || !removedChatIDs.isEmpty || !rules.isEmpty || !removedRuleIDs.isEmpty || !memories.isEmpty
        else { return }
        let update = VPTeamUpdate.with {
            $0.delta = .with {
                $0.members = members
                $0.removedMemberIds = memberIDs
                $0.chats = chats
                $0.removedChatIds = removedChatIDs
                $0.eventRules = rules
                $0.removedEventRuleIds = removedRuleIDs
                $0.memories = memories
            }
        }
        for continuation in subscribers.values { continuation.yield(update) }
    }

    // MARK: - Members

    /// Stored members in the order the user put them.
    func members() throws -> [VPTeamMember] {
        try pool.read { db in
            try Data.fetchAll(db, sql: "SELECT data FROM team_member ORDER BY sort ASC, updated_at_ms ASC")
                .map { try VPTeamMember(serializedBytes: $0) }
        }
    }

    func member(id: String) throws -> VPTeamMember? {
        try pool.read { db in
            guard let bytes = try Data.fetchOne(db, sql: "SELECT data FROM team_member WHERE id = ?", arguments: [id]) else { return nil }
            return try VPTeamMember(serializedBytes: bytes)
        }
    }

    /// The names of these members as they are now; one that is gone is left out.
    func names(of ids: Set<String>) -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        return Dictionary(((try? members()) ?? []).filter { ids.contains($0.id) }.map { ($0.id, $0.name) }, uniquingKeysWith: { $1 })
    }

    /// A first visit creates all four members together. Validate the localized
    /// drafts against each other and publish only after the transaction commits.
    func createPresets(_ drafts: [VPTeamMember], receipt: AtomicHostReceipt<[VPTeamMember]>? = nil) async throws -> [VPTeamMember] {
        let instances = await processor.read { $0.instances }
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard drafts.count == 4, drafts.allSatisfy({ $0.id.isEmpty }), try members().isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "members"])
        }
        let now = VPMap.millis(clock())
        var batch: [VPTeamMember] = []
        for var draft in drafts {
            draft.sort = 0
            batch.append(try Self.prepare(draft, existing: nil, among: batch, instances: instances, now: now))
        }
        return try save(batch, instances: instances, writeReceipt: receipt.map { r in
            { saved, db in try r.write(saved, in: db) }
        })
    }

    /// Creates a member (empty ID) or replaces one. Read the engine first
    /// to keep the member limit, revision check and write on one actor turn.
    func put(_ request: VPMemberPutRequest, receipt: AtomicHostReceipt<VPTeamMember>? = nil) async throws -> VPTeamMember {
        let instances = await processor.read { $0.instances }
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        let all = try members()
        let existing = all.first { $0.id == request.member.id }
        let member = try Self.prepare(request.member, existing: existing, among: all, instances: instances, now: VPMap.millis(clock()))
        let saved = try save([member], instances: instances, writeReceipt: receipt.map { r in
            { list, db in try r.write(list[0], in: db) }
        })[0]

        // Tasks that are still running report to the member under its new
        // permissions, even when the edit did not require a new session.
        if let existing, existing.revision != member.revision || existing.name != member.name || existing.selection != member.selection
            || existing.fallbacks != member.fallbacks || existing.ceiling != member.ceiling || existing.canDelegate != member.canDelegate {
            let successor = try? Self.assign(member, instances: instances, now: clock())
            for chat in try chats() where chat.memberIds.contains(member.id) {
                guard let threadID = ThreadID(validating: chat.id) else { continue }
                _ = try? await processor.submit(.chat(.rebindReturns(chat: threadID, memberID: member.id, role: successor)), origin: .system)
                if existing.selection != member.selection, follows(member.id, in: chat) {
                    _ = try? await processor.submit(.setSelection(threadID: threadID, selection: try VPMap.selection(member.selection),
                                                                 runtimeMode: nil, workMode: nil), origin: .system)
                }
            }
        }
        return saved
    }

    private static func prepare(_ draft: VPTeamMember, existing: VPTeamMember?, among all: [VPTeamMember],
                                instances: [InstanceID: InstanceRecord], now: Int64) throws -> VPTeamMember {
        var member = draft
        member.name = VPTeamMember.cleanName(member.name)
        if !member.id.isEmpty, existing == nil { throw DomainError(VPErrorCode.teamMemberNotFound, ["member": member.id]) }
        if existing == nil, all.count >= maxMembers {
            throw DomainError(VPErrorCode.teamLimitReached, ["limit": "\(maxMembers)"])
        }
        try validate(member, among: all, instances: instances)
        if let existing {
            member.revision = existing.revision + (resetsSession(existing, member) ? 1 : 0)
            member.createdAtMs = existing.createdAtMs
        } else {
            member.id = TypeID.make("mem")
            member.revision = 1
            member.createdAtMs = now
            if member.sort == 0 { member.sort = Int32(clamping: Int(all.last?.sort ?? 0) + 1) }
        }
        member.effectiveCeiling = .unspecified
        member.updatedAtMs = now
        return member
    }

    private func save(_ members: [VPTeamMember], instances: [InstanceID: InstanceRecord],
                      writeReceipt: (([VPTeamMember], Database) throws -> Void)? = nil) throws -> [VPTeamMember] {
        let saved = Self.decorate(members, instances: instances, now: clock())
        try pool.write { db in
            for member in members {
                // The processor snapshot used for validation may predate a deletion.
                for pick in [member.selection] + member.fallbacks {
                    guard !removingInstances.contains(pick.instanceID),
                          try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM instance WHERE id = ?)",
                                            arguments: [pick.instanceID]) == true else {
                        throw DomainError(VPErrorCode.providerNotFound, ["instance": pick.instanceID])
                    }
                }
                let data = try member.serializedData()
                try db.execute(sql: """
                    INSERT INTO team_member (id, sort, updated_at_ms, data) VALUES (?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET sort = excluded.sort, updated_at_ms = excluded.updated_at_ms, data = excluded.data
                    """, arguments: [member.id, member.sort, member.updatedAtMs, data])
            }
            try writeReceipt?(saved, db)
        }
        broadcast(updated: saved)
        return saved
    }

    private static let colorPattern = try! NSRegularExpression(pattern: #"^#[0-9A-Fa-f]{6}\z"#)

    /// Rejects what could never run or could not be addressed, with the field
    /// at fault. An agent that is not ready right now is not a reason to refuse.
    static func validate(_ member: VPTeamMember, among all: [VPTeamMember], instances: [InstanceID: InstanceRecord]) throws {
        func refuse(_ field: String, _ reason: String? = nil) -> DomainError {
            DomainError(VPErrorCode.invalidArgument, reason.map { ["field": field, "reason": $0] } ?? ["field": field])
        }
        guard !member.name.isEmpty, member.name.count <= VPTeamMember.maxNameLength, !member.name.contains("@") else { throw refuse("name") }
        guard !all.contains(where: { $0.id != member.id && VPTeamMember.nameKey($0.name) == VPTeamMember.nameKey(member.name) }) else { throw refuse("name", "taken") }
        guard member.duty.count <= VPTeamMember.maxDutyLength else { throw refuse("duty") }
        guard member.handbook.utf8.count <= VPTeamMember.maxHandbookBytes else { throw refuse("handbook") }
        guard member.avatar.count <= 32, member.color.isEmpty || colorPattern.firstMatch(in: member.color, range: NSRange(member.color.startIndex..., in: member.color)) != nil
        else { throw refuse("avatar") }
        guard let ceiling = VPMap.mode(member.ceiling) else { throw refuse("ceiling") }
        guard member.hasSelection, member.fallbacks.count <= VPTeamMember.maxFallbacks else { throw refuse("selection") }
        var owners: [String: InstanceID] = [:]
        for (index, option) in ([member.selection] + member.fallbacks).enumerated() {
            let selection = try VPMap.selection(option)
            guard let instance = instances[selection.instance], instance.state != .unsupported else {
                throw DomainError(VPErrorCode.providerNotFound, ["instance": selection.instance.rawValue])
            }
            // One instance per agent: a fallback must be another agent (MA-14).
            if let prior = owners[instance.driver], prior != instance.id { throw refuse("fallbacks") }
            owners[instance.driver] = instance.id
            // A model the agent does not offer can never run. An empty catalog is no proof either way.
            if let model = selection.model, !instance.models.isEmpty {
                guard let entry = instance.models.first(where: { $0.id == model && !$0.hidden }) else {
                    throw DomainError(VPErrorCode.providerModelUnavailable, ["model": model])
                }
                if let effort = option.options["effort"], !effort.isEmpty, !entry.efforts.contains(effort) {
                    throw DomainError(VPErrorCode.providerInvalidEffort)
                }
            }
            // A primary that cannot honor the cap is only usable with a
            // compatible fallback. An unprobed instance can still become ready.
            let unprobed = instance.capabilities.permissionModes.isEmpty && !instance.state.isRunnable
            guard (index == 0 && !member.fallbacks.isEmpty) || instance.supportedMode(atMost: ceiling) != nil || unprobed else {
                throw DomainError(VPErrorCode.providerUnsupportedMode, ["driver": instance.driver, "mode": ceiling.rawValue])
            }
        }
    }

    /// New duty, handbook or model: the member reads the conversation again (MA-50).
    static func resetsSession(_ before: VPTeamMember, _ after: VPTeamMember) -> Bool {
        before.duty != after.duty || before.handbook != after.handbook
            || before.selection.instanceID != after.selection.instanceID || before.selection.model != after.selection.model
    }

    // MARK: - What a member runs as

    /// A note is for one project; a direct chat has none, so its member keeps one general note.
    static func noteScope(of chat: VPTeamChat) -> String { chat.kind == .group ? chat.projectID : "" }

    /// Each line of the note is one entry: a member's writes add a line each,
    /// and so does the user when editing.
    static func notes(_ text: String) -> [MemberBrief.Note] {
        text.split(whereSeparator: \.isNewline).map { MemberBrief.Note(title: "", text: String($0).trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.text.isEmpty }
    }

    /// Report the cap of the agent that would actually answer, including a fallback.
    static func decorate(_ members: [VPTeamMember], instances: [InstanceID: InstanceRecord], now: Date) -> [VPTeamMember] {
        members.map { member in
            var copy = member
            let role = try? assign(member, instances: instances, now: now)
            copy.effectiveCeiling = role.map { VPMap.mode($0.ceiling) } ?? .unspecified
            return copy
        }
    }

    /// The frozen assignment a member's turn runs under: its model or the
    /// first fallback that can run now, capped at the ceiling its agent
    /// honours. The instructions stay empty: the host reads the handbook
    /// when the turn starts (`brief(for:)`).
    static func assign(_ member: VPTeamMember, instances: [InstanceID: InstanceRecord], now: Date,
                       parentCeiling: RuntimeMode = .fullAccess, exchangeDepth: Int? = nil) throws -> RoleAssignment {
        guard let memberCeiling = VPMap.mode(member.ceiling) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "ceiling"])
        }
        let ceiling = min(memberCeiling, parentCeiling)
        let resolver = RoleResolver(instances: instances, now: now)
        var reason: DomainError?
        for (index, candidate) in ([member.selection] + member.fallbacks).enumerated() {
            do {
                let (selection, instance) = try resolver.target(candidate)
                guard let effective = instance.supportedMode(atMost: ceiling) else {
                    throw DomainError(VPErrorCode.providerUnsupportedMode, ["driver": instance.driver, "mode": ceiling.rawValue])
                }
                var role = RoleAssignment(id: rolePrefix + member.id, selection: selection, ceiling: effective, readOnly: false, isolated: false,
                                          instructions: "", concurrent: 1, fallback: index > 0)
                role.member = MemberRef(id: member.id, name: member.name, revision: Int(member.revision),
                                        canDelegate: member.canDelegate, exchangeDepth: exchangeDepth)
                return role
            } catch let error as DomainError {
                reason = reason ?? error
            }
        }
        throw reason ?? DomainError(VPErrorCode.providerModelUnavailable)
    }

    func assignment(memberID: String, exchangeDepth: Int? = nil) async throws -> RoleAssignment {
        guard let member = try self.member(id: memberID) else { throw DomainError(VPErrorCode.teamMemberNotFound, ["member": memberID]) }
        return try Self.assign(member, instances: await processor.read { $0.instances }, now: clock(), exchangeDepth: exchangeDepth)
    }

    /// What a member is told on a turn (§8.8): in a chat, who it is and its
    /// handbook, the members it shares the chat with, and its notes; in a
    /// task, who handed it out and where it works. Nil when the turn is not
    /// a member's.
    func brief(for effect: StartTurnEffect) async throws -> MemberBrief? {
        guard let ref = effect.member, let member = try self.member(id: ref.id) else { return nil }
        guard let ceiling = VPMap.mode(member.ceiling) else { throw DomainError(VPErrorCode.providerUnsupportedMode) }
        if effect.runtimeMode > ceiling || (ref.canDelegate && !member.canDelegate) {
            _ = try await processor.submit(.chat(.restrictMemberTurn(turn: effect.turnID, ceiling: ceiling,
                                                                   canDelegate: member.canDelegate)), origin: .system)
        }
        // Not a chat: the member is doing a task another member handed out (MA-52).
        guard let chat = try self.chat(id: effect.threadID.rawValue) else { return try await taskBrief(for: effect, member: member) }
        guard chat.memberIds.contains(ref.id) else { return nil }
        let everyone = Dictionary(try members().map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let roster = chat.memberIds.compactMap { everyone[$0] }
        let lead = everyone[chat.leadMemberID]
        let current = MemberRef(id: member.id, name: member.name, revision: Int(member.revision),
                                canDelegate: ref.canDelegate && member.canDelegate, exchangeDepth: ref.exchangeDepth)
        return MemberBrief.make(.init(
            member: current, duty: member.duty, handbook: member.handbook, kind: chat.kind == .group ? .group : .direct, chatTitle: chat.title,
            lead: lead?.name, peers: roster.filter { $0.id != member.id }.map { .init(name: $0.name, duty: $0.duty) },
            notes: Self.notes(try memoryText(memberID: member.id, projectID: Self.noteScope(of: chat)))
        ))
    }
}
