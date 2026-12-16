import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MA-50 / MA-94 ~ MA-96. Browsing a profile never creates a chat. Profiles belong to the
/// whole host, so a member's active tasks, recent deliveries, runtime config, and group links
/// are visible in one place.
struct MembersPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    private struct AssignTarget: Identifiable {
        let member: VPTeamMember
        var id: String { member.id }
    }

    private struct Editor: Identifiable {
        var target: MemberEditorTarget = .create
        var template: TeamPresets.Member?
        var id: String { template?.id ?? target.id }
    }

    @State private var editor: Editor?
    @State private var assigningTarget: AssignTarget?
    @State private var query = ""

    private func memberStatus(_ member: VPTeamMember) -> TeamPlan.MemberStatus {
        _ = host.shell.tasks
        _ = host.shell.threads
        _ = host.shell.providers
        _ = host.shell.hasSnapshot
        return TeamPlan.memberStatus(member, shell: host.shell.model)
    }

    private func activeTaskCount(forMember memberID: String) -> Int {
        _ = host.shell.tasks
        return TeamPlan.activeTaskCount(forMember: memberID, in: host.shell.model)
    }

    var body: some View {
        VStack(spacing: 0) {
            if host.team.model.membersByID.isEmpty {
                TeamWelcomePage(title: "team.section.members", symbol: NavigationSymbol.members) {
                    MembersWelcome { editor = Editor(template: $0) }
                }
                .onAppear { query = "" }
            } else {
                directory
            }
        }
        .sheet(item: $editor) { request in
            MemberEditor(target: request.target, members: host.team.members, template: request.template) { saved in
                query = ""
                window.selectedMemberID = saved.id
            }
        }
        .sheet(item: $assigningTarget) { target in
            MemberAssignTaskSheet(member: target.member)
                .environment(host)
                .environment(window)
        }
    }

    private var directory: some View {
        let filtered = host.team.members.filter { $0.matches(query) }
        let selected = filtered.first { $0.id == window.selectedMemberID } ?? filtered.first
        let selectedStatus = selected.map { memberStatus($0) }
        return VStack(spacing: 0) {
            TopBar { EmptyView() } trailing: { EmptyView() }
                .background(VeilTheme.chatSidebar)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    DirectoryHeader(title: "team.section.members", search: "team.search.members", add: "team.action.new_member",
                                    addIcon: "person.badge.plus", query: $query, action: { editor = Editor() })
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(filtered, id: \.id) { member in
                                let status = memberStatus(member)
                                let activeCount = activeTaskCount(forMember: member.id)
                                Button {
                                    window.selectedMemberID = member.id
                                } label: {
                                    MemberLine(member: member, status: status, activeTasks: activeCount)
                                        .background(selected?.id == member.id ? VeilTheme.chatSelected : .clear,
                                                    in: RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                                .accessibilityIdentifier("members.profile.\(member.id)")
                                .accessibilityAddTraits(selected?.id == member.id ? .isSelected : [])
                                .contextMenu {
                                    Button("team.action.open_chat") { Task { await window.openChat(with: member, host: host) } }
                                    Button("task.action.assign_member") { assigningTarget = AssignTarget(member: member) }
                                    Button("team.action.edit_member") { editor = Editor(target: .edit(member)) }
                                    Button("team.action.duplicate_member") { editor = Editor(target: .duplicate(member)) }
                                    Button("team.action.view_all_tasks") { window.openBoard(memberID: member.id) }
                                }
                            }
                        }
                        .padding(.horizontal, 9)
                    }
                }
                .frame(width: 280)
                .background(VeilTheme.chatSidebar)
                .overlay(alignment: .trailing) { Divider() }
                if let selected, let selectedStatus {
                    MemberProfile(
                        member: selected,
                        status: selectedStatus,
                        edit: { editor = Editor(target: .edit(selected)) },
                        duplicate: { editor = Editor(target: .duplicate(selected)) },
                        assignTask: { assigningTarget = AssignTarget(member: selected) }
                    )
                    .id(selected.id)
                } else {
                    ContentUnavailableView("team.search.empty", systemImage: "magnifyingglass")
                }
            }
        }
    }
}

/// MA-96: Assign Task sheet sharing `LaunchComposerView` with assignee pre-locked to the member.
private struct MemberAssignTaskSheet: View {
    @Environment(\.dismiss) private var dismiss
    let member: VPTeamMember

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                MemberAvatarView(member.author, size: 28)
                Text("task.assign.sheet_title \(member.name)")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(HoverHighlightStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(Text("action.close"))
            }
            LaunchComposerView(
                source: .with { $0.kind = .member; $0.memberID = member.id },
                initialMemberID: member.id,
                forceTaskIntent: true
            ) { _ in
                dismiss()
            }
        }
        .padding(20)
        .frame(width: 620)
    }
}

private struct MemberProfile: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let member: VPTeamMember
    let status: TeamPlan.MemberStatus
    let edit: () -> Void
    let duplicate: () -> Void
    let assignTask: () -> Void
    @State private var opening = false
    @State private var recentDeliveries: [VPTaskSummary] = []

    private var activeTasks: [VPTaskSummary] {
        host.shell.tasks(forMember: member.id)
            .filter { !$0.archived && $0.stage != .done && $0.stage != .cancelled }
    }

    var body: some View {
        let groups = host.team.groups.filter { $0.memberIds.contains(member.id) }
        let provider = host.shell.providers[member.selection.instanceID]
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                profileHeader
                currentTasksSection
                Divider()
                recentDeliveriesSection
                Divider()
                runtimeConfigSection(provider: provider)
                Divider()
                handbookSection
                Divider()
                groupsSection(groups)
            }
            .frame(maxWidth: 660, alignment: .leading)
            .padding(.horizontal, 48)
            .padding(.vertical, 34)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(VeilTheme.primaryText)
        .task(id: "\(member.id)|\(host.taskRevision)|\(host.isConnected)") {
            guard host.isConnected else { return }
            let resp = await host.listTasks(VPTaskListRequest.with {
                $0.assigneeMemberID = member.id
                $0.includeTerminal = true
                $0.limit = 20
            })
            if !Task.isCancelled, let resp {
                let delivered = resp.tasks
                    .filter { $0.hasCurrentDelivery || $0.stage == .done || $0.stage == .awaitingReview }
                    .sorted { lhs, rhs in
                        let lt = lhs.deliveredAtMs > 0 ? lhs.deliveredAtMs : lhs.completedAtMs
                        let rt = rhs.deliveredAtMs > 0 ? rhs.deliveredAtMs : rhs.completedAtMs
                        return (lt, lhs.id) > (rt, rhs.id)
                    }
                recentDeliveries = Array(delivered.prefix(5))
            }
        }
    }

    private var profileHeader: some View {
        VStack(spacing: 9) {
            Button(action: edit) {
                MemberAvatarView(member.author, size: 86, active: status == .working)
            }
            .buttonStyle(.plain)
            .help(Text("team.editor.avatar"))
            .accessibilityLabel(Text("team.editor.avatar"))
            HStack(spacing: 8) {
                Text(verbatim: member.name).font(.title2.weight(.semibold))
                MemberStatusBadge(status: status)
            }
            if !member.duty.isEmpty {
                Text(verbatim: member.duty).foregroundStyle(VeilTheme.chatInk).multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                Button {
                    opening = true
                    Task {
                        await window.openChat(with: member, host: host)
                        opening = false
                    }
                } label: {
                    Label("team.action.open_chat", systemImage: "bubble.left")
                }
                .buttonStyle(.borderedProminent)
                .tint(VeilTheme.chatAccent)
                .disabled(opening)
                .accessibilityIdentifier("members.openChat")

                Button(action: assignTask) {
                    Label("task.action.assign_member", systemImage: "checklist")
                }
                .buttonStyle(.bordered)
                .disabled(!host.isConnected)
                .accessibilityIdentifier("members.assignTask")

                Button("team.action.edit_member", action: edit)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("members.edit")

                Menu {
                    Button("team.action.duplicate_member", action: duplicate)
                    Button("team.action.view_all_tasks") {
                        window.openBoard(memberID: member.id)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 24, height: 20)
                }
                .menuStyle(.borderedButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("topbar.actions"))
                .accessibilityIdentifier("members.more")
            }
            .controlSize(.large)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 6)
    }

    private var currentTasksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("team.members.current_tasks").font(.headline)
                Spacer()
                Button("team.action.view_all_tasks") {
                    window.openBoard(memberID: member.id)
                }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(VeilTheme.accent)
            }
            if activeTasks.isEmpty {
                Text("team.members.no_active_tasks")
                    .font(.callout)
                    .foregroundStyle(VeilTheme.chatInk)
            } else {
                VStack(spacing: 8) {
                    ForEach(activeTasks, id: \.id) { task in
                        TaskCardView(task: task, compact: true) {
                            window.presentedTaskID = task.id
                        }
                    }
                }
            }
        }
    }

    private var recentDeliveriesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("team.members.recent_deliveries").font(.headline)
            if recentDeliveries.isEmpty {
                Text("team.members.no_deliveries")
                    .font(.callout)
                    .foregroundStyle(VeilTheme.chatInk)
            } else {
                VStack(spacing: 6) {
                    ForEach(recentDeliveries, id: \.id) { task in
                        Button {
                            window.presentedTaskID = task.id
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(TaskStageStyle.tint(for: task.stage))
                                    .frame(width: 7, height: 7)
                                Text(verbatim: task.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                if task.hasCurrentDelivery && task.currentDelivery.changeStats.files > 0 {
                                    Text(verbatim: "+\(task.currentDelivery.changeStats.additions) −\(task.currentDelivery.changeStats.deletions)")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(VeilTheme.secondaryText)
                                }
                                if task.hasCurrentDelivery && task.currentDelivery.evidenceLevel != .unspecified {
                                    Text(TaskStageStyle.evidenceLabel(task.currentDelivery.evidenceLevel))
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(TaskStageStyle.evidenceTint(task.currentDelivery.evidenceLevel))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(TaskStageStyle.evidenceTint(task.currentDelivery.evidenceLevel).opacity(0.12), in: Capsule())
                                }
                                Text(verbatim: TaskStageStyle.relativeTime(fromMs: task.deliveredAtMs > 0 ? task.deliveredAtMs : task.completedAtMs))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(VeilTheme.tertiaryText)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func runtimeConfigSection(provider: VPProviderInstance?) -> some View {
        let effective = member.effectiveCeiling == .unspecified ? member.ceiling : member.effectiveCeiling
        return VStack(alignment: .leading, spacing: 12) {
            Text("team.editor.runs_on").font(.headline)
            HStack(spacing: 9) {
                if let provider {
                    AgentLogo(provider.driver, size: 20)
                    Text(verbatim: VeilLabels.instance(provider))
                }
                Text(verbatim: VeilLabels.selectionModel(member.selection, in: provider, fallbackDriver: provider?.driver ?? ""))
                    .foregroundStyle(VeilTheme.chatInk)
                    .lineLimit(1)
                if let effort = member.selection.options["effort"], !effort.isEmpty {
                    Text(verbatim: "· \(effort)")
                        .font(.callout)
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer()
                Label {
                    Text(verbatim: VeilLabels.mode(effective))
                } icon: {
                    Image(systemName: "lock")
                }
                .help(Text("team.panel.ceiling"))
            }
            if provider?.isReady != true {
                HStack {
                    Label {
                        if let provider {
                            Text(verbatim: VeilLabels.providerState(provider))
                        } else {
                            Text("team.editor.no_agent")
                        }
                    } icon: { Image(systemName: "exclamationmark.triangle") }
                    .foregroundStyle(VeilTheme.warning)
                    Button("agents.title") { window.go(.agents) }
                        .buttonStyle(.link)
                }
            }
            if !member.fallbacks.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("team.members.fallbacks")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                    ForEach(Array(member.fallbacks.enumerated()), id: \.offset) { _, fallback in
                        let fbProvider = host.shell.providers[fallback.instanceID]
                        let fbCeiling = fbProvider.flatMap { TeamPlan.effectiveCeiling(member.ceiling, for: $0) }
                        HStack(spacing: 8) {
                            if let fbProvider {
                                AgentLogo(fbProvider.driver, size: 15)
                                Text(verbatim: VeilLabels.instance(fbProvider))
                                    .font(.callout)
                            }
                            Text(verbatim: VeilLabels.selectionModel(fallback, in: fbProvider, fallbackDriver: fbProvider?.driver ?? ""))
                                .font(.callout)
                                .foregroundStyle(VeilTheme.chatInk)
                                .lineLimit(1)
                            Spacer()
                            if let fbCeiling {
                                Text("team.editor.fallback_ceiling \(VeilLabels.mode(fbCeiling))")
                                    .font(.caption)
                                    .foregroundStyle(fbCeiling != member.ceiling ? VeilTheme.warning : VeilTheme.secondaryText)
                            } else {
                                Text("team.status.unavailable")
                                    .font(.caption)
                                    .foregroundStyle(VeilTheme.warning)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            if member.effectiveCeiling != .unspecified, member.effectiveCeiling != member.ceiling {
                Text("team.panel.ceiling_lowered \(VeilLabels.mode(member.effectiveCeiling))")
                    .foregroundStyle(VeilTheme.warning)
            }
            Text(member.canDelegate ? "team.panel.can_delegate" : "team.panel.cannot_delegate")
                .font(.callout)
                .foregroundStyle(VeilTheme.chatInk)
        }
    }

    private var handbookSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("team.panel.handbook").font(.headline)
            if member.handbook.isEmpty {
                Text("team.panel.no_handbook").foregroundStyle(VeilTheme.chatInk)
            } else {
                Text(verbatim: member.handbook)
                    .lineSpacing(5)
                    .textSelection(.enabled)
            }
        }
    }

    private func groupsSection(_ groups: [VPTeamChat]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("team.members.groups").font(.headline)
            if groups.isEmpty { Text("team.members.empty_groups").foregroundStyle(VeilTheme.chatInk) }
            ForEach(groups, id: \.id) { chat in
                Button { window.go(.chats(chatID: chat.id)) } label: {
                    HStack(spacing: 10) {
                        ChatGroupAvatar(chat: chat, size: 27)
                        Text(verbatim: chat.title)
                        if chat.leadMemberID == member.id {
                            Text("team.panel.lead").font(.callout).foregroundStyle(VeilTheme.chatAccent)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(VeilTheme.chatInk)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct MemberStatusBadge: View {
    let status: TeamPlan.MemberStatus

    private var label: LocalizedStringKey {
        switch status {
        case .idle: "team.status.idle"
        case .working: "team.status.working"
        case .needsYou: "team.status.needs_you"
        case .unavailable: "team.status.unavailable"
        }
    }

    private var tint: Color {
        switch status {
        case .idle: VeilTheme.tertiaryText
        case .working: VeilTheme.chatAccent
        case .needsYou: VeilTheme.warning
        case .unavailable: VeilTheme.danger
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
    }
}

extension VPTeamMember {
    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query) || duty.localizedCaseInsensitiveContains(query)
    }
}

struct MemberLine: View {
    let member: VPTeamMember
    var status: TeamPlan.MemberStatus = .idle
    var activeTasks: Int = 0

    init(member: VPTeamMember, status: TeamPlan.MemberStatus = .idle, activeTasks: Int = 0) {
        self.member = member
        self.status = status
        self.activeTasks = activeTasks
    }

    init(member: VPTeamMember, presence: TeamPlan.Presence) {
        self.member = member
        self.status = switch presence {
        case .idle: .idle
        case .working: .working
        case .needsYou: .needsYou
        }
        self.activeTasks = 0
    }

    private var statusLabel: LocalizedStringKey {
        switch status {
        case .idle: "team.status.idle"
        case .working: "team.status.working"
        case .needsYou: "team.status.needs_you"
        case .unavailable: "team.status.unavailable"
        }
    }

    private var statusColor: Color {
        switch status {
        case .idle: VeilTheme.chatInk
        case .working: VeilTheme.chatAccent
        case .needsYou: VeilTheme.warning
        case .unavailable: VeilTheme.danger
        }
    }

    var body: some View {
        HStack(spacing: 13) {
            MemberAvatarView(member.author, size: 32, active: status == .working)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: member.name).font(.system(size: 13.5, weight: .medium))
                    Spacer(minLength: 4)
                    if activeTasks > 0 {
                        Text("team.members.task_count \(activeTasks)")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 5, height: 5)
                    Text(statusLabel).foregroundStyle(statusColor)
                    if !member.duty.isEmpty {
                        Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                        Text(verbatim: member.duty).foregroundStyle(VeilTheme.chatInk)
                    }
                }
            }
            .lineLimit(1)
            .font(.system(size: 12))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .frame(height: 54)
        .contentShape(Rectangle())
    }
}
