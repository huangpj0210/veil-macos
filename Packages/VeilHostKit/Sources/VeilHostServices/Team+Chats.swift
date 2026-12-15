import Foundation
import GRDB
import VeilEngine
import VeilProtocol

extension TeamService {
    // MARK: - Storage

    /// Chats, most recently changed first.
    func chats() throws -> [VPTeamChat] {
        try pool.read { db in
            try Data.fetchAll(db, sql: "SELECT data FROM team_chat ORDER BY updated_at_ms DESC")
                .map { try VPTeamChat(serializedBytes: $0) }
        }
    }

    func chat(id: String) throws -> VPTeamChat? {
        try pool.read { db in
            guard let bytes = try Data.fetchOne(db, sql: "SELECT data FROM team_chat WHERE id = ?", arguments: [id]) else { return nil }
            return try VPTeamChat(serializedBytes: bytes)
        }
    }

    func chat(threadID: ThreadID) throws -> VPTeamChat? {
        try chat(id: threadID.rawValue)
    }

    func directChat(memberID: String) throws -> VPTeamChat? {
        try pool.read { db in
            guard let bytes = try Data.fetchOne(db, sql: "SELECT data FROM team_chat WHERE kind = ? AND member_id = ?",
                                                arguments: [VPTeamChatKind.direct.rawValue, memberID]) else { return nil }
            return try VPTeamChat(serializedBytes: bytes)
        }
    }

    static func write(_ chat: VPTeamChat, into db: Database) throws {
        let data = try chat.serializedData()
        try db.execute(sql: """
            INSERT INTO team_chat (id, kind, member_id, updated_at_ms, data) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET kind = excluded.kind, member_id = excluded.member_id,
                updated_at_ms = excluded.updated_at_ms, data = excluded.data
            """, arguments: [chat.id, chat.kind.rawValue, chat.kind == .direct ? chat.memberID : "", chat.updatedAtMs, data])
    }

    func save(_ chat: VPTeamChat) throws {
        try pool.write { db in
            try Self.write(chat, into: db)
        }
    }

    /// Removes the chat record and its event rules; the thread itself is
    /// left to the engine. Tells whether there was a chat, and which rules went with it.
    func forget(threadID: ThreadID) throws -> (chat: Bool, rules: [String]) {
        try pool.write { db in
            let removed = try Self.deleteEventRules(chatID: threadID.rawValue, in: db)
            try db.execute(sql: "DELETE FROM team_chat WHERE id = ?", arguments: [threadID.rawValue])
            return (db.changesCount > 0, removed)
        }
    }

    /// Whether the thread of this chat follows `memberID`'s agent.
    func follows(_ memberID: String, in chat: VPTeamChat) -> Bool {
        chat.kind == .direct ? chat.memberID == memberID : chat.leadMemberID == memberID
    }

    private func chatThread(_ id: String) throws -> (chat: VPTeamChat, threadID: ThreadID)? {
        guard let chat = try chat(id: id), let threadID = ThreadID(validating: chat.id) else { return nil }
        return (chat, threadID)
    }

    private static func clipped(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= maxTitleLength ? trimmed : String(trimmed.prefix(maxTitleLength - 1)) + "…"
    }

    /// Members of a roster in the given order, without repeats; nil names the field at fault.
    private func roster(_ ids: [String]) throws -> [String] {
        var unique: [String] = []
        for id in ids where !unique.contains(id) { unique.append(id) }
        guard !unique.isEmpty, unique.count <= Self.maxMembersPerChat else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "member_ids"])
        }
        for id in unique where try member(id: id) == nil { throw DomainError(VPErrorCode.teamMemberNotFound, ["member": id]) }
        return unique
    }

    // MARK: - Chats

    /// Makes a chat, or continues the direct chat a member already has, and
    /// starts it with `initial` when there is one.
    func create(_ request: VPChatCreateRequest, initial: MessageInput?, receipt: AtomicHostReceipt<VPChatResponse>? = nil) async throws -> VPChatResponse {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        if request.kind == .direct {
            guard !request.memberID.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"]) }
            // Concurrent windows can arrive while the engine is creating the
            // thread. Share that work only, never another caller's message.
            let opening: VPChatResponse
            if let task = openingDirectChats[request.memberID] {
                opening = try await task.value
            } else {
                let task = Task { try await self.openDirect(memberID: request.memberID, title: request.title) }
                openingDirectChats[request.memberID] = task
                defer { openingDirectChats[request.memberID] = nil }
                opening = try await task.value
            }
            guard let threadID = ThreadID(validating: opening.threadID), let chat = try chat(id: opening.threadID) else {
                throw DomainError(VPErrorCode.teamChatNotFound, ["chat": opening.threadID])
            }
            let turn = try await deliver(initial, to: chat, threadID: threadID, memberID: request.memberID, cause: .init(.user))
            return VPChatResponse.with { $0.chat = chat; $0.threadID = chat.id; $0.turnID = turn?.rawValue ?? "" }
        }
        guard request.kind == .group, let projectID = ProjectID(validating: request.projectID) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": request.kind == .group ? "project_id" : "kind"])
        }
        guard let project = await processor.read({ $0.projects[projectID] }) else {
            throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
        }
        let members = try roster(request.memberIds)
        let lead = request.leadMemberID.isEmpty ? members[0] : request.leadMemberID
        guard members.contains(lead) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "lead_member_id"]) }
        let speaker = request.initialMemberID.isEmpty ? lead : request.initialMemberID
        guard members.contains(speaker) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "initial_member_id"]) }
        let chat = VPTeamChat.with {
            $0.kind = .group
            $0.projectID = projectID.rawValue
            $0.memberIds = members
            $0.leadMemberID = lead
            $0.title = Self.clipped(request.title).isEmpty ? Self.clipped(project.name) : Self.clipped(request.title)
        }
        return try await open(chat, projectID: projectID, speakerID: speaker, named: !request.initialMemberID.isEmpty, initial: initial, receipt: receipt)
    }

    private func openDirect(memberID: String, title: String) async throws -> VPChatResponse {
        guard let member = try member(id: memberID) else {
            throw DomainError(VPErrorCode.teamMemberNotFound, ["member": memberID])
        }
        if let existing = try directChat(memberID: memberID), let id = ThreadID(validating: existing.id),
           let thread = await processor.read({ $0.threads[id] }), thread.lifecycle != .archived {
            return VPChatResponse.with { $0.chat = existing; $0.threadID = existing.id }
        }
        let chat = VPTeamChat.with {
            $0.kind = .direct
            $0.memberID = memberID
            $0.memberIds = [memberID]
            $0.title = Self.clipped(title).isEmpty ? member.name : Self.clipped(title)
        }
        return try await open(chat, projectID: nil, speakerID: memberID, named: false, initial: nil)
    }

    /// Creates the thread of a chat. Only members ever speak in it: the
    /// thread has no mode of its own, so each member's ceiling is the cap.
    /// The chat is on record before the first message goes in: a member's
    /// turn reads the chat when it starts, and that can be moments later.
    private func open(_ chat: VPTeamChat, projectID: ProjectID?, speakerID: String, named: Bool, initial: MessageInput?, receipt: AtomicHostReceipt<VPChatResponse>? = nil) async throws -> VPChatResponse {
        guard let speaker = try self.member(id: speakerID) else { throw DomainError(VPErrorCode.teamMemberNotFound, ["member": speakerID]) }
        let role = try Self.assign(speaker, instances: await processor.read { $0.instances }, now: clock())
        var spec = NewThread(projectID: projectID, title: chat.title, workMode: .direct, workspaceMode: .main,
                             selection: role.selection, runtimeMode: .fullAccess)
        spec.chat = ChatBinding(kind: chat.kind == .group ? .group : .direct)
        if var message = initial {
            message.role = role
            message.cause = .init(named ? .mention : .lead)
            spec.initialMessage = message
        }
        let now = VPMap.millis(clock())
        let response: VPChatResponse = try await processor.submitAtomically(.createThread(spec), origin: .local) { db, result in
            guard case let .thread(id, turn) = result.result else { throw DomainError(VPErrorCode.hostInternal) }
            for memberID in chat.memberIds {
                guard let bytes = try Data.fetchOne(db, sql: "SELECT data FROM team_member WHERE id = ?", arguments: [memberID]) else {
                    throw DomainError(VPErrorCode.teamMemberNotFound, ["member": memberID])
                }
                if memberID == speakerID, try VPTeamMember(serializedBytes: bytes) != speaker {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"])
                }
            }
            var saved = chat
            saved.id = id.rawValue
            saved.createdAtMs = now
            saved.updatedAtMs = now
            try Self.write(saved, into: db)
            let response = VPChatResponse.with { $0.chat = saved; $0.threadID = saved.id; $0.turnID = turn?.rawValue ?? "" }
            try receipt?.write(response, in: db)
            return response
        }
        broadcast(updatedChat: [response.chat])
        return response
    }

    /// The first message of a chat, or one sent to a chat that already exists.
    private func deliver(_ initial: MessageInput?, to chat: VPTeamChat, threadID: ThreadID, memberID: String, cause: TurnCause) async throws -> TurnID? {
        guard var message = initial else { return nil }
        guard chat.memberIds.contains(memberID) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"]) }
        message.role = try await assignment(memberID: memberID)
        message.cause = cause
        let receipt = try await processor.submit(.sendMessage(threadID: threadID, message: message, delivery: .queue, route: nil), origin: .local)
        guard case let .sent(turnID, _, _) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return turnID
    }

    /// Who speaks for a message in a chat (MA-50): the member it names, the
    /// lead of a group when it names nobody, or nobody when it only adds to
    /// the turn that is running.
    func route(_ request: VPTurnSendRequest, thread: ThreadRecord) async throws -> (role: RoleAssignment?, cause: TurnCause?) {
        guard request.roleID.isEmpty, !request.hasRoute else { throw DomainError(VPErrorCode.invalidArgument, ["field": "role_id"]) }
        guard let chat = try chat(threadID: thread.id) else { throw DomainError(VPErrorCode.teamChatNotFound, ["chat": thread.id.rawValue]) }
        let named = !request.memberID.isEmpty
        let memberID = named ? request.memberID : (chat.kind == .direct ? chat.memberID : chat.leadMemberID)
        // A remark on the running turn reaches the member who is speaking; the engine finds them.
        if !named, request.delivery == .steer { return (nil, nil) }
        guard !memberID.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"]) }
        guard chat.memberIds.contains(memberID) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"]) }
        let cause = TurnCause(chat.kind == .direct ? .user : (named ? .mention : .lead))
        return (try await assignment(memberID: memberID), cause)
    }

    /// Replaces what can change in a chat. A group always carries its whole
    /// roster; a member left out of it leaves the chat (`leave`). Returns the
    /// chat and the timed-rule IDs removed inside the same transaction.
    func update(_ request: VPChatUpdateRequest) async throws -> (chat: VPTeamChat, removedTasks: [String]) {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard var chat = try chat(id: request.chatID) else { throw DomainError(VPErrorCode.teamChatNotFound, ["chat": request.chatID]) }
        var departed: [String] = []
        if chat.kind == .group {
            let members = try roster(request.memberIds)
            let lead = request.leadMemberID.isEmpty ? members[0] : request.leadMemberID
            guard members.contains(lead) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "lead_member_id"]) }
            departed = chat.memberIds.filter { !members.contains($0) }
            chat.memberIds = members
            chat.leadMemberID = lead
        }
        if !Self.clipped(request.title).isEmpty { chat.title = Self.clipped(request.title) }
        chat.muted = request.muted
        chat.updatedAtMs = VPMap.millis(clock())
        let (removedRules, removedTasks) = try await pool.write { [chat, departed] db -> ([String], [String]) in
            try Self.write(chat, into: db)
            var rules: [String] = []
            var tasks: [String] = []
            for memberID in departed {
                rules += try Self.deleteEventRules(chatID: chat.id, memberID: memberID, in: db)
                tasks += try ScheduledTaskService.deleteRules(memberID: memberID, threadID: chat.id, in: db)
            }
            return (rules, tasks)
        }
        broadcast(updatedChat: [chat], removedRuleIDs: removedRules)
        await followLead(of: chat)
        if !departed.isEmpty { await leave(chat, members: departed) }
        return (chat, removedTasks)
    }

    /// Members that left a group (MA-50): what they handed out reports to the
    /// lead, results already waiting for them go to the lead, the rest of what
    /// was queued for them is dropped, their idle sessions there close and
    /// their event rules for it go. Timed rules live with the schedules: the
    /// host removes those.
    func leave(_ chat: VPTeamChat, members departed: [String]) async {
        guard let threadID = ThreadID(validating: chat.id) else { return }
        let instances = await processor.read { $0.instances }
        var lead: RoleAssignment?
        if !chat.leadMemberID.isEmpty, let profile = try? member(id: chat.leadMemberID) {
            lead = try? Self.assign(profile, instances: instances, now: clock())
        }
        var removedRules: [String] = []
        for memberID in departed {
            let successor = lead?.member?.id == memberID ? nil : lead
            _ = try? await processor.submit(.chat(.memberLeft(chat: threadID, memberID: memberID, lead: successor)), origin: .system)
            removedRules += (try? removeEventRules(chatID: chat.id, memberID: memberID)) ?? []
        }
        broadcast(removedRuleIDs: removedRules)
    }

    /// The thread of a chat shows the agent of the member who answers by default.
    private func followLead(of chat: VPTeamChat) async {
        guard let threadID = ThreadID(validating: chat.id), !chat.leadMemberID.isEmpty,
              let lead = try? self.member(id: chat.leadMemberID), let selection = try? VPMap.selection(lead.selection) else { return }
        _ = try? await processor.submit(.setSelection(threadID: threadID, selection: selection, runtimeMode: nil, workMode: nil), origin: .system)
    }

    /// "Start fresh" (MA-51): every member starts a new conversation.
    func reset(_ request: VPChatResetRequest) async throws {
        guard let found = try chatThread(request.chatID) else { throw DomainError(VPErrorCode.teamChatNotFound, ["chat": request.chatID]) }
        _ = try await processor.submit(.chat(.reset(found.threadID)), origin: .local)
    }

    /// Archives the thread and forgets the chat. What was said stays in the archive.
    func delete(_ request: VPChatDeleteRequest, receipt: AtomicHostReceipt<Void>? = nil) async throws -> [String] {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        let chatID = request.chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatID.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "chat_id"]) }
        guard let found = try chatThread(chatID) else { throw DomainError(VPErrorCode.teamChatNotFound, ["chat": chatID]) }
        guard await processor.read({ $0.threads[found.threadID] != nil }) else {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": found.chat.id])
        }
        let archive = Command.setLifecycle(threadID: found.threadID, lifecycle: .archived, pinned: nil)
        let (removedChat, removedRules, removedTasks) = try await processor.submitAtomically(archive, origin: .local) { db, _ in
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM team_chat WHERE id = ?", arguments: [found.chat.id]) != nil else {
                throw DomainError(VPErrorCode.teamChatNotFound, ["chat": found.chat.id])
            }
            let rules = try Self.deleteEventRules(chatID: found.chat.id, in: db)
            let tasks = try ScheduledTaskService.deleteChatRules(threadID: found.chat.id, in: db)
            try db.execute(sql: "DELETE FROM team_chat WHERE id = ?", arguments: [found.chat.id])
            let chatRemoved = db.changesCount > 0
            try receipt?.write((), in: db)
            return (chatRemoved, rules, tasks)
        }
        if removedChat || !removedRules.isEmpty {
            broadcast(removedChatIDs: removedChat ? [found.chat.id] : [], removedRuleIDs: removedRules)
        }
        return removedTasks
    }

    /// Removes a member from the team and from every chat. Its direct chat is
    /// archived; a group that loses its lead takes the first member left.
    func delete(_ request: VPMemberDeleteRequest, receipt: AtomicHostReceipt<Void>? = nil) async throws -> [String] {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        let memberID = request.memberID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !memberID.isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"])
        }
        guard let member = try self.member(id: memberID) else {
            throw DomainError(VPErrorCode.teamMemberNotFound, ["member": memberID])
        }
        let updatedMs = VPMap.millis(clock())
        let direct = try directChat(memberID: memberID).flatMap { ThreadID(validating: $0.id) }
        typealias Removal = ([VPTeamChat], [ThreadID], [String], [String])
        let remove: @Sendable (Database) throws -> Removal = { db in
            guard try Data.fetchOne(db, sql: "SELECT data FROM team_member WHERE id = ?", arguments: [member.id]) != nil else {
                throw DomainError(VPErrorCode.teamMemberNotFound, ["member": member.id])
            }
            var rules = try Self.deleteEventRules(memberID: member.id, in: db)
            var tasks = try ScheduledTaskService.deleteRules(memberID: member.id, in: db)
            let allChats = try Data.fetchAll(db, sql: "SELECT data FROM team_chat ORDER BY updated_at_ms DESC")
                .map { try VPTeamChat(serializedBytes: $0) }
            var updated: [VPTeamChat] = []
            var archived: [ThreadID] = []
            for var chat in allChats where chat.memberIds.contains(member.id) {
                guard let threadID = ThreadID(validating: chat.id) else { continue }
                if chat.kind == .direct {
                    rules += try Self.deleteEventRules(chatID: chat.id, in: db)
                    tasks += try ScheduledTaskService.deleteChatRules(threadID: chat.id, in: db)
                    try db.execute(sql: "DELETE FROM team_chat WHERE id = ?", arguments: [chat.id])
                    archived.append(threadID)
                    continue
                }
                chat.memberIds.removeAll { $0 == member.id }
                if chat.leadMemberID == member.id { chat.leadMemberID = chat.memberIds.first ?? "" }
                chat.updatedAtMs = updatedMs
                try Self.write(chat, into: db)
                updated.append(chat)
            }
            // The member's notes go with it (MA-54).
            _ = try db.execute(sql: "DELETE FROM team_memory WHERE member_id = ?", arguments: [member.id])
            _ = try db.execute(sql: "DELETE FROM team_member WHERE id = ?", arguments: [member.id])
            try receipt?.write((), in: db)
            // Roll back if the direct chat changed while awaiting the processor.
            guard archived == (direct.map { [$0] } ?? []) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"])
            }
            return (updated, archived, rules, tasks)
        }
        let result: Removal
        if let direct {
            let archive = Command.setLifecycle(threadID: direct, lifecycle: .archived, pinned: nil)
            result = try await processor.submitAtomically(archive, origin: .system) { db, _ in try remove(db) }
        } else {
            result = try await pool.write(remove)
        }
        let (updated, archived, removedRules, removedTasks) = result
        // What the member handed out still runs. Its results go to the lead of each chat.
        for chat in updated {
            await followLead(of: chat)
            await leave(chat, members: [member.id])
        }
        broadcast(removed: [member.id], updatedChat: updated, removedChatIDs: archived.map(\.rawValue), removedRuleIDs: removedRules)
        return removedTasks
    }
}
