import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MA-50. Browsing a profile never creates a chat. Profiles belong to the
/// whole host, so a member's group links are visible even before a first DM.
struct MembersPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var editor: MemberEditorTarget?
    @State private var query = ""

    var body: some View {
        let rows = TeamPlan.memberRows(host.team.members.filter { $0.matches(query) },
                                       model: host.team.model, threads: host.shell.threads,
                                       lastSeenAtMs: TeamSeen.shared.lastSeen)
        let selected = rows.first { $0.id == window.selectedMemberID } ?? rows.first
        VStack(spacing: 0) {
            TopBar { EmptyView() } trailing: { EmptyView() }
                .background(VeilTheme.chatSidebar)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    DirectoryHeader(title: "team.section.members", search: "team.search.members", add: "team.action.new_member",
                                    query: $query, action: { editor = .create })
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(rows) { row in
                                Button {
                                    window.selectedMemberID = row.id
                                } label: {
                                    MemberLine(member: row.member, presence: row.presence)
                                        .background(selected?.id == row.id ? VeilTheme.chatSelected : .clear,
                                                    in: RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                                .accessibilityIdentifier("members.profile.\(row.id)")
                                .accessibilityAddTraits(selected?.id == row.id ? .isSelected : [])
                                .contextMenu {
                                    Button("team.action.open_chat") { Task { await window.openChat(with: row.member, host: host) } }
                                    Button("team.action.edit_member") { editor = .edit(row.member) }
                                }
                            }
                        }
                        .padding(.horizontal, 9)
                    }
                }
                .frame(width: 280)
                .background(VeilTheme.chatSidebar)
                .overlay(alignment: .trailing) { Divider() }
                if !host.team.hasSnapshot {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let selected {
                    MemberProfile(member: selected.member, presence: selected.presence) { editor = .edit(selected.member) }
                        .id(selected.id)
                } else if host.team.members.isEmpty {
                    EmptyMembers { editor = .create }
                } else {
                    ContentUnavailableView("team.search.empty", systemImage: "magnifyingglass")
                }
            }
        }
        .sheet(item: $editor) { target in
            MemberEditor(target: target, members: host.team.members) { saved in
                query = ""
                window.selectedMemberID = saved.id
            }
        }
    }
}

private struct MemberProfile: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let member: VPTeamMember
    let presence: TeamPlan.Presence
    let edit: () -> Void
    @State private var opening = false

    var body: some View {
        let groups = host.team.groups.filter { $0.memberIds.contains(member.id) }
        let provider = host.shell.providers[member.selection.instanceID]
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(spacing: 9) {
                    Button(action: edit) {
                        MemberAvatarView(member.author, size: 86, active: presence == .working)
                    }
                    .buttonStyle(.plain)
                    .help(Text("team.editor.avatar"))
                    .accessibilityLabel(Text("team.editor.avatar"))
                    Text(verbatim: member.name).font(.title2.weight(.semibold))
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
                        Button("team.action.edit_member", action: edit)
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("members.edit")
                    }
                    .controlSize(.large)
                    .padding(.top, 6)
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 6)
                VStack(alignment: .leading, spacing: 13) {
                    Text("team.editor.runs_on").font(.headline)
                    HStack(spacing: 9) {
                        if let provider {
                            AgentLogo(provider.driver, size: 20)
                            Text(verbatim: VeilLabels.instance(provider))
                        }
                        Text(verbatim: VeilLabels.selectionModel(member.selection, in: provider, fallbackDriver: provider?.driver ?? ""))
                            .foregroundStyle(VeilTheme.chatInk)
                            .lineLimit(1)
                        Spacer()
                        Label {
                            Text(verbatim: VeilLabels.mode(member.effectiveCeiling == .unspecified ? member.ceiling : member.effectiveCeiling))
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
                    if member.effectiveCeiling != .unspecified, member.effectiveCeiling != member.ceiling {
                        Text("team.panel.ceiling_lowered \(VeilLabels.mode(member.effectiveCeiling))")
                            .foregroundStyle(VeilTheme.warning)
                    }
                    Text(member.canDelegate ? "team.panel.can_delegate" : "team.panel.cannot_delegate")
                        .font(.callout)
                        .foregroundStyle(VeilTheme.chatInk)
                }
                Divider()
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
                Divider()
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
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 48)
            .padding(.vertical, 34)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(VeilTheme.primaryText)
    }
}

extension VPTeamMember {
    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query) || duty.localizedCaseInsensitiveContains(query)
    }
}

struct MemberLine: View {
    let member: VPTeamMember
    var presence: TeamPlan.Presence = .idle

    var body: some View {
        HStack(spacing: 13) {
            MemberAvatarView(member.author, size: 32, active: presence == .working)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: member.name).font(.system(size: 13.5, weight: .medium))
                if presence == .idle {
                    Text(verbatim: member.duty).foregroundStyle(VeilTheme.chatInk)
                } else {
                    Text(presence == .working ? "team.status.working" : "team.status.needs_you")
                        .foregroundStyle(presence == .working ? VeilTheme.chatAccent : VeilTheme.warning)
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

struct EmptyMembers: View {
    @Environment(HostStore.self) private var host
    var startingChat = false
    var newMember: () -> Void
    @State private var creating = false

    private var canPreset: Bool {
        host.isConnected && host.team.hasSnapshot && !TeamPlan.teamAgents(Array(host.shell.providers.values)).isEmpty
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                ForEach(TeamPresets.all, id: \.glyph) { preset in
                    MemberAvatarView(MessageAuthor(name: "", glyph: preset.glyph, color: preset.color), size: 48)
                }
            }
            .padding(.bottom, 8)
            Text(startingChat ? "team.chats.start" : "team.welcome.title").font(.title2.weight(.semibold))
            Text(startingChat ? "team.chats.no_members" : "team.welcome.body")
                .foregroundStyle(VeilTheme.chatInk)
                .lineSpacing(4)
            let addTitle: LocalizedStringKey = startingChat ? "team.chats.go_members" : "team.action.new_member"
            HStack(spacing: 10) {
                if canPreset {
                    Button("team.welcome.preset", action: createPresets)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("team.welcome.preset")
                    Button(addTitle, action: newMember).buttonStyle(.bordered)
                } else {
                    Button(addTitle, action: newMember).buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.large)
            .padding(.top, 6)
            if canPreset { Text("team.welcome.preset_explain").font(.callout).foregroundStyle(VeilTheme.chatInk) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 385)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(creating || !host.team.hasSnapshot)
    }

    private func createPresets() {
        guard !creating, host.team.members.isEmpty else { return }
        creating = true
        Task {
            defer { creating = false }
            do {
                try await host.createPresetTeam()
            } catch let error as VPRemoteError {
                host.presentedError = error.error
            } catch {
                host.presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
            }
        }
    }
}
