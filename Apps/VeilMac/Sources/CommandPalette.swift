import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Reads live shell state. The action set and navigation are scoped to the
/// invoking window, including in a multi-window session.
struct CommandPalette: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focus: Bool

    private struct Command: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let perform: () -> Void

        init(_ id: String, _ title: String, _ symbol: String, perform: @escaping () -> Void) {
            self.id = id
            self.title = title
            self.symbol = symbol
            self.perform = perform
        }
    }

    private var results: [Command] {
        let words = query.split(whereSeparator: \.isWhitespace)
        func matches(_ text: String) -> Bool {
            words.allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
        }
        var actions = [
            Command("new", String(localized: "menu.new_thread"), "square.and.pencil") {
                window.go(.newThread(projectID: window.route.threadID.flatMap { host.shell.threads[$0]?.projectID }))
            },
            Command("board", String(localized: "menu.board"), "rectangle.3.group") { window.go(.board) },
            Command("agents", String(localized: "palette.agents"), "person.2") { window.go(.agents) },
            Command("scheduled", String(localized: "menu.scheduled"), "calendar") { window.go(.scheduled) },
            Command("usage", String(localized: "palette.usage"), "chart.bar") { window.go(.usage) },
            Command("settings", String(localized: "rail.settings"), "gear") { openSettings() }
        ]
        if host.isConnected {
            actions.append(Command("chats", String(localized: "team.chats"), "bubble.left") { window.go(.chats(chatID: window.lastChatID)) })
            actions.append(Command("members", String(localized: "team.section.members"), "person") { window.go(.members) })
        }
        if window.route.threadID != nil || window.route.isChats {
            actions.append(Command("find", String(localized: "menu.find"), "magnifyingglass") { window.openFind() })
        }
        if let id = window.route.threadID {
            let tools: [InspectorTool] = [.changes, .files, .browser, .terminal, .subagents, .pipelines, .devices]
            for tool in tools {
                if tool == .pipelines && !host.isConnected || tool == .devices && !host.isConnected { continue }
                actions.append(Command("tool-\(tool)", tool.localizedTitle, tool.icon) { window.openTool(tool, for: id) })
            }
        }
        var rows = actions.filter { matches($0.title) }
        // Keep chats separate from ordinary threads (MA-50).
        let threads = TeamPlan.ordinary(host.shell.threads.values.filter { row in
            !row.id.isEmpty && row.lifecycle != .archived && matches(VeilLabels.title(row))
        }).sorted { $0.updatedAtMs > $1.updatedAtMs }
        for thread in threads.prefix(40) {
            rows.append(Command(thread.id, VeilLabels.title(thread), "bubble.left") { window.go(.thread(thread.id)) })
        }
        if host.isConnected {
            let chats = host.team.model.chatsByID.values.filter { matches($0.title) }.sorted { $0.updatedAtMs > $1.updatedAtMs }.prefix(20)
            for chat in chats {
                rows.append(Command(chat.id, chat.title, chat.kind == .group ? "number" : "person") { window.go(.chats(chatID: chat.id)) })
            }
        }
        return rows
    }

    var body: some View {
        let rows = results
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("palette.search", text: $query).textFieldStyle(.plain).font(.title3)
                    .focused($focus)
                    .onSubmit { if rows.indices.contains(index) { invoke(rows[index]) } }
                    .onKeyPress(.upArrow) { index = max(0, index - 1); return .handled }
                    .onKeyPress(.downArrow) { index = max(0, min(rows.count - 1, index + 1)); return .handled }
                Button("palette.close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            if rows.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                                Button { invoke(row) } label: {
                                    HStack {
                                        Image(systemName: row.symbol).frame(width: 24)
                                        Text(verbatim: HiddenControlVisuals.visualize(row.title)).lineLimit(1)
                                        Spacer()
                                        if index == i { Image(systemName: "return").accessibilityHidden(true) }
                                    }
                                    .padding(8)
                                    .background(index == i ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(index == i ? .isSelected : [])
                                .id(i)
                            }
                        }.padding(8)
                    }
                    .onChange(of: index) { _, value in scroll.scrollTo(value) }
                }
            }
        }
        .frame(width: 550, height: 395)
        .onAppear { focus = true }
        .onChange(of: query) { _, _ in index = 0 }
        .onChange(of: rows.count) { _, count in index = min(index, max(0, count - 1)) }
    }

    private func invoke(_ command: Command) {
        dismiss()
        command.perform()
    }
}
