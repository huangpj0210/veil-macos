import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// A conversation list, independent of the global member directory.
struct TeamSidebar: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let selectedChatID: String?
    var startChat: () -> Void
    var showSheet: (TeamSheet) -> Void
    var resetChat: (VPTeamChat) -> Void
    var deleteChat: (VPTeamChat) -> Void
    @State private var query = ""
    @State private var groupsOpen = true
    @State private var directsOpen = true

    var body: some View {
        let chats = host.team.model.chatsByID.values.filter { chat in
            query.isEmpty || chat.title.localizedCaseInsensitiveContains(query)
                || chat.memberIds.contains { host.team.member(id: $0)?.matches(query) == true }
        }
        let rows = TeamPlan.chatRows(chats, threads: host.shell.threads, lastSeenAtMs: TeamSeen.shared.lastSeen)
        VStack(alignment: .leading, spacing: 0) {
            DirectoryHeader(title: "team.chats", search: "team.search.chats", add: "team.chats.start",
                            addIcon: "plus.bubble", query: $query) {
                if host.team.members.isEmpty { window.go(.members) } else { startChat() }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    section("team.section.groups", rows: rows.filter { $0.chat.kind == .group }, isOpen: $groupsOpen)
                    section("team.section.direct", rows: rows.filter { $0.chat.kind == .direct }, isOpen: $directsOpen)
                    if rows.isEmpty, !query.isEmpty {
                        Text("team.search.empty").font(.callout).foregroundStyle(VeilTheme.chatInk).padding()
                    }
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 12)
            }
        }
        .frame(maxHeight: .infinity)
        .background(VeilTheme.chatSidebar)
        .overlay(alignment: .trailing) { Divider() }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, rows: [TeamPlan.ChatRow], isOpen: Binding<Bool>) -> some View {
        if !rows.isEmpty {
            Button { isOpen.wrappedValue.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: isOpen.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .medium)).frame(width: 10)
                    Text(title).font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(VeilTheme.chatInk)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, rows.first?.chat.kind == .direct && !host.team.groups.isEmpty ? 12 : 0)
            if isOpen.wrappedValue {
                ForEach(rows) { row in
                    Button { window.go(.chats(chatID: row.id)) } label: {
                        ChatListLabel(row: row, selected: row.id == selectedChatID)
                    }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                    .accessibilityIdentifier("team.chat.\(row.id)")
                    .accessibilityAddTraits(row.id == selectedChatID ? .isSelected : [])
                    .contextMenu { actions(row) }
                }
            }
        }
    }

    @ViewBuilder private func actions(_ row: TeamPlan.ChatRow) -> some View {
        if let thread = row.thread {
            Button(thread.pinned ? "team.action.unpin" : "team.action.pin") {
                Task { await host.setLifecycle(thread: thread.id, pinned: !thread.pinned, fallbackSummary: thread) }
            }
        }
        Button(row.chat.muted ? "team.action.unmute" : "team.action.mute") {
            var next = row.chat
            next.muted.toggle()
            Task { _ = await host.update(chat: next) }
        }
        Divider()
        if row.chat.kind == .group {
            Button("team.action.group_settings") { showSheet(.groupSettings(row.chat)) }
        }
        Button("team.action.reset") { resetChat(row.chat) }
        Divider()
        Button("team.action.delete_chat", role: .destructive) { deleteChat(row.chat) }
    }
}

private struct ChatListLabel: View {
    @Environment(HostStore.self) private var host
    let row: TeamPlan.ChatRow
    let selected: Bool

    private var member: VPTeamMember? { host.team.member(id: row.chat.memberID) }
    /// The host keeps each chat's latest message, so a row reads no timeline.
    private var current: TeamPlan.Preview? { TeamPlan.preview(of: row.chat) }

    private var subtitle: String {
        if row.presence != .needsYou, let label = row.taskActivity.progressLabel,
           row.taskActivity.attention > 0 || row.taskActivity.active > 0 {
            return label
        }
        switch row.presence {
        case .needsYou: return String(localized: "team.status.needs_you")
        case .working where !selected: return String(localized: "team.status.working")
        case .idle, .working: break
        }
        if let current {
            let name = current.memberID.map { host.team.name(ofMember: $0) } ?? String(localized: "team.chat.you")
            return name.isEmpty ? current.text : String(localized: "team.chat.preview \(name) \(current.text)")
        }
        return member?.duty ?? String(localized: "team.member_count \(row.chat.memberIds.count + 1)")
    }

    var body: some View {
        HStack(spacing: 10) {
            avatar.frame(width: 39)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(verbatim: member?.name ?? row.chat.title)
                        .font(.system(size: 13.5, weight: row.unread ? .semibold : .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    if row.pinned { Image(systemName: "pin.fill").font(.caption2) }
                    if row.chat.muted { Image(systemName: "bell.slash").font(.caption2) }
                    Spacer(minLength: 2)
                    ChatStamp(ms: current?.atMs ?? row.activityMs, compact: true)
                        .fixedSize()
                }
                HStack(spacing: 5) {
                    Text(verbatim: subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(row.presence == .needsYou || row.taskActivity.attention > 0 ? VeilTheme.warning :
                            row.taskActivity.active > 0 || (!selected && row.presence == .working) ? VeilTheme.chatAccent : row.unread ? VeilTheme.primaryText : VeilTheme.chatInk)
                    Spacer(minLength: 0)
                    if row.unread && !selected {
                        Circle().fill(row.chat.muted ? VeilTheme.chatInk : VeilTheme.chatAccent)
                            .frame(width: 9, height: 9).accessibilityLabel(Text("team.unread"))
                    }
                }
            }
            .lineLimit(1)
            .foregroundStyle(VeilTheme.chatInk)
        }
        .padding(.leading, 7)
        .padding(.trailing, 11)
        .frame(height: 54)
        .background(selected ? VeilTheme.chatSelected : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var avatar: some View {
        if let member {
            MemberAvatarView(member.author, size: 32, active: row.presence == .working)
        } else {
            ChatGroupAvatar(chat: row.chat, size: 39, activeID: row.presence == .working ? row.thread?.memberID : nil)
        }
    }
}

struct ChatGroupAvatar: View {
    @Environment(HostStore.self) private var host
    let chat: VPTeamChat
    let size: CGFloat
    var activeID: String? = nil

    var body: some View {
        let roster = chat.memberIds.compactMap { host.team.member(id: $0) }.prefix(2)
        if roster.isEmpty {
            GroupAvatar(size: size)
        } else {
            let diameter = roster.count == 1 ? size : size * 0.7
            HStack(spacing: -size * 0.4) {
                ForEach(roster, id: \.id) { member in
                    MemberAvatarView(member.author, size: diameter * 0.82, active: activeID == member.id)
                        .frame(width: diameter, height: diameter)
                        .background(VeilTheme.background, in: Circle())
                }
            }
        }
    }
}

struct GroupAvatar: View {
    let size: CGFloat
    var body: some View {
        Image(systemName: "number")
            .font(.system(size: size * 0.39, weight: .regular))
            .foregroundStyle(VeilTheme.chatInk)
            .frame(width: size, height: size)
            .background(VeilTheme.chatReceived, in: Circle())
            .accessibilityHidden(true)
    }
}

struct ChatStamp: View {
    let ms: Int64
    var compact = false

    var body: some View {
        if ms > 0 {
            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
            Text(verbatim: stamp(date))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(VeilTheme.chatInk)
                .help(Text(date, format: .dateTime.month().day().hour().minute()))
        }
    }

    private func stamp(_ date: Date) -> String {
        if !compact || Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDate(date, equalTo: Date(), toGranularity: .weekOfYear) { return date.formatted(.dateTime.weekday(.abbreviated)) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct DirectoryHeader: View {
    let title: LocalizedStringKey
    let search: LocalizedStringKey
    let add: LocalizedStringKey
    let addIcon: String
    @Binding var query: String
    let action: () -> Void
    @State private var searching = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                circleButton("magnifyingglass", search, active: searching) {
                    searching.toggle()
                    if !searching { query = "" }
                }
                circleButton(addIcon, add, action: action)
            }
            .frame(height: 56)
            if searching {
                DirectorySearch(text: $query, title: search)
                    .padding(.bottom, 10)
                    .onExitCommand { query = ""; searching = false }
            }
        }
        .padding(.horizontal, 15)
    }

    private func circleButton(_ symbol: String, _ label: LocalizedStringKey, active: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(active ? VeilTheme.chatAccent : VeilTheme.chatInk)
                .frame(width: 33, height: 33)
                .background(active ? VeilTheme.chatSelected : VeilTheme.background, in: Circle())
                .overlay(Circle().strokeBorder(VeilTheme.border))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(Text(label))
        .accessibilityLabel(Text(label))
    }
}

struct DirectorySearch: View {
    @Binding var text: String
    let title: LocalizedStringKey
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(VeilTheme.chatInk)
            TextField(title, text: $text).textFieldStyle(.plain).focused($focused)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("picker.search.clear"))
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(VeilTheme.chatReceived, in: Capsule())
        .onAppear { focused = true }
    }
}
