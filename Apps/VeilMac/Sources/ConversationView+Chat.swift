import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// What the thread page needs to know to show a team chat (MA-50). A value,
/// so the page changes when the team does; the actions go through the host.
struct ThreadChatConfig: Equatable {
    let chatID: String
    let kind: VPTeamChatKind
    let title: String
    /// The group's project; a direct chat has none and its member keeps a general note.
    let projectID: String
    /// The members a message here can name, in roster order. A direct chat has one.
    let members: [VPTeamMember]
    /// Every member that appears in the chat, including ones that left it.
    private let byID: [String: VPTeamMember]

    init?(chat: VPTeamChat, team: TeamModel, turnMemberIDs: [String]) {
        chatID = chat.id
        kind = chat.kind
        title = chat.kind == .direct ? team.member(id: chat.memberID)?.name ?? chat.title : chat.title
        projectID = chat.projectID
        members = chat.memberIds.compactMap { team.member(id: $0) }
        var known = Dictionary(members.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for id in turnMemberIDs where known[id] == nil {
            if let member = team.member(id: id) { known[id] = member }
        }
        byID = known
    }

    var isGroup: Bool { kind == .group }
    /// Where this chat's members keep their notes: the project, or nowhere in particular.
    var memoryScope: String { isGroup ? projectID : "" }

    /// Only explicit mentions carry an ID. The host selects the current lead
    /// for an ordinary message and the active speaker for a steer (MA-51).
    func mentionedMemberID(in text: String) -> String {
        isGroup ? TeamPlan.mentioned(in: text, among: members)?.id ?? "" : ""
    }

    /// Who said a message. A member that only left the chat keeps its name.
    func author(memberID: String) -> MessageAuthor {
        guard !memberID.isEmpty else { return MessageAuthor(name: "") }
        guard let member = byID[memberID] else {
            return MessageAuthor(name: String(localized: "team.member.former"), removed: true)
        }
        return MessageAuthor(name: member.name, glyph: member.avatar, color: member.color, removed: !members.contains { $0.id == memberID })
    }

    var placeholder: String {
        String(localized: "team.chats.message \(title)")
    }
}

extension ThreadPageContent {
    /// Key only visible, explicitly addressed group replies to their own prompt.
    /// Never infer a quote from the preceding row, which could be another turn.
    var chatPrompts: [String: String] {
        guard chat?.isGroup == true else { return [:] }
        var result: [String: String] = [:]
        for message in store.timeline.userMessages where store.turns[message.turnID]?.cause.kind == .mention {
            result[message.turnID] = String(message.text.prefix(240))
        }
        return result
    }

    /// Use stable metadata only. Reading row.value here would invalidate the entire
    /// transcript for each streamed token.
    func chatGroups(expandedTurns: Set<String>, separators: [String: ChatTimeGap], prompts: [String: String]) -> [String: ChatGrouping] {
        guard chat != nil else { return [:] }
        var messages: [(id: String, speaker: ChatGrouping.Speaker?, ms: Int64, separator: Bool)] = []
        for row in store.timeline.rows {
            let turn = store.turns[row.turnID]
            let boundary = separators[row.id] != nil || store.timeline.turnFoldsByAnchor[row.id] != nil
            if store.timeline.isRowHidden(row.id, expandedTurns: expandedTurns) {
                if boundary { messages.append((row.id, nil, 0, true)) }
                continue
            }
            switch row.unobservedValue {
            case .user(let item):
                let separate = turn?.cause.kind == .rule || item.text.hasPrefix("> ")
                messages.append((row.id, separate ? nil : .user, item.createdAtMs, boundary))
            case .assistant(let item):
                let member = turn?.memberID ?? ""
                let quoted = prompts[row.turnID] != nil && store.timeline.terminalAssistantItemIDs.contains(row.id)
                messages.append((row.id, member.isEmpty || quoted ? nil : .member(member), item.createdAtMs, boundary))
            default:
                messages.append((row.id, nil, 0, true))
            }
        }
        return ChatGrouping.groups(messages)
    }

    func chatPresentation(for row: TimelinePresentation.Row, prompts: [String: String], grouping: ChatGrouping) -> ChatPresentation? {
        guard let chat else { return nil }
        switch row.unobservedValue {
        case .user: return ChatPresentation(grouping: grouping, chatID: chat.chatID)
        case .assistant:
            let memberID = store.turns[row.turnID]?.memberID ?? ""
            let author = chat.author(memberID: memberID)
            let prompt = store.timeline.terminalAssistantItemIDs.contains(row.id) ? prompts[row.turnID] : nil
            return ChatPresentation(author: author, prompt: prompt, group: chat.isGroup, grouping: grouping,
                                    chatID: chat.chatID, authorMemberID: memberID.isEmpty ? nil : memberID)
        default: return nil
        }
    }
}

/// Something the timeline shows in place of a message (MA-52 … MA-56): a
/// task that came back, one whose result was lost, a question asked, a note
/// written, a rule that fired or was proposed, or rules that were paused.
struct ReturnedTask: Equatable {
    enum Kind: Equatable {
        case returned
        case failed
        case exchange
        /// An answer that came back after the asker stopped waiting (MA-54).
        case answered
        case note
        /// A rule started the turn this row belongs to.
        case ruleFired
        /// A member proposed a rule; it waits for the user's answer.
        case proposal
        /// The chat's rules were paused because nobody was reading.
        case rulesPaused
        /// A task was created from this chat (MA-90).
        case taskCreated
        /// A chat-sourced task delivered a result (MA-91).
        case taskDelivered
    }

    var kind: Kind
    var threadID: String
    /// The member the task came back to, the one asked, or the one who wrote.
    var member: String
    var memberID = ""
    var taskID = ""
    var deliveryID = ""
    var memoryRevision: Int64?
    var atMs: Int64 = 0
    var rulePrompt = ""
    /// What was written for a note, a rule's name, or the rules paused.
    var text = ""
    /// What a proposed rule says.
    var fields: [String: String] = [:]
    /// The card of a proposed rule.
    var itemID = ""
}

extension ThreadPageContent {
    /// The notice of a row when it stands for a task, a question, a note or a
    /// rule; for a rule's turn, the row of the message the rule sent.
    func returnedTask(_ row: TimelinePresentation.Row) -> ReturnedTask? {
        guard let chat, let candidate = row.chatEventCandidate else { return nil }
        if case let .user(item) = candidate, let turn = store.turns[row.turnID], turn.cause.kind == .rule {
            let source = turn.cause.source
            // A timed rule names its schedule; an event rule is named "event:<id>".
            let event = source.hasPrefix(TeamPlan.eventSource) ? host.team.eventRule(id: String(source.dropFirst(TeamPlan.eventSource.count))) : nil
            return ReturnedTask(kind: .ruleFired, threadID: "", member: chat.author(memberID: turn.memberID).name, memberID: turn.memberID,
                                atMs: item.createdAtMs, rulePrompt: item.text, text: event?.name ?? host.schedules.tasksByID[source]?.name ?? "")
        }
        guard case let .notice(item) = candidate else { return nil }
        if item.notice.code == ["task", "created"].joined(separator: ".") {
            return ReturnedTask(kind: .taskCreated, threadID: item.notice.args["thread"] ?? "",
                                member: item.notice.args["member"] ?? "",
                                taskID: item.notice.args["task"] ?? "",
                                atMs: item.createdAtMs, text: item.notice.args["title"] ?? "")
        }
        if item.notice.code == ["task", "delivered"].joined(separator: ".") {
            return ReturnedTask(kind: .taskDelivered, threadID: item.notice.args["thread"] ?? "",
                                member: item.notice.args["member"] ?? "",
                                taskID: item.notice.args["task"] ?? "",
                                deliveryID: item.notice.args["delivery"] ?? "",
                                atMs: item.createdAtMs, text: item.notice.args["title"] ?? "")
        }
        switch item.notice.code {
        case "rule.proposed":
            return ReturnedTask(kind: .proposal, threadID: "", member: item.notice.args["member_name"] ?? "",
                                memberID: item.notice.args["member"] ?? "", fields: item.notice.args, itemID: row.id)
        case "rules.paused":
            return ReturnedTask(kind: .rulesPaused, threadID: "", member: "", text: item.notice.args["count"] ?? "")
        default:
            break
        }
        guard let member = item.notice.args["member"], !member.isEmpty else { return nil }
        let kind: ReturnedTask.Kind
        switch item.notice.code {
        case "role.returned": kind = .returned
        case "role.delivery_failed": kind = .failed
        case "member.exchange": kind = .exchange
        case "member.answered": kind = .answered
        case "memory.updated": kind = .note
        default: return nil
        }
        return ReturnedTask(kind: kind, threadID: item.notice.args["thread"] ?? "", member: member,
                            memberID: store.turns[row.turnID]?.memberID ?? "", memoryRevision: Int64(item.notice.args["revision"] ?? ""),
                            atMs: item.createdAtMs, text: item.notice.args["text"] ?? "")
    }

    /// One line for a task that came back, a question asked or a note written;
    /// a card for a rule a member proposed; a line for rules that were paused.
    @ViewBuilder
    func chatLinkRow(_ task: ReturnedTask, open: ((String) -> Void)?) -> some View {
        switch task.kind {
        case .taskCreated:
            ChatTimelineTaskCard(taskID: task.taskID, threadID: task.threadID, fallbackTitle: task.text, openSplit: open)
        case .taskDelivered:
            ChatTaskDeliveredRow(taskID: task.taskID, threadID: task.threadID, memberName: task.member,
                                 fallbackTitle: task.text, atMs: task.atMs, openSplit: open)
        case .returned:
            // MA-92: A delegated subtask's return renders as the same live TaskCardView, never a duplicate card.
            let boundTaskID = host.shell.task(forThread: task.threadID)?.id ?? host.shell.threads[task.threadID]?.taskID ?? ""
            if !boundTaskID.isEmpty {
                ChatTimelineTaskCard(taskID: boundTaskID, threadID: task.threadID,
                                     fallbackTitle: host.shell.threads[task.threadID]?.title ?? "", openSplit: open)
            } else {
                ChatLinkRow(task: task, memoryScope: chat?.memoryScope ?? "", open: open)
            }
        case .exchange, .answered:
            ChatExchangeRow(task: task, open: open)
        case .proposal:
            RuleProposalCard(chatID: chat?.chatID ?? "", task: task)
        case .rulesPaused:
            RulesPausedRow(chatID: chat?.chatID ?? "", count: Int(task.text) ?? 0)
        default:
            ChatLinkRow(task: task, memoryScope: chat?.memoryScope ?? "", open: open)
        }
    }
}

/// A date boundary or a pause between turns (MA-50).
struct ChatTimeGap {
    /// Duration of silence. Zero denotes the first visible turn of a day.
    var gapMs: Int64
    /// When it began.
    var at: Date
}

extension ThreadPageContent {
    /// For each turn, the first row of it that is on screen.
    static func turnLeads(_ rows: [TimelinePresentation.Row], isHidden: (String) -> Bool) -> [String: String] {
        var leads: [String: String] = [:]
        for row in rows where !row.turnID.isEmpty && !isHidden(row.id) && leads[row.turnID] == nil {
            leads[row.turnID] = row.id
        }
        return leads
    }

    /// The turns of a chat that began long after the one before ended, by the
    /// row that leads them. An ordinary thread has none.
    static func timeLeads(_ rows: [TimelinePresentation.Row], turns: [String: VPTurn], chat: ThreadChatConfig?,
                          isHidden: (String) -> Bool) -> [String: ChatTimeGap] {
        guard chat != nil else { return [:] }
        let leads = turnLeads(rows, isHidden: isHidden)
        let visible = turns.filter { leads[$0.key] != nil }
        let started = visible.mapValues { $0.startedAtMs > 0 ? $0.startedAtMs : $0.queuedAtMs }
        let gaps = TeamPlan.timeGaps(leadRows: leads, startedAt: started, endedAt: visible.mapValues(\.completedAtMs))
        var result: [String: ChatTimeGap] = [:]
        var previous: Date?
        let calendar = Calendar.current
        for row in rows where leads[row.turnID] == row.id {
            guard let ms = started[row.turnID], ms > 0 else { continue }
            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
            if previous.map({ !calendar.isDate($0, inSameDayAs: date) }) ?? true {
                result[row.id] = ChatTimeGap(gapMs: 0, at: date)
            } else if let gap = gaps[row.id] {
                result[row.id] = ChatTimeGap(gapMs: gap, at: date)
            }
            previous = date
        }
        return result
    }

    /// The pill that says a member is waiting, while the user reads further up.
    func chatWaitingHint(scrollToBottom: @escaping () -> Void) -> some View {
        ChatWaitingHint(member: waitingMemberName, action: scrollToBottom)
    }

    private var waitingMemberName: String {
        guard let chat, !viewport.atBottom, awaitingUser else { return "" }
        let requests = store.openRequests
        if let id = host.requestDrafts.activeRequestID(for: store.threadID, among: requests),
           let request = requests.first(where: { $0.id == id }),
           let member = TeamPlan.requestingTaskMember(request, in: store.threadID, threads: host.shell.threads) {
            let name = host.team.name(ofMember: member)
            return name.isEmpty ? chat.author(memberID: member).name : name
        }
        return chat.author(memberID: store.activeTurn?.memberID ?? thread?.memberID ?? "").name
    }
}

/// "2 hr, 55 min later", between a turn and what came long before it.
struct ChatTimeSeparator: View {
    let gap: ChatTimeGap

    private var label: String {
        if gap.gapMs > 0 {
            let until = gap.at.addingTimeInterval(-Double(gap.gapMs) / 1000)
            let length = Date.ComponentsFormatStyle(style: .abbreviated, fields: [.hour, .minute]).format(until..<gap.at)
            return String(localized: "team.time.gap \(length)")
        }
        if Calendar.current.isDateInToday(gap.at) { return String(localized: "team.chat.today") }
        if Calendar.current.isDateInYesterday(gap.at) { return String(localized: "team.chat.yesterday") }
        let thisYear = Calendar.current.component(.year, from: gap.at) == Calendar.current.component(.year, from: Date())
        let style = thisYear
            ? Date.FormatStyle.dateTime.month(.abbreviated).day().weekday(.abbreviated)
            : Date.FormatStyle.dateTime.year().month(.abbreviated).day().weekday(.abbreviated)
        return gap.at.formatted(style)
    }

    var body: some View {
        ChatDateDivider(label: label, isDay: gap.gapMs == 0)
    }
}

/// "The lead is waiting for you": a tap brings the waiting turn back into view.
struct ChatWaitingHint: View {
    let member: String
    let action: () -> Void

    var body: some View {
        if !member.isEmpty {
            Button(action: action) {
                Label("team.waiting.hint \(member)", systemImage: "arrow.down")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(VeilTheme.surfaceRaised, in: Capsule())
                    .overlay(Capsule().strokeBorder(VeilTheme.border))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("team.waiting.hint")
        }
    }
}

/// "A task came back to a member", "a member was asked", "a member noted",
/// "a rule fired": one line that opens the thread it points at, or undoes a note.
struct ChatLinkRow: View {
    @Environment(HostStore.self) private var host
    let task: ReturnedTask
    let memoryScope: String
    var open: ((String) -> Void)?
    @State private var expanded = false
    @State private var undoing = false
    @State private var failing = false
    @State private var verifiedUndo = false

    private var noteState: TeamPlan.NoteState? {
        guard task.kind == .note, let id = task.memoryRevision, id > 0,
              host.team.member(id: task.memberID) != nil else { return nil }
        guard let note = host.team.memory(memberID: task.memberID, projectID: memoryScope) else { return .unknown }
        return TeamPlan.noteState(id, in: note)
    }

    private func verifyNote() async {
        if noteState == .undone { verifiedUndo = true }
        guard let revision = task.memoryRevision, noteState == .unknown, !verifiedUndo else { return }
        if host.team.memory(memberID: task.memberID, projectID: memoryScope) == nil {
            _ = try? await host.loadMemory(memberID: task.memberID, projectID: memoryScope)
        }
        guard !Task.isCancelled, noteState == .unknown, revision < Int64.max else { return }
        if (try? await host.memoryWasUndone(memberID: task.memberID, projectID: memoryScope, revision: revision)) == true,
           !Task.isCancelled { verifiedUndo = true }
    }

    var body: some View {
        let title = host.shell.threads[task.threadID]?.title ?? ""
        let key: LocalizedStringKey = switch task.kind {
        case .returned: "team.task.returned \(task.member) \(title)"
        case .failed: "team.task.delivery_failed \(task.member) \(title)"
        case .exchange, .answered: "team.exchange.asked \(task.member) \(title)"
        case .note: noteState == .undone || verifiedUndo ? "team.memory.undone_line \(task.member)" : "team.memory.written \(task.member) \(task.text)"
        case .ruleFired: task.text.isEmpty ? "team.rule.fired_unnamed \(task.member)" : "team.rule.fired \(task.text) \(task.member)"
        case .proposal, .rulesPaused, .taskCreated, .taskDelivered: "team.rule.fired_unnamed \(task.member)"
        }
        let symbol = switch task.kind {
        case .returned: "arrow.uturn.left"
        case .failed: "exclamationmark.triangle"
        case .exchange, .answered: "questionmark.bubble"
        case .note: "note.text"
        case .ruleFired, .proposal, .rulesPaused, .taskCreated, .taskDelivered: "clock.arrow.circlepath"
        }
        let warning = task.kind == .failed || failing
        return VStack(alignment: .center, spacing: 6) {
            HStack(spacing: 6) {
                if task.kind == .note {
                    Image(systemName: symbol)
                    Text(key).lineLimit(1)
                        .task(id: noteState) { await verifyNote() }
                    if noteState == .current, let revision = task.memoryRevision {
                        Button("team.memory.undo") {
                            undoing = true
                            failing = false
                            Task {
                                defer { undoing = false }
                                do {
                                    try await host.undoMemory(memberID: task.memberID, projectID: memoryScope, revision: revision)
                                } catch {
                                    failing = true
                                    _ = try? await host.loadMemory(memberID: task.memberID, projectID: memoryScope)
                                }
                            }
                        }
                        .disabled(undoing)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                } else {
                    let rule = task.kind == .ruleFired
                    Button {
                        if rule { expanded.toggle() } else { open?(task.threadID) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: symbol)
                            Text(key).lineLimit(1)
                            ChatStamp(ms: task.atMs)
                            Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(key))
                    .help(Text(key))
                    .disabled(rule ? task.rulePrompt.isEmpty : task.threadID.isEmpty || open == nil)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(warning ? VeilTheme.warning : VeilTheme.chatInk)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(VeilTheme.surface, in: Capsule())
            if expanded {
                Text(verbatim: task.rulePrompt)
                    .textSelection(.enabled)
                    .padding(12)
                    .background(VeilTheme.chatReceived, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier(task.threadID.isEmpty ? "team.note.\(task.memberID)" : "team.task.returned.\(task.threadID)")
    }
}
