import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The tabs of the panel beside a chat.
enum TeamPanelTab: String, CaseIterable, Identifiable {
    case tasks
    case handbook
    case members
    case memory
    case rules

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .tasks: "team.panel.tasks"
        case .members: "team.panel.members"
        case .rules: "team.panel.rules"
        case .handbook: "team.panel.handbook"
        case .memory: "team.panel.memory"
        }
    }
}

extension TeamPlan.TaskGroup {
    var title: LocalizedStringKey {
        switch self {
        case .needsYou: "board.column.needs_you"
        case .inProgress: "board.column.in_progress"
        case .done: "board.column.done"
        }
    }
}

extension TeamPlan.ChatTaskGroup {
    var title: LocalizedStringKey {
        switch self {
        case .needsYou: "board.column.needs_you"
        case .inProgress: "board.column.in_progress"
        case .awaitingReview: "task.stage.awaiting_review"
        case .done: "board.column.done"
        }
    }
}

/// The right column of the chats page: the tasks members handed out, who is
/// in the chat, its rules, and what each member is told and remembers.
struct TeamRightPanel: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let chat: VPTeamChat
    let notes: TeamNoteSessions
    var editMember: (VPTeamMember) -> Void
    var showSettings: () -> Void
    /// Makes or changes a rule of this chat (MA-56, MA-57).
    var editRule: (RuleTarget?) -> Void = { _ in }
    /// Shows a task's thread beside the chat (MA-53).
    var openTask: (String) -> Void
    let closePanel: () -> Void
    @State private var tab: TeamPanelTab?
    /// The member whose handbook or notes are shown; nil is the first member.
    @State private var handbookMemberID: String?
    @State private var terminalTasks: [VPTaskSummary] = []

    /// The tab a development build is told to open (`-VeilTeamTab rules`).
    private static func startingTab(in tabs: [TeamPanelTab]) -> TeamPanelTab {
        #if DEBUG
        if let named = UserDefaults.standard.string(forKey: "VeilTeamTab").flatMap(TeamPanelTab.init(rawValue:)), tabs.contains(named) {
            return named
        }
        #endif
        return tabs[0]
    }

    private var isGroup: Bool { chat.kind == .group }
    private var tabs: [TeamPanelTab] { isGroup ? TeamPanelTab.allCases : [.tasks, .handbook, .memory, .rules] }
    private var chatTaskGroups: [TeamPlan.ChatTaskGroup: [VPTaskSummary]] {
        _ = host.shell.tasks
        return TeamPlan.chatTasks(for: chat.id, shell: host.shell.model, terminal: terminalTasks)
    }
    private var activeChatTaskIDsSignature: String {
        host.shell.tasks.values
            .filter { TeamPlan.matchesChat($0, chatID: chat.id) }
            .map(\.id)
            .sorted()
            .joined(separator: ",")
    }
    private var legacyTaskGroups: [TeamPlan.TaskGroup: [VPThreadSummary]] {
        // Non-task delegated threads (e.g. read-only roles) that don't have a TaskRecord.
        let threads = host.shell.threads.values.filter { $0.taskID.isEmpty }
        return TeamPlan.tasks(in: chat.id, threads: Array(threads))
    }
    private var members: [VPTeamMember] {
        (isGroup ? chat.memberIds : [chat.memberID]).compactMap { host.team.member(id: $0) }
    }
    private var shownMember: VPTeamMember? {
        members.first { $0.id == handbookMemberID } ?? members.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader
            tabStrip
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            Divider()
            GeometryReader { bounds in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if tab == .tasks {
                            tasksList
                        } else if tab == .members {
                            membersList
                        } else if tab == .rules {
                            TeamRulesTab(chat: chat, edit: editRule)
                        } else if tab == .memory, !members.isEmpty {
                            TeamMemoryTab(
                                notes: notes, editorHeight: max(180, bounds.size.height - 210),
                                members: members, scope: TeamPlan.memoryScope(of: chat),
                                memberID: $handbookMemberID
                            )
                        } else if let member = shownMember {
                            handbook(member)
                        } else {
                            Text("team.panel.no_members")
                                .font(.system(size: 12.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .id(tab)
            }
        }
        .background(VeilTheme.chatSidebar)
        .onAppear {
            if tab == nil || !tabs.contains(tab!) { tab = Self.startingTab(in: tabs) }
        }
        .onChange(of: chat.id) { _, _ -> Void in
            handbookMemberID = nil
            terminalTasks = []
            if tab == nil || !tabs.contains(tab!) { tab = tabs.first }
        }
        .task(id: "\(chat.id)|\(host.taskRevision)|\(host.isConnected)|\(activeChatTaskIDsSignature)") {
            guard host.isConnected else { return }
            let resp = await host.listTasks(VPTaskListRequest.with {
                $0.onlyTerminal = true
                $0.limit = 100
            })
            if !Task.isCancelled, let resp {
                terminalTasks = resp.tasks.filter { TeamPlan.matchesChat($0, chatID: chat.id) }
            }
        }
    }

    private var panelHeader: some View {
        let name = isGroup ? chat.title : members.first?.name ?? chat.title
        return HStack(spacing: 10) {
            if isGroup {
                ChatGroupAvatar(chat: chat, size: 36)
            } else if let member = members.first {
                MemberAvatarView(member.author, size: 36)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name)
                    .font(.system(size: 14.5, weight: .semibold))
                    .lineLimit(1)
                    .help(Text(verbatim: name))
                Text("team.member_count \(members.count + 1)")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.chatInk)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                ChromeButton("pencil", help: isGroup ? "team.action.group_settings" : "team.action.edit_member") {
                    if isGroup { showSettings() } else if let member = members.first { editMember(member) }
                }
                .disabled(host.connection != .connected || (!isGroup && members.isEmpty))
                ChromeButton("xmark", help: "team.panel.hide") { closePanel() }
                    .accessibilityIdentifier("team.panel.close")
            }
        }
        .padding(14)
    }

    private var tabStrip: some View {
        ViewThatFits(in: .horizontal) {
            options(size: 12.5, padding: 7)
            options(size: 11.5, padding: 4)
            ScrollView(.horizontal, showsIndicators: false) { options(size: 11.5, padding: 4) }
        }
        .padding(2)
        .background(VeilTheme.chatReceived, in: Capsule())
    }

    private func options(size: CGFloat, padding: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(tabs) { candidate in
                Button { tab = candidate } label: {
                    Text(candidate.title)
                        .font(.system(size: size, weight: tab == candidate ? .medium : .regular))
                        .foregroundStyle(tab == candidate ? VeilTheme.primaryText : VeilTheme.chatInk)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, padding)
                        .frame(minHeight: 28)
                        .frame(maxWidth: .infinity)
                        .background {
                            if tab == candidate {
                                Capsule().fill(VeilTheme.surfaceRaised)
                                    .overlay(Capsule(style: .circular).stroke(VeilTheme.border, lineWidth: 0.75))
                                    .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(HoverHighlightStyle(cornerRadius: 14))
                .accessibilityAddTraits(tab == candidate ? .isSelected : [])
                .accessibilityIdentifier("team.panel.\(candidate.rawValue)")
            }
        }
    }

    // MARK: Tasks (RT-09, MA-92)

    @ViewBuilder private var tasksList: some View {
        let groups = chatTaskGroups
        let legacy = legacyTaskGroups
        if groups.isEmpty && legacy.isEmpty {
            TeamPanelEmpty(symbol: "checklist", message: "team.panel.tasks_empty")
        } else {
            VStack(spacing: 10) {
                if !groups.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(TeamPlan.ChatTaskGroup.allCases, id: \.self) { group in
                            if let tasks = groups[group], !tasks.isEmpty {
                                HStack(spacing: 8) {
                                    chatTaskIcon(group)
                                    Text(group.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(group == .done ? VeilTheme.chatInk : VeilTheme.primaryText)
                                    Text(verbatim: tasks.count.formatted()).monospacedDigit().foregroundStyle(VeilTheme.chatInk)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 33)
                                .background(VeilTheme.surface)
                                ForEach(tasks, id: \.id) { task in
                                    Divider()
                                    chatTaskRow(task, group: group)
                                }
                            }
                        }
                    }
                    .background(VeilTheme.background)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(VeilTheme.border))
                }
                if !legacy.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(TeamPlan.TaskGroup.allCases, id: \.self) { group in
                            if let tasks = legacy[group], !tasks.isEmpty {
                                HStack(spacing: 8) {
                                    taskIcon(group)
                                    Text(group.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(group == .done ? VeilTheme.chatInk : VeilTheme.primaryText)
                                    Text(verbatim: tasks.count.formatted()).monospacedDigit().foregroundStyle(VeilTheme.chatInk)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 33)
                                .background(VeilTheme.surface)
                                ForEach(tasks, id: \.id) { task in
                                    Divider()
                                    taskRow(task, group: group)
                                }
                            }
                        }
                    }
                    .background(VeilTheme.background)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(VeilTheme.border))
                }
            }
        }
    }

    private func chatTaskIcon(_ group: TeamPlan.ChatTaskGroup) -> some View {
        let symbol = switch group {
        case .needsYou: "bell"
        case .inProgress: "clock"
        case .awaitingReview: "checkmark.seal"
        case .done: "checkmark"
        }
        let tint: Color = switch group {
        case .needsYou: VeilTheme.warning
        case .inProgress: VeilTheme.chatAccent
        case .awaitingReview: VeilTheme.accent
        case .done: VeilTheme.chatInk
        }
        return Image(systemName: symbol)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(tint)
            .frame(width: 16)
    }

    private func chatTaskRow(_ task: VPTaskSummary, group: TeamPlan.ChatTaskGroup) -> some View {
        let assignee = TaskStageStyle.assigneeName(for: task, host: host)
        let status = TaskStageStyle.statusLabel(for: task)
        let detail = [assignee, status].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            if !task.threadID.isEmpty, host.shell.threads[task.threadID] != nil {
                openTask(task.threadID)
            } else {
                window.presentedTaskID = task.id
            }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: task.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(2)
                        .foregroundStyle(group == .done ? VeilTheme.chatInk : VeilTheme.primaryText)
                    HStack(spacing: 6) {
                        Text(verbatim: detail)
                        Spacer(minLength: 0)
                        ChatStamp(ms: task.updatedAtMs, compact: true).fixedSize()
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.chatInk)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(VeilTheme.chatInk)
                    .accessibilityHidden(true)
            }
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 0))
        .contextMenu {
            Button("task.action.details") { window.presentedTaskID = task.id }
            if !task.threadID.isEmpty {
                Button("launch.open_thread") { window.go(.thread(task.threadID)) }
            }
        }
        .help(Text(verbatim: task.title))
        .accessibilityIdentifier("team.task.\(task.id)")
    }

    private func taskIcon(_ group: TeamPlan.TaskGroup) -> some View {
        let symbol = switch group {
        case .needsYou: "bell"
        case .inProgress: "clock"
        case .done: "checkmark"
        }
        return Image(systemName: symbol)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(group == .needsYou ? VeilTheme.warning : group == .done ? VeilTheme.chatInk : VeilTheme.chatAccent)
            .frame(width: 16)
    }

    private func taskRow(_ task: VPThreadSummary, group: TeamPlan.TaskGroup) -> some View {
        let model = VeilLabels.selectionModel(task.selection, in: host.shell.providers[task.selection.instanceID], fallbackDriver: task.driver)
        let member = TeamPlan.roleDisplay(for: task, in: host.team.model)?.text ?? host.team.name(ofMember: task.memberID)
        let status = group == .needsYou || group == .inProgress ? VeilLabels.status(task.status) : ""
        let detail = [member, status, model].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button { openTask(task.id) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: VeilLabels.title(task))
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(2)
                        .foregroundStyle(group == .done ? VeilTheme.chatInk : VeilTheme.primaryText)
                    HStack(spacing: 6) {
                        Text(verbatim: detail)
                        Spacer(minLength: 0)
                        ChatStamp(ms: task.updatedAtMs, compact: true).fixedSize()
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.chatInk)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(VeilTheme.chatInk)
                    .accessibilityHidden(true)
            }
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 0))
        .help(Text(verbatim: VeilLabels.title(task)))
        .accessibilityIdentifier("team.task.\(task.id)")
    }

    // MARK: Members

    private var membersList: some View {
        let presence = TeamPlan.activeMemberPresence(in: host.shell.threads.values)
        return VStack(alignment: .leading, spacing: 10) {
            Text("team.panel.lead_hint")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if chat.leadMemberID.isEmpty {
                Text("team.panel.no_lead")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(members, id: \.id) { member in
                memberRow(member, presence: presence[member.id] ?? .idle)
            }
            Button("team.action.group_settings", action: showSettings)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(host.connection != .connected)
        }
    }

    private func memberRow(_ member: VPTeamMember, presence: TeamPlan.Presence) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                handbookMemberID = member.id
                tab = .handbook
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    MemberAvatarView(member.author, size: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: member.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)
                            if member.id == chat.leadMemberID {
                                Text("team.panel.lead")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                            }
                        }
                        Text(verbatim: member.duty.isEmpty ? agentLine(member) : member.duty)
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(2)
                        if presence != .idle {
                            Text(presence == .working ? "team.status.working" : "team.status.needs_you")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(presence == .working ? VeilTheme.accent : VeilTheme.warning)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
            Button("team.panel.edit") { editMember(member) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(host.connection != .connected)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("team.roster.\(member.id)")
    }

    // MARK: Handbook

    private func handbook(_ member: VPTeamMember) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if members.count > 1 {
                Picker("team.panel.member", selection: Binding(get: { member.id }, set: { handbookMemberID = $0 })) {
                    ForEach(members, id: \.id) { candidate in
                        Text(verbatim: candidate.name).tag(candidate.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Label {
                Text(verbatim: agentLine(member))
                    .textSelection(.enabled)
            } icon: {
                Image(systemName: "cpu")
            }
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.chatInk)
            fact("team.panel.duty", value: member.duty)
            fact("team.panel.ceiling", value: VeilLabels.mode(member.effectiveCeiling == .unspecified ? member.ceiling : member.effectiveCeiling))
            if member.effectiveCeiling != .unspecified, member.effectiveCeiling != member.ceiling {
                Text("team.panel.ceiling_lowered \(VeilLabels.mode(member.effectiveCeiling))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(member.canDelegate ? "team.panel.can_delegate" : "team.panel.cannot_delegate")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text("team.panel.handbook").font(.headline)
                Spacer()
                Button("team.panel.edit") { editMember(member) }
                    .controlSize(.small)
                    .disabled(host.connection != .connected)
            }
            if member.handbook.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("team.panel.no_handbook")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            } else {
                Text(verbatim: member.handbook)
                    .lineSpacing(4)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.primaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private func fact(_ title: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Text(verbatim: value)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The agent and model the member runs on, as one line.
    private func agentLine(_ member: VPTeamMember) -> String {
        let provider = host.shell.providers[member.selection.instanceID]
        return VeilLabels.selectionModel(member.selection, in: provider, fallbackDriver: provider?.driver ?? "")
    }
}

struct TeamPanelEmpty: View {
    let symbol: String
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 25)).accessibilityHidden(true)
            Text(message)
                .font(.system(size: 13))
                .lineSpacing(3)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 260)
        }
        .foregroundStyle(VeilTheme.chatInk)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
