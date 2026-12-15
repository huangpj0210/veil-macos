import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// When the user last looked at each chat (MA-50). Kept on this Mac only:
/// whether a chat has news is for this user, on this device.
@MainActor @Observable
final class TeamSeen {
    static let shared = TeamSeen()
    private static let storageKey = "team.lastSeen"
    private var seen: [String: Double]
    private let defaults = UserDefaults.standard

    private init() {
        seen = defaults.dictionary(forKey: Self.storageKey) as? [String: Double] ?? [:]
    }

    func lastSeen(_ chatID: String) -> Int64 {
        Int64(((seen[chatID] ?? 0) * 1000).rounded())
    }

    func markSeen(_ chatID: String, through completion: Int64) {
        guard completion > lastSeen(chatID) else { return }
        seen[chatID] = Double(completion) / 1000
        defaults.set(seen, forKey: Self.storageKey)
    }
}

/// MA-50. Only conversations live here. A task displaces the inspector so it
/// never competes with the message column at the minimum window width.
struct ChatsPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let chatID: String?
    @State private var notes = TeamNoteSessions()
    @State private var memberEditor: MemberEditorTarget?
    @State private var sheet: TeamSheet?
    @State private var resetting: VPTeamChat?
    @State private var deletingChat: VPTeamChat?
    @State private var choosing = false

    private func openTask(_ threadID: String) {
        guard let task = host.shell.threads[threadID], !task.parentThreadID.isEmpty else { return }
        window.chatTasks[task.parentThreadID] = threadID
    }

    var body: some View {
        let chat = host.team.model.selectedChat(id: chatID)
        let thread = chat.flatMap { host.shell.threads[$0.id] }
        VStack(spacing: 0) {
            TopBar {
                EmptyView()
            } trailing: {
                if let thread {
                    Menu { ThreadActions(thread: thread) } label: {
                        Image(systemName: "ellipsis").frame(width: 26, height: 26)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(HoverHighlightStyle())
                    .fixedSize()
                    .help(Text("topbar.actions"))
                    .accessibilityLabel(Text("topbar.actions"))
                    .accessibilityIdentifier("thread.actions")
                }
            }
            .background(VeilTheme.chatSidebar)
            GeometryReader { geometry in
                let width = geometry.size.width
                let taskID = chat.flatMap { TeamPlan.visibleTask(window.chatTasks[$0.id], chatID: $0.id, threads: host.shell.threads) }
                let split = taskID != nil
                let preferredListWidth = min(280, max(226, width * 0.226))
                let panelVisible = chat.map { chat in
                    window.chatPanels[chat.id] ?? defaultPanelVisible(chat, width: width)
                } ?? false
                let detailsWidth = !split && panelVisible && chat != nil ? min(360, max(300, width * 0.288)) : 0
                // Keep the conversation readable when the inspector opens in a compact window.
                let hideList = split ? width < 1050 : detailsWidth > 0 && width - detailsWidth - preferredListWidth < 365
                let listWidth = hideList ? 0 : preferredListWidth
                let available = width - listWidth - detailsWidth
                let columns = WorkspaceColumns(width: split ? available / 2 : available, sidebar: nil, inspector: .hidden)
                HStack(spacing: 0) {
                    if listWidth > 0 {
                        TeamSidebar(selectedChatID: chat?.id, startChat: { choosing = true }, showSheet: { sheet = $0 },
                                    resetChat: { resetting = $0 }, deleteChat: { deletingChat = $0 })
                            .frame(width: listWidth)
                    }
                    if let chat {
                        if split, let taskID {
                            HSplitView {
                                conversation(chat, columns: columns, panelVisible: panelVisible)
                                    .frame(minWidth: 365)
                                TeamTaskPane(threadID: taskID, columns: columns, selectTask: openTask, close: { window.chatTasks[chat.id] = nil })
                                    .frame(minWidth: 360, idealWidth: 490, maxWidth: 720)
                            }
                        } else {
                            conversation(chat, columns: columns, panelVisible: panelVisible)
                            if detailsWidth > 0 {
                                TeamRightPanel(chat: chat, notes: notes, editMember: { memberEditor = .edit($0) },
                                               showSettings: { sheet = .groupSettings(chat) },
                                               editRule: { sheet = .rule(chat: chat, target: $0) }, openTask: openTask,
                                               closePanel: { window.chatPanels[chat.id] = false })
                                    .frame(width: detailsWidth)
                                    .overlay(alignment: .leading) { Divider() }
                            }
                        }
                    } else if host.team.members.isEmpty {
                        EmptyMembers(startingChat: true) { window.go(.members) }
                    } else {
                        ChatWelcome(startDirect: { choosing = true }, startGroup: { sheet = .newGroup })
                    }
                }
            }
        }
        .background(VeilTheme.background)
        .onChange(of: chat?.id, initial: true) {
            if let chat { window.lastChatID = chat.id }
        }
        .sheet(isPresented: $choosing) { NewChatPicker() }
        .sheet(item: $memberEditor) { MemberEditor(target: $0, members: host.team.members) }
        .sheet(item: $sheet) { TeamSheetView(target: $0) }
        .confirmationDialog("team.reset.title", isPresented: Binding(get: { resetting != nil }, set: { if !$0 { resetting = nil } }),
                            titleVisibility: .visible) {
            Button("team.reset.confirm") {
                guard let chat = resetting else { return }
                Task { _ = await host.reset(chatID: chat.id) }
            }
        } message: {
            Text("team.reset.message")
        }
        .confirmationDialog("team.chat.delete.title", isPresented: Binding(get: { deletingChat != nil }, set: { if !$0 { deletingChat = nil } }),
                            titleVisibility: .visible) {
            Button("team.chat.delete.confirm", role: .destructive) {
                guard let deleted = deletingChat else { return }
                Task {
                    if await host.delete(chatID: deleted.id), chat?.id == deleted.id { window.go(.chats(chatID: nil)) }
                }
            }
        } message: {
            Text("team.chat.delete.message")
        }
    }

    private func defaultPanelVisible(_ chat: VPTeamChat, width: CGFloat) -> Bool {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "VeilTeamTab") != nil { return true }
        #endif
        return width >= 1050 && host.shell.threads.values.contains {
            $0.parentThreadID == chat.id && !$0.isQuestion && TeamPlan.taskColumn(of: $0) != nil
        }
    }

    private func conversation(_ chat: VPTeamChat, columns: WorkspaceColumns, panelVisible: Bool) -> some View {
        let taskID = TeamPlan.visibleTask(window.chatTasks[chat.id], chatID: chat.id, threads: host.shell.threads)
        return VStack(spacing: 0) {
            ChatHeader(chat: chat, showsDetails: panelVisible && taskID == nil) {
                if taskID != nil {
                    window.chatTasks[chat.id] = nil
                    window.chatPanels[chat.id] = true
                } else {
                    window.chatPanels[chat.id] = !panelVisible
                }
            }
            if host.isConnected, host.shell.hasSnapshot, host.shell.threads[chat.id] == nil {
                Button("thread.action.reopen") {
                    Task { await host.setLifecycle(thread: chat.id, lifecycle: .active, recordUndo: false) }
                }
            }
            ThreadPage(store: host.threadStore(for: chat.id), columns: columns, chat: chat, openTask: openTask)
                .id(chat.id)
        }
    }
}

extension WindowModel {
    func openChat(with member: VPTeamMember, host: HostStore) async {
        if let chat = host.team.model.directChat(memberID: member.id) {
            go(.chats(chatID: chat.id))
        } else if let result = await host.openDirectChat(memberID: member.id) {
            go(.chats(chatID: result.threadID))
        }
    }
}

private struct ChatWelcome: View {
    @Environment(HostStore.self) private var host
    let startDirect: () -> Void
    let startGroup: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            let members = Array(host.team.members.prefix(3))
            HStack(spacing: -8) {
                ForEach(members, id: \.id) { member in
                    let featured = members.count == 3 && member.id == members[1].id
                    MemberAvatarView(member.author, size: featured || members.count == 1 ? 68 : 56)
                        .padding(4)
                        .background(VeilTheme.background, in: Circle())
                        .offset(y: featured ? -7 : 0)
                        .zIndex(featured ? 1 : 0)
                }
            }
            .accessibilityHidden(true)
            .padding(.bottom, 18)

            Text("team.chats.start")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text("team.chats.pick")
                .font(.system(size: 14))
                .foregroundStyle(VeilTheme.chatInk)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 9)
                .padding(.bottom, 26)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions }
                VStack(spacing: 10) { actions }
            }
        }
        .frame(maxWidth: 430)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var actions: some View {
        Button(action: startDirect) {
            Label("team.section.direct", systemImage: "bubble.left.fill")
        }
        .buttonStyle(ChatActionStyle(primary: true))
        Button(action: startGroup) {
            Label("team.action.new_group", systemImage: "person.2.fill")
        }
        .buttonStyle(ChatActionStyle(primary: false))
    }
}

private struct ChatActionStyle: ButtonStyle {
    let primary: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 18)
            .frame(minWidth: 132, minHeight: 42)
            .foregroundStyle(primary ? Color.white : VeilTheme.primaryText)
            .background(primary ? VeilTheme.chatSent : VeilTheme.chatReceived,
                        in: RoundedRectangle(cornerRadius: 11))
            .brightness(configuration.isPressed ? -0.08 : hovered ? 0.06 : 0)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

private struct NewChatPicker: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @State private var makingGroup = false
    @State private var query = ""
    @State private var opening = false

    var body: some View {
        if makingGroup {
            GroupEditor(chat: nil)
        } else {
            directory
        }
    }

    private var directory: some View {
        VStack(spacing: 14) {
            HStack {
                Text("team.chats.start").font(.title3.weight(.semibold))
                Spacer()
                ChromeButton("xmark", help: "orchestration.cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            DirectorySearch(text: $query, title: "team.search.members")
            Button { makingGroup = true } label: {
                Label("team.action.new_group", systemImage: "person.2.badge.plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(VeilTheme.chatAccent)
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(host.team.members.filter { $0.matches(query) }, id: \.id) { member in
                        Button {
                            opening = true
                            Task {
                                await window.openChat(with: member, host: host)
                                dismiss()
                            }
                        } label: {
                            MemberLine(member: member)
                        }
                        .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                    }
                    if !host.team.members.contains(where: { $0.matches(query) }) { Text("team.search.empty") }
                }
            }
        }
        .padding(20)
        .frame(width: 390, height: 450)
        .disabled(opening)
    }
}
