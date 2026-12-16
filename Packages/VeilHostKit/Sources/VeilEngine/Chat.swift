import Foundation
import VeilProtocol

/// MA-50. A thread that is a team conversation: a group several members
/// share, or a direct chat with one. Members, their handbooks and a chat's
/// roster live in the host's team store. The engine only knows which member a
/// turn belongs to.
public struct ChatBinding: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case group, direct }

    public var kind: Kind
    /// "Start fresh" (MA-51): members see nothing at or before these ordinals.
    public var resetOrdinal: UInt64?
    public var resetTurnOrdinal: UInt32?

    public init(kind: Kind) { self.kind = kind }
}

/// The member a role assignment speaks for. The handbook, the roster and the
/// member's notes stay in the team store: the host reads them when the turn
/// starts, so a turn record carries only this reference.
public struct MemberRef: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    /// Changes with the member's standing instructions. A session belongs to one revision.
    public var revision: Int
    public var canDelegate: Bool
    /// Set on a turn answering another member's question (MA-53): such a turn
    /// can neither delegate nor ask further.
    public var exchangeDepth: Int?

    public init(id: String, name: String, revision: Int, canDelegate: Bool, exchangeDepth: Int? = nil) {
        self.id = id
        self.name = name
        self.revision = revision
        self.canDelegate = canDelegate
        self.exchangeDepth = exchangeDepth
    }

    /// Delegating and asking are for a member's own turns, not for an answer it owes another member.
    public var actsForItself: Bool { (exchangeDepth ?? 0) == 0 }
}

/// Why a member's turn started, for the timeline (MA-56). Never used for authorization.
public struct TurnCause: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// The user wrote in a direct chat.
        case user
        /// The user named nobody, so the group's lead answers.
        case lead
        /// The user named this member.
        case mention
        /// A task this member delegated ended. `source` is its thread.
        case delegationReturn
        /// A rule fired. `source` is the rule.
        case rule
        /// Another member asked. `source` is that member.
        case memberQuestion
    }

    public var kind: Kind
    public var source: String?

    public init(_ kind: Kind, source: String? = nil) {
        self.kind = kind
        self.source = source
    }
}

public enum ChatCommand: Sendable, Equatable {
    /// Closes every session of the chat. Members start over from here; the
    /// timeline, tasks, notes and rules stay.
    case reset(ThreadID)
    /// Tasks `memberID` delegated from this chat report to `role` from now
    /// on: its own refreshed assignment, or the lead's once it has left.
    case rebindReturns(chat: ThreadID, memberID: String, role: RoleAssignment?)
    /// The member's permissions may have been reduced since dispatch.
    case restrictMemberTurn(turn: TurnID, ceiling: RuntimeMode, canDelegate: Bool)
    /// A member asked another one in this chat (MA-53). The timeline shows
    /// the exchange as one line that opens the answer.
    case exchange(chat: ThreadID, source: TurnID, question: ThreadID, member: String)
    /// A member wrote to its notes in this chat (MA-54). The timeline shows
    /// one line for it, which the user can undo.
    case note(chat: ThreadID, source: TurnID, text: String, revision: Int64)
    /// A member proposed a rule for this chat (MA-56). It is a card in the
    /// timeline until the user confirms it; nothing runs before that.
    case proposal(chat: ThreadID, source: TurnID, fields: [String: String])
    /// The chat's rules were paused because nobody was reading them (MA-56).
    case rulesPaused(chat: ThreadID, count: Int)
    /// The user answered a rule a member proposed (MA-56): "confirmed", with
    /// the rule it made, or "dismissed". The card keeps the answer.
    case proposalAnswer(chat: ThreadID, item: ItemID, status: String, rule: String)
    /// A member left this chat (MA-50): what it handed out reports to `lead`
    /// from now on, results already waiting for it go to `lead`, the rest of
    /// what was queued for it is dropped, and its idle sessions here close.
    case memberLeft(chat: ThreadID, memberID: String, lead: RoleAssignment?)
    /// A member's session went out with this team state (MA-50), as
    /// `MemberBrief.digest`: only a later change is told again.
    case briefHeard(session: SessionID, digest: String)
    /// The member who asked stopped waiting for this answer (MA-54): once it
    /// is in, it goes back to `asker` as a turn of its own.
    case answerLater(question: ThreadID, asker: RoleAssignment)
}

extension ThreadRecord {
    /// The last turn a session of this thread need not be told about.
    func seenTurns(_ session: SessionRecord?) -> UInt32 {
        max(session?.lastSyncedTurnOrdinal ?? 0, chat?.resetTurnOrdinal ?? 0)
    }

    func seenItems(_ session: SessionRecord) -> UInt64 {
        max(session.lastSyncedOrdinal, chat?.resetOrdinal ?? 0)
    }
}

extension StartTurnEffect {
    /// Slash commands and compaction must reach the provider unprefixed, so
    /// the host adds no background of its own ahead of them.
    public var acceptsBackground: Bool {
        !compaction && !DecisionContext.isSlashCommand(input.first { $0.handoffFrom == nil }?.text ?? "")
    }
}

extension InstanceRecord {
    /// Member ceilings never use an adapter's fallback to a more permissive mode.
    public func supportedMode(atMost ceiling: RuntimeMode) -> RuntimeMode? {
        RuntimeMode.allCases.last { $0 <= ceiling && capabilities.permissionModes.contains($0) }
    }
}

extension DecisionContext {
    mutating func handle(_ command: ChatCommand) throws {
        guard envelope.origin == .local || envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
        switch command {
        case let .reset(threadID):
            try resetChat(threadID)
        case let .restrictMemberTurn(id, ceiling, canDelegate):
            // A queued message or an automatic continuation can hold an old
            // assignment. The host checks the profile while briefing it, before
            // the CLI starts. Approvals must see the same cap as the CLI.
            guard envelope.origin == .system, var turn = state.turns[id], turn.status == .starting,
                  var role = turn.role, let member = role.member, let instance = state.instances[turn.selection.instance],
                  let sessionID = turn.sessionID, var session = state.sessions[sessionID],
                  var thread = state.threads[turn.threadID], thread.activeTurnID == id else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
            let limit = min(role.ceiling, ceiling, thread.runtimeMode)
            guard let mode = instance.supportedMode(atMost: limit) else {
                throw DomainError(VPErrorCode.providerUnsupportedMode, ["driver": instance.driver, "mode": limit.rawValue])
            }
            role.ceiling = mode
            role.member?.canDelegate = member.canDelegate && canDelegate
            turn.role = role
            session.roleBinding = role
            put(turn)
            put(session)
            if thread.delegation != nil {
                thread.delegation?.role = role
                put(thread, bump: false)
            }
        case let .rebindReturns(chat, memberID, role):
            guard try thread(chat).chat != nil, role == nil || role?.member != nil else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
            }
            rebindReturns(in: chat, from: memberID, to: role)
        case let .exchange(chat, source, question, member):
            let thread = try self.thread(chat)
            guard thread.chat != nil, let turn = state.turns[source], turn.threadID == chat, turn.role?.member != nil,
                  let asked = state.threads[question], asked.delegation?.parent == chat,
                  asked.delegation?.question == true, !member.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
            }
            var item = newItem(thread: chat, turn: source, kind: .notice, status: .completed)
            item.notice = NoticeRecord(code: "member.exchange", args: ["thread": question.rawValue, "member": member])
            put(item)
        case let .note(chat, source, text, revision):
            let thread = try self.thread(chat)
            guard thread.chat != nil, let turn = state.turns[source], turn.threadID == chat,
                  let member = turn.role?.member?.name, !text.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
            }
            var item = newItem(thread: chat, turn: source, kind: .notice, status: .completed)
            item.notice = NoticeRecord(code: "memory.updated", args: ["member": member, "text": String(text.prefix(160)), "revision": String(revision)])
            put(item)
        case let .proposal(chat, source, fields):
            let thread = try self.thread(chat)
            guard thread.chat != nil, let turn = state.turns[source], turn.threadID == chat, turn.role?.member != nil,
                  fields["name"]?.isEmpty == false, fields["instructions"]?.isEmpty == false else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
            }
            var item = newItem(thread: chat, turn: source, kind: .notice, status: .completed)
            item.notice = NoticeRecord(code: "rule.proposed", args: fields.filter { !$0.value.isEmpty })
            put(item)
        case let .rulesPaused(chat, count):
            let thread = try self.thread(chat)
            guard thread.chat != nil, count > 0 else { throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"]) }
            var item = newItem(thread: chat, turn: nil, kind: .notice, status: .completed)
            item.notice = NoticeRecord(code: "rules.paused", args: ["count": String(count)])
            put(item)
        case let .memberLeft(chat, memberID, lead):
            try memberLeft(chat, memberID: memberID, lead: lead)
        case let .briefHeard(sessionID, digest):
            try briefHeard(sessionID, digest: digest)
        case let .answerLater(question, asker):
            try answerLater(question, asker: asker)
        case let .proposalAnswer(chat, itemID, status, rule):
            let thread = try self.thread(chat)
            guard thread.lifecycle != .archived else { throw DomainError(VPErrorCode.threadArchived, ["thread": chat.rawValue]) }
            guard status == "confirmed" || status == "dismissed" else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "status"])
            }
            guard var item = state.items[itemID] else {
                throw DomainError(VPErrorCode.itemNotFound, ["item": itemID.rawValue])
            }
            guard item.threadID == chat, item.notice?.code == "rule.proposed" else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "item_id"])
            }
            guard item.notice?.args["status"] == nil else {
                throw DomainError(VPErrorCode.requestAlreadyResolved, ["item": itemID.rawValue])
            }
            item.notice?.args["status"] = status
            item.notice?.args["rule"] = rule
            put(item)
        }
    }

    /// Chat threads are created by the team service for a local client, and
    /// are never a child, a fork or an import of another thread.
    func chatBinding(for spec: NewThread) throws -> ChatBinding? {
        guard let chat = spec.chat else { return nil }
        guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
        guard spec.delegation == nil, spec.sideChatParent == nil, spec.forkedFromThreadID == nil,
              spec.importedHistory.isEmpty, spec.workMode == .direct, spec.initialRoute == nil,
              chat.resetOrdinal == nil, chat.resetTurnOrdinal == nil else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "chat"])
        }
        return chat
    }

    /// Every turn of a team chat belongs to a member. A message nobody routed
    /// (a wait, a handback, a resume) goes to the member who spoke last.
    /// Outside a chat this is the message's own role, unchanged.
    func speaker(in thread: ThreadRecord, for message: MessageInput, route: ModelSelection?) throws -> RoleAssignment? {
        guard thread.chat != nil else { return message.role }
        guard route == nil else { throw DomainError(VPErrorCode.invalidArgument, ["field": "route"]) }
        if let role = message.role {
            guard role.member != nil else { throw DomainError(VPErrorCode.invalidArgument, ["field": "role_id"]) }
            return role
        }
        guard let last = lastSpeaker(in: thread) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"]) }
        return last
    }

    func lastSpeaker(in thread: ThreadRecord) -> RoleAssignment? {
        guard thread.chat != nil else { return nil }
        let recent = thread.queuedTurnIDs.reversed() + [thread.activeTurnID, thread.lastTurnID].compactMap { $0 }
        return recent.lazy.compactMap { state.turns[$0]?.role }.first { $0.member != nil }
    }

    /// A member keeps its session across fallbacks, permission changes and a
    /// changed roster. Only new standing instructions start another.
    static func owns(_ session: SessionRecord, _ member: MemberRef) -> Bool {
        session.memberID == member.id && session.memberRevision == member.revision
    }

    /// Sessions opened with the member's earlier instructions are never picked
    /// again. Its sessions on other instances stay: it returns to them after a
    /// fallback. A turn queued before the change must not retire newer ones.
    mutating func retireSessions(before member: MemberRef, in threadID: ThreadID) {
        let stale = state.sessions.values.filter {
            $0.threadID == threadID && $0.memberID == member.id && ($0.memberRevision ?? 0) < member.revision && $0.status != .closed
        }
        for session in stale.sorted(by: { $0.id < $1.id }) {
            if state.liveSessions.contains(session.id) { enqueue(.closeSession(sessionID: session.id), lane: threadID) }
            forgetLostSession(session)
        }
    }

    /// Members bring their own model and permission mode, and a chat is
    /// neither orchestrated nor the source of a pipeline.
    func requireOrdinaryThread(_ thread: ThreadRecord) throws {
        guard thread.chat == nil else { throw DomainError(VPErrorCode.notAuthorized) }
    }

    /// A chat has no session of its own to measure (THR-14): show the one of
    /// the member who spoke last.
    static func chatContext(_ thread: ThreadRecord, in state: EngineState) -> SessionContext? {
        guard thread.chat != nil, let turn = (thread.activeTurnID ?? thread.lastTurnID).flatMap({ state.turns[$0] }),
              let session = turn.sessionID.flatMap({ state.sessions[$0] }), session.status != .closed else { return nil }
        return session.context
    }

    /// A member's delegated tasks are capped by its own ceiling (MA-52, ENG-17).
    func delegationCap(of turn: TurnRecord, in parent: ThreadRecord) -> RuntimeMode {
        min(parent.runtimeMode, parent.delegation?.role.ceiling ?? ((parent.chat != nil || parent.taskID != nil) ? turn.role?.ceiling : nil) ?? .fullAccess)
    }

    private mutating func resetChat(_ threadID: ThreadID) throws {
        var thread = try thread(threadID)
        guard var chat = thread.chat else { throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"]) }
        guard thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }
        for session in state.sessions.values.filter({ $0.threadID == threadID && $0.status != .closed }).sorted(by: { $0.id < $1.id }) {
            if state.liveSessions.contains(session.id) { enqueue(.closeSession(sessionID: session.id), lane: threadID) }
            forgetLostSession(session)
        }
        var marker = newItem(thread: threadID, turn: nil, kind: .notice, status: .completed)
        marker.notice = NoticeRecord(code: "chat.reset")
        put(marker)
        thread = state.threads[threadID]!
        chat.resetOrdinal = marker.ordinal
        chat.resetTurnOrdinal = thread.nextTurnOrdinal - 1
        thread.chat = chat
        put(thread)
    }
}
