import Foundation
import VeilProtocol

/// Client-side rules for members and chats (MA-50 … MA-59), shared by every
/// client: pure functions over the team snapshot and the thread summaries.
/// Presentation lives in the apps.
public enum TeamPlan {
    /// The host can publish the new member before the create call returns its ID.
    /// Do not validate the frozen form against its own successful write.
    public static func memberNameTaken(_ name: String, editing id: String, members: [VPTeamMember], submitting: Bool) -> Bool {
        guard !submitting else { return false }
        let key = VPTeamMember.nameKey(name)
        return members.contains { $0.id != id && VPTeamMember.nameKey($0.name) == key }
    }

    public static func groupRecipient(message: String, members: [VPTeamMember], leadID: String) -> VPTeamMember? {
        mentioned(in: message, among: members) ?? members.first { $0.id == leadID }
    }

    /// A thread that is a team conversation. It is shown on the chats page and
    /// kept out of the thread sidebar and the board; notifications still count it.
    public static func isChat(_ thread: VPThreadSummary) -> Bool {
        thread.chatKind != .unspecified
    }

    /// The threads of the thread sidebar and the board.
    public static func ordinary(_ threads: [VPThreadSummary]) -> [VPThreadSummary] {
        threads.filter { !isChat($0) }
    }

    /// A removed or reparented task must not displace another chat's inspector.
    public static func visibleTask(_ id: String?, chatID: String, threads: [String: VPThreadSummary],
                                   tasks: [String: VPTaskSummary] = [:]) -> String? {
        guard let id, let thread = threads[id] else { return nil }
        if thread.parentThreadID == chatID, taskColumn(of: thread) != nil {
            return id
        }
        if !thread.taskID.isEmpty, let task = tasks[thread.taskID], matchesChat(task, chatID: chatID),
           !task.archived, task.stage != .cancelled {
            return id
        }
        return nil
    }

    public enum Presence: Sendable, Equatable {
        /// Nothing is running.
        case idle
        /// A member is answering.
        case working
        /// A member is waiting for the user.
        case needsYou
    }

    /// What a chat is doing, from the thread it is.
    public static func presence(of thread: VPThreadSummary) -> Presence {
        switch thread.status {
        case .queued, .preparing, .starting, .running:
            return thread.pendingRequests > 0 ? .needsYou : .working
        case .waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback:
            return .needsYou
        default:
            return thread.pendingRequests > 0 ? .needsYou : .idle
        }
    }

    /// What a member is doing across every chat it is in; its own turn counts,
    /// not the chat's.
    public static func presence(ofMember memberID: String, threads: [VPThreadSummary]) -> Presence {
        var result = Presence.idle
        for thread in threads where thread.memberID == memberID {
            switch presence(of: thread) {
            case .needsYou: return .needsYou
            case .working: result = .working
            case .idle: break
            }
        }
        return result
    }

    /// Active members across chats and delegated tasks. A roster can resolve
    /// every row from one pass over the shell summaries. Absent members are idle.
    public static func activeMemberPresence(in threads: some Sequence<VPThreadSummary>) -> [String: Presence] {
        var result: [String: Presence] = [:]
        for thread in threads where !thread.memberID.isEmpty {
            let state = presence(of: thread)
            if state == .needsYou || (state == .working && result[thread.memberID] == nil) {
                result[thread.memberID] = state
            }
        }
        return result
    }

    /// Who answers a message that names nobody: the lead of a group, or the
    /// member of a direct chat. Nil for a group without a lead.
    public static func addressee(of chat: VPTeamChat) -> String? {
        let id = chat.kind == .direct ? chat.memberID : chat.leadMemberID
        return id.isEmpty ? nil : id
    }

    /// The members a message in this chat can name, in roster order. A direct
    /// chat has nobody to name.
    public static func mentionable(in chat: VPTeamChat, model: TeamModel) -> [VPTeamMember] {
        chat.kind == .group ? chat.memberIds.compactMap { model.member(id: $0) } : []
    }

    /// Where an `@` mention can begin. ASCII word characters and symbols
    /// used in email addresses do not start a mention.
    public static func isMentionBoundary(_ character: Character) -> Bool {
        if character.isWhitespace { return true }
        if character.isASCII { return ".,;:()[]<>".contains(character) }
        return character.isPunctuation
    }

    /// The first member named with `@` in a message, written as a whole word
    /// after a boundary or at the start: "@Fox" matches, "@Foxy" does not name Fox.
    public static func mentioned(in message: String, among members: [VPTeamMember]) -> VPTeamMember? {
        let text = replyParts(message).body
        var found: (position: String.Index, member: VPTeamMember)?
        for member in members where !member.name.isEmpty {
            var cursor = text.startIndex
            while let range = text.range(of: "@" + member.name, range: cursor..<text.endIndex) {
                cursor = range.upperBound
                let standalone = range.lowerBound == text.startIndex || isMentionBoundary(text[text.index(before: range.lowerBound)])
                let ends = range.upperBound == text.endIndex || !(text[range.upperBound].isLetter || text[range.upperBound].isNumber || text[range.upperBound] == "_")
                if standalone, ends, found.map({ range.lowerBound < $0.position }) ?? true {
                    found = (range.lowerBound, member)
                }
            }
        }
        return found?.member
    }

    /// Whether a member answered since the user last looked at the chat. A
    /// turn still running is not news yet: it becomes news when it ends.
    /// A group responder or fallback may use a different account from the
    /// thread default. Only route a login to one unambiguous recovery target.
    public static func setupTarget(_ error: VPVeilError) -> String? {
        let ids = Set(error.recovery.compactMap { action -> String? in
            if case let .runSetup(setup) = action.kind { return setup.instanceID }
            return nil
        })
        guard ids.count == 1, let id = ids.first, !id.isEmpty else { return nil }
        return id
    }

    public static func seenCompletion(_ thread: VPThreadSummary, atBottom: Bool, focused: Bool, live: Bool) -> Int64? {
        guard live, focused, atBottom, isChat(thread), thread.turnCompletedAtMs > 0,
              presence(of: thread) != .working else { return nil }
        return thread.turnCompletedAtMs
    }

    public static func hasUnread(_ thread: VPThreadSummary, lastSeenAtMs: Int64) -> Bool {
        thread.turnCompletedAtMs > lastSeenAtMs
    }

    public struct ChatRow: Sendable, Equatable, Identifiable {
        public var chat: VPTeamChat
        public var thread: VPThreadSummary?
        public var presence: Presence
        public var unread: Bool
        public var taskActivity: TaskActivity = .init()

        public var id: String { chat.id }
        /// Pinned chats first, then the most recent conversation.
        public var pinned: Bool { thread?.pinned ?? false }
        public var activityMs: Int64 { thread?.updatedAtMs ?? chat.updatedAtMs }
    }

    public static func chatRows(_ chats: [VPTeamChat], threads: [String: VPThreadSummary], lastSeenAtMs: (String) -> Int64) -> [ChatRow] {
        let activity = taskActivityByChat(in: threads.values)
        return chats.map { chat in
            let thread = threads[chat.id]
            return ChatRow(chat: chat, thread: thread, presence: thread.map(presence(of:)) ?? .idle,
                           unread: thread.map { hasUnread($0, lastSeenAtMs: lastSeenAtMs($0.id)) } ?? false,
                           taskActivity: activity[chat.id] ?? .init())
        }.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            return (lhs.activityMs, lhs.id) > (rhs.activityMs, rhs.id)
        }
    }

    public struct MemberRow: Sendable, Equatable, Identifiable {
        public var member: VPTeamMember
        public var presence: Presence
        /// The member's conversation with the user has news.
        public var unread: Bool
        public var directChatID: String?

        public var id: String { member.id }

        public func isSelected(chatID: String?) -> Bool {
            chatID != nil && chatID == directChatID
        }
    }

    /// Members in the order the user put them.
    public static func memberRows(_ members: [VPTeamMember], model: TeamModel, threads: [String: VPThreadSummary],
                                  lastSeenAtMs: (String) -> Int64) -> [MemberRow] {
        guard !members.isEmpty else { return [] }
        let presence = activeMemberPresence(in: threads.values)
        let directs = model.directChatsByMemberID
        return members.map { member in
            let direct = directs[member.id]
            return MemberRow(member: member, presence: presence[member.id] ?? .idle,
                             unread: direct.flatMap { threads[$0.id] }.map { hasUnread($0, lastSeenAtMs: lastSeenAtMs($0.id)) } ?? false,
                             directChatID: direct?.id)
        }
    }
}

extension TeamPlan {
    /// How a delegated role ID prefixes a team member ID (MA-50, MA-53).
    private static let memberRolePrefix = "member:"

    /// Display classification of a delegated role ID without exposing the
    /// internal `member:<id>` routing prefix.
    public enum RoleDisplay: Sendable, Equatable {
        /// An ordinary orchestration role ID, kept unchanged.
        case role(String)
        /// A known team member's cleaned display name.
        case member(String)
        /// A team member absent from a loaded team snapshot.
        case formerMember
        /// A team member before the snapshot loads or with an unavailable name.
        case fallbackMember
    }

    /// Resolves a thread or usage row's `roleID` for display using the current
    /// team snapshot. Internal `member:` prefixes are never returned as-is.
    public static func roleDisplay(for roleID: String, memberID: String = "", in team: TeamModel) -> RoleDisplay? {
        guard !roleID.isEmpty else { return nil }
        guard roleID.hasPrefix(memberRolePrefix) else { return .role(roleID) }
        let suffix = roleID.dropFirst(memberRolePrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedID = suffix.isEmpty ? memberID.trimmingCharacters(in: .whitespacesAndNewlines) : suffix
        if !resolvedID.isEmpty, let member = team.member(id: resolvedID) {
            let name = VPTeamMember.cleanName(member.name)
            return name.isEmpty ? .fallbackMember : .member(name)
        }
        return team.hasSnapshot && !resolvedID.isEmpty ? .formerMember : .fallbackMember
    }

    public static func roleDisplay(for thread: VPThreadSummary, in team: TeamModel) -> RoleDisplay? {
        roleDisplay(for: thread.roleID, memberID: thread.memberID, in: team)
    }

    /// MA-53. Completed tasks include deliveries with file changes.
    public enum TaskGroup: CaseIterable, Sendable, Equatable {
        case needsYou
        case inProgress
        case done
    }

    /// Task progress is independent of the speaker. A lead can finish
    /// answering while several workers continue in the background.
    public struct TaskActivity: Sendable, Equatable {
        public private(set) var attention = 0
        public private(set) var active = 0

        fileprivate mutating func record(_ group: TaskGroup) {
            switch group {
            case .needsYou: attention += 1
            case .inProgress: active += 1
            case .done: break
            }
        }
    }

    public static func taskActivityByChat(in threads: some Sequence<VPThreadSummary>) -> [String: TaskActivity] {
        var activity: [String: TaskActivity] = [:]
        for thread in threads where !thread.parentThreadID.isEmpty && !thread.isQuestion {
            guard let group = taskColumn(of: thread), group != .done else { continue }
            activity[thread.parentThreadID, default: .init()].record(group)
        }
        return activity
    }

    /// The tasks members handed out in a chat, by column and most recent
    /// first. Tasks put off or archived are left out.
    public static func tasks(in chatID: String, threads: [VPThreadSummary]) -> [TaskGroup: [VPThreadSummary]] {
        var groups: [TaskGroup: [VPThreadSummary]] = [:]
        // An answer to a member's question (MA-53) is not a task.
        for thread in threads where thread.parentThreadID == chatID && !thread.isQuestion {
            if let group = taskColumn(of: thread) { groups[group, default: []].append(thread) }
        }
        for group in Array(groups.keys) {
            groups[group]?.sort { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
        }
        return groups
    }

    /// Where a task is. Unlike a thread on the board, a task is done when its
    /// turn has ended: nothing more happens in it unless a member looks.
    public static func taskColumn(of thread: VPThreadSummary) -> TaskGroup? {
        switch thread.lifecycle {
        case .later, .archived: return nil
        default: break
        }
        if thread.pendingRequests > 0 { return .needsYou }
        switch thread.status {
        case .queued, .preparing, .starting, .running: return .inProgress
        case .waitingApproval, .waitingAnswer, .waitingGate, .failed, .limited, .cannotRun, .interrupted, .waitingHandback:
            return .needsYou
        default: return .done
        }
    }
}

extension TeamPlan {
    /// MA-55. An undone revision stays undone across later writes. A compact
    /// page proves only the interval between the head and its undo target.
    public enum NoteState: Hashable, Sendable {
        case current, earlier, undone, unknown
    }

    public static func noteState(_ id: Int64, in memory: VPMemory) -> NoteState {
        guard id > 0, memory.latestWriteID >= id else { return .unknown }
        if id == memory.revisionID { return .current }
        if id > memory.revisionID { return .undone }
        if memory.earlier.contains(where: { $0.id == id }) { return .earlier }
        if !memory.moreEarlier || (memory.earlier.last?.id ?? Int64.max) < id { return .undone }
        return .unknown
    }

    /// Where the members of a chat keep their notes (MA-54): a group's
    /// project, or nowhere in particular for a direct chat.
    public static func memoryScope(of chat: VPTeamChat) -> String { chat.kind == .group ? chat.projectID : "" }

    /// The schedule a proposed rule stands for (MA-56): `at` is a local time
    /// of day and `every` is "day", or "week" with a comma-separated list of
    /// ISO weekdays. The host reads the same fields when the user confirms.
    public static func rule(fromProposal fields: [String: String]) -> VPScheduleRule? {
        guard let clock = clock(fields["at"] ?? "") else { return nil }
        var rule = VPScheduleRule()
        switch fields["every"] {
        case "day":
            rule.frequency = .daily
        case "week":
            let days = Set((fields["weekdays"] ?? "").split(separator: ",").compactMap { UInt32($0) }.filter { (1...7).contains($0) })
            guard !days.isEmpty else { return nil }
            rule.frequency = .weekly
            rule.weekdays = days.sorted()
        default:
            return nil
        }
        rule.hour = UInt32(clock.hour)
        rule.minute = UInt32(clock.minute)
        return rule
    }

    public static let memberModes: [VPRuntimeMode] = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
    /// MA-50. New members can use native review. Never default to unrestricted access.
    public static let presetCeiling = VPRuntimeMode.auto

    /// Match the host's ceiling rule. A provider's ordinary mode fallback
    /// may require more access than the user granted to this member.
    public static func effectiveCeiling(_ ceiling: VPRuntimeMode, for provider: VPProviderInstance) -> VPRuntimeMode? {
        guard let top = memberModes.firstIndex(of: ceiling) else { return nil }
        return memberModes[...top].last { provider.capabilities.permissionModes.contains($0) }
    }

    /// Assign every preset from the best supported tier. The manual picker
    /// still lists other agents. Never infer Auto from a full-access fallback.
    public static func teamAgents(_ providers: [VPProviderInstance]) -> [VPProviderInstance] {
        let eligible = ModelCatalog.ordered(providers.filter {
            $0.isReady && !$0.isSynthetic && [.http, .stdio].contains($0.capabilities.mcp)
        })
        for mode in memberModes.reversed() where mode != .fullAccess {
            let matches = eligible.filter { effectiveCeiling(presetCeiling, for: $0) == mode }
            if !matches.isEmpty { return matches }
        }
        return []
    }

    /// How a team chat is named in a notification (MA-50): by the member whose
    /// turn it is, and for a group also the group. Nil for an ordinary thread.
    public struct ChatTitle: Sendable, Equatable {
        public var member: String
        /// Nil in a direct chat.
        public var group: String?
    }

    public static func chatTitle(_ thread: VPThreadSummary, member: String, group: String?) -> ChatTitle? {
        switch thread.chatKind {
        case .group: ChatTitle(member: member, group: group)
        case .direct: ChatTitle(member: member, group: nil)
        default: nil
        }
    }

    /// MA-31/58. The last speaker in a chat can be different from the member
    /// whose task is asking for approval. Match the selected request by ID.
    public static func requestingTaskMember(_ request: VPRuntimeRequest, in chatID: String,
                                            threads: [String: VPThreadSummary]) -> String? {
        guard request.presentThreadID == chatID, request.threadID != chatID,
              let task = threads[request.threadID], task.parentThreadID == chatID,
              !task.memberID.isEmpty else { return nil }
        return task.memberID
    }

    /// How long the chat was quiet before a turn began (MA-50), for the turns
    /// that began long after the one before ended. Keyed by the row that leads
    /// the turn, with the silence before it in milliseconds.
    public static func timeGaps(leadRows: [String: String], startedAt: [String: Int64], endedAt: [String: Int64],
                                minimumMs: Int64 = 30 * 60_000) -> [String: Int64] {
        var gaps: [String: Int64] = [:]
        var previousEnd: Int64?
        for turn in startedAt.keys.sorted(by: { (startedAt[$0] ?? 0) < (startedAt[$1] ?? 0) }) {
            guard let started = startedAt[turn] else { continue }
            defer { previousEnd = max(started, endedAt[turn] ?? started) }
            guard let previousEnd, started >= previousEnd, started - previousEnd >= minimumMs, let row = leadRows[turn] else { continue }
            gaps[row] = started - previousEnd
        }
        return gaps
    }

    /// How a turn names the event rule that started it.
    public static let eventSource = "event:"

    /// The repository event a proposed rule waits for; nil for a timed one.
    public static func eventKind(fromProposal every: String) -> VPEventKind? {
        switch every {
        case "pr_merged": .prMerged
        case "ci_failed": .ciFailed
        default: nil
        }
    }

    /// A time of day written as `HH:mm` or `H:mm`.
    public static func clock(_ text: String) -> (hour: Int, minute: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count <= 2, parts[1].count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }
    /// RT-09 / MA-92: Groups of tasks sourced from a chat (or delegated from it).
    public enum ChatTaskGroup: CaseIterable, Sendable, Equatable {
        case needsYou
        case inProgress
        case awaitingReview
        case done
    }

    public static func matchesChat(_ task: VPTaskSummary, chatID: String) -> Bool {
        guard !chatID.isEmpty, task.hasSource else { return false }
        if task.source.chatID == chatID { return true }
        if task.source.kind == .delegation, task.source.threadID == chatID { return true }
        return false
    }

    /// RT-09 / MA-92: Tasks belonging to a chat, grouped for the chat's right panel.
    public static func chatTasks(for chatID: String, shell: ShellModel,
                                 terminal: [VPTaskSummary] = []) -> [ChatTaskGroup: [VPTaskSummary]] {
        var merged: [String: VPTaskSummary] = [:]
        for task in terminal where matchesChat(task, chatID: chatID) {
            merged[task.id] = task
        }
        for task in shell.tasks(forChat: chatID) {
            merged[task.id] = task
        }
        var groups: [ChatTaskGroup: [VPTaskSummary]] = [:]
        for task in merged.values where !task.archived && task.stage != .cancelled {
            let group: ChatTaskGroup
            switch task.stage {
            case .needsYou: group = .needsYou
            case .awaitingReview: group = .awaitingReview
            case .done: group = .done
            case .todo, .inProgress, .cancelled, .unspecified, .UNRECOGNIZED: group = .inProgress
            }
            groups[group, default: []].append(task)
        }
        if groups[.needsYou] != nil {
            groups[.needsYou]?.sort { lhs, rhs in
                let lt = lhs.blockedSinceMs > 0 ? lhs.blockedSinceMs : lhs.updatedAtMs
                let rt = rhs.blockedSinceMs > 0 ? rhs.blockedSinceMs : rhs.updatedAtMs
                return (lt, lhs.id) < (rt, rhs.id)
            }
        }
        if groups[.awaitingReview] != nil {
            groups[.awaitingReview]?.sort { lhs, rhs in
                let lt = lhs.deliveredAtMs > 0 ? lhs.deliveredAtMs : lhs.updatedAtMs
                let rt = rhs.deliveredAtMs > 0 ? rhs.deliveredAtMs : rhs.updatedAtMs
                return (lt, lhs.id) < (rt, rhs.id)
            }
        }
        for group in [ChatTaskGroup.inProgress, .done] where groups[group] != nil {
            groups[group]?.sort { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
        }
        return groups
    }

    /// MA-88: Prefill priority for converting a chat message or dispatching from a chat composer:
    /// 1. First `@mentioned` member in the message
    /// 2. The message author member (if present in `members`)
    /// 3. The group lead or direct-chat partner
    public static func defaultChatTaskAssignee(
        messageText: String,
        authorMemberID: String?,
        chat: VPTeamChat,
        members: [VPTeamMember]
    ) -> String? {
        if let mentioned = mentioned(in: messageText, among: members) {
            return mentioned.id
        }
        if let authorMemberID, !authorMemberID.isEmpty, members.contains(where: { $0.id == authorMemberID }) {
            return authorMemberID
        }
        if let fallback = addressee(of: chat), !fallback.isEmpty {
            return fallback
        }
        return members.first?.id
    }

    /// RT-09 / MA-94: 4-state member status combining tasks, active turns, and agent availability.
    public enum MemberStatus: Sendable, Equatable {
        case idle
        case working
        case needsYou
        case unavailable
    }

    /// Returns true if the member's primary selection or any fallback candidate has a ready
    /// provider whose permission modes can satisfy the member's ceiling.
    public static func isMemberAvailable(_ member: VPTeamMember, providers: [String: VPProviderInstance]) -> Bool {
        let candidates = [member.selection] + member.fallbacks
        for candidate in candidates where !candidate.instanceID.isEmpty {
            guard let provider = providers[candidate.instanceID], provider.isReady else { continue }
            if effectiveCeiling(member.ceiling, for: provider) != nil {
                return true
            }
        }
        return false
    }

    /// RT-09 / MA-94: Live status of a member for the Members directory and detail views.
    public static func memberStatus(_ member: VPTeamMember, shell: ShellModel) -> MemberStatus {
        let tasks = shell.tasks(forMember: member.id).filter { !$0.archived && $0.stage != .done && $0.stage != .cancelled }
        if tasks.contains(where: { $0.stage == .needsYou }) {
            return .needsYou
        }
        let threadPresence = presence(ofMember: member.id, threads: Array(shell.threads.values))
        if threadPresence == .needsYou {
            return .needsYou
        }
        if tasks.contains(where: { $0.stage == .inProgress }) || threadPresence == .working {
            return .working
        }
        if shell.hasSnapshot && !isMemberAvailable(member, providers: shell.providers) {
            return .unavailable
        }
        return .idle
    }

    /// RT-09 / MA-94: Number of in-flight tasks currently owned by a member (inProgress or needsYou).
    public static func activeTaskCount(forMember memberID: String, in shell: ShellModel) -> Int {
        shell.tasks(forMember: memberID).count { task in
            !task.archived && (task.stage == .inProgress || task.stage == .needsYou)
        }
    }

    /// MA-98: Distinct validation errors for a member's name.
    public enum MemberNameProblem: Sendable, Equatable {
        case empty
        case tooLong
        case containsAt
        case taken
    }

    public static func validateMemberName(
        _ name: String,
        editing id: String,
        members: [VPTeamMember],
        submitting: Bool
    ) -> MemberNameProblem? {
        let cleaned = VPTeamMember.cleanName(name)
        if cleaned.isEmpty { return .empty }
        if cleaned.count > VPTeamMember.maxNameLength { return .tooLong }
        if cleaned.contains("@") { return .containsAt }
        if memberNameTaken(name, editing: id, members: members, submitting: submitting) { return .taken }
        return nil
    }
}

extension TeamPlan {
    /// The latest message of a chat as the host keeps it (MA-50): the user's
    /// or a member's, never tool output, a rule's instruction or anything from
    /// before "start fresh". The conversation list reads no timeline for it.
    public struct Preview: Sendable, Equatable {
        public let text: String
        /// nil for a user message.
        public let memberID: String?
        public let atMs: Int64
    }

    public static func preview(of chat: VPTeamChat) -> Preview? {
        guard chat.hasLastMessage, !chat.lastMessage.text.isEmpty else { return nil }
        let message = chat.lastMessage
        return Preview(text: message.text, memberID: message.memberID.isEmpty ? nil : message.memberID, atMs: message.atMs)
    }

    /// A quote is visible, editable Markdown in the user's draft. A mention
    /// inside it belongs to the earlier message and cannot redirect the reply.
    public static func quote(_ message: String, draft: String) -> String {
        let quoted = message.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> " + $0 }.joined(separator: "\n")
        return quoted + "\n\n" + draft
    }

    public static func replyParts(_ text: String) -> (quote: String?, body: String) {
        var rest = text[...]
        var quotes: [String] = []
        while rest.hasPrefix("> "), let end = rest.range(of: "\n\n") {
            let lines = rest[..<end.lowerBound].split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.allSatisfy({ $0.hasPrefix("> ") }) else { break }
            quotes.append(lines.map { $0.dropFirst(2) }.joined(separator: "\n"))
            rest = rest[end.upperBound...]
        }
        return quotes.isEmpty ? (nil, text) : (quotes.joined(separator: "\n\n"), String(rest))
    }
}
