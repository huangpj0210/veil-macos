import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MAC-04 / MAC-31: Reads live shell, task, and team state. Supports routes (including Home),
/// task & member search, task actions (New Task, Assign Task to Member, Open Next Awaiting Review),
/// and debounced full-text `thread.search` results.
struct CommandPalette: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    @State private var index = 0
    @State private var terminalTasks: [VPTaskSummary] = []
    @State private var searchHits: [VPThreadSearchMatch] = []
    @State private var searchHitsQuery = ""
    @FocusState private var focus: Bool

    private enum CommandIcon: View {
        case system(String)
        case rail(RailIcon)

        var body: some View {
            switch self {
            case .system(let name): Image(systemName: name)
            case .rail(let icon): icon.view().scaleEffect(0.75).frame(width: 15, height: 15)
            }
        }
    }

    private struct Command: Identifiable {
        let id: String
        let title: String
        let subtitle: String?
        let icon: CommandIcon
        let keywords: [String]
        let focusComposerAfterDismiss: Bool
        let perform: () -> Void

        init(
            _ id: String,
            _ title: String,
            _ icon: CommandIcon,
            subtitle: String? = nil,
            keywords: [String] = [],
            focusComposerAfterDismiss: Bool = false,
            perform: @escaping () -> Void
        ) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.icon = icon
            self.keywords = keywords
            self.focusComposerAfterDismiss = focusComposerAfterDismiss
            self.perform = perform
        }
    }

    private func projectDisplayName(for projectID: String) -> String? {
        guard !projectID.isEmpty, let project = host.shell.projects[projectID] else { return nil }
        let name = project.displayName(in: host.shell.projects).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private var allTasks: [VPTaskSummary] {
        var byID: [String: VPTaskSummary] = [:]
        for task in terminalTasks { byID[task.id] = task }
        for task in host.shell.tasks.values { byID[task.id] = task }
        return byID.values
            .filter { !$0.archived }
            .sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
    }

    private var earliestAwaitingReview: VPTaskSummary? {
        host.shell.tasks.values
            .filter { !$0.archived && $0.stage == .awaitingReview }
            .sorted { lhs, rhs in
                let lt = lhs.deliveredAtMs > 0 ? lhs.deliveredAtMs : lhs.updatedAtMs
                let rt = rhs.deliveredAtMs > 0 ? rhs.deliveredAtMs : rhs.updatedAtMs
                return (lt, lhs.id) < (rt, rhs.id)
            }
            .first
    }

    private var results: [Command] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmedQuery.split(whereSeparator: \.isWhitespace)
        func matches(_ fields: [String]) -> Bool {
            words.allSatisfy { word in
                let token = String(word)
                return fields.contains { $0.localizedCaseInsensitiveContains(token) }
            }
        }
        func matches(_ text: String) -> Bool {
            matches([text])
        }

        var actions: [Command] = [
            Command("home", String(localized: "menu.home"), .rail(.home)) { window.go(.home) },
            Command("new-task", String(localized: "palette.action.new_task"), .system("checklist"), focusComposerAfterDismiss: true) {
                window.openLaunchDraft(.task)
            },
            Command("new", String(localized: "menu.new_thread"), .system("square.and.pencil"), keywords: ["新线程", "New Thread"], focusComposerAfterDismiss: true) {
                window.beginNewThread(projectID: window.route.threadID.flatMap { host.shell.threads[$0]?.projectID })
            },
            Command("board", String(localized: "menu.board"), .rail(.board)) { window.go(.board) },
            Command("agents", String(localized: "palette.agents"), .rail(.agents)) { window.go(.agents) },
            Command("scheduled", String(localized: "menu.scheduled"), .rail(.scheduled)) { window.go(.scheduled) },
            Command("usage", String(localized: "palette.usage"), .rail(.usage)) { window.go(.usage) },
            Command("skills", String(localized: "library.skills"), .rail(.library(.skills)), keywords: ["skills", "技能"]) {
                window.go(.library(.skills))
            },
            Command("mcp", String(localized: "library.mcp"), .rail(.library(.mcp)), keywords: ["mcp"]) {
                window.go(.library(.mcp))
            },
            Command("settings", String(localized: "rail.settings"), .rail(.settings)) { openSettings() },
        ]
        if let nextReview = earliestAwaitingReview {
            actions.insert(Command(
                "next-review",
                String(localized: "palette.action.next_review"),
                .system("checkmark.seal"),
                subtitle: nextReview.title
            ) {
                window.presentedTaskID = nextReview.id
            }, at: 1)
        }
        if host.isConnected {
            actions.append(Command("chats", String(localized: "team.chats"), .rail(.chats)) { window.go(.chats(chatID: window.lastChatID)) })
            actions.append(Command("members", String(localized: "team.section.members"), .rail(.members)) { window.go(.members) })
        }
        if window.route.threadID != nil || window.route.isChats {
            actions.append(Command("find", String(localized: "menu.find"), .system("magnifyingglass")) { window.openFind() })
        }
        if let id = window.route.threadID {
            let tools: [InspectorTool] = [.changes, .files, .browser, .terminal, .subagents, .pipelines, .devices]
            for tool in tools {
                if tool == .pipelines && !host.isConnected || tool == .devices && !host.isConnected { continue }
                actions.append(Command("tool-\(tool)", tool.localizedTitle, .system(tool.icon)) { window.openTool(tool, for: id) })
            }
        }
        var rows = actions.filter { action in
            matches([action.title, action.subtitle ?? ""] + action.keywords)
        }

        // MAC-31: Search tasks by project & title -> jump directly to TaskDetailView.
        let matchingTasks = allTasks.filter { task in
            matches([task.title, projectDisplayName(for: task.projectID) ?? ""])
        }.prefix(25)
        for task in matchingTasks {
            let projectName = projectDisplayName(for: task.projectID)
            let assignee = TaskStageStyle.assigneeName(for: task, host: host)
            let stage = TaskStageStyle.localizedTitle(for: task.stage)
            rows.append(Command(
                "task-\(task.id)",
                task.title,
                .system("checklist"),
                subtitle: [projectName, assignee, stage].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            ) {
                window.presentedTaskID = task.id
            })
        }

        // MAC-31: Search members by name + "Assign Task to <Member>" action.
        if host.isConnected {
            let matchingMembers = host.team.members.filter { member in
                let assignLabel = String(localized: "palette.action.assign_to \(member.name)")
                return matches(member.name) || matches(member.duty) || matches(assignLabel)
            }.prefix(12)
            for member in matchingMembers {
                rows.append(Command(
                    "member-\(member.id)",
                    member.name,
                    .system("person.crop.circle"),
                    subtitle: member.duty.isEmpty ? nil : member.duty
                ) {
                    window.selectedMemberID = member.id
                    window.go(.members)
                })
                let assignTitle = String(localized: "palette.action.assign_to \(member.name)")
                if !trimmedQuery.isEmpty || matches(assignTitle) {
                    rows.append(Command("assign-\(member.id)", assignTitle, .system("person.badge.plus"), focusComposerAfterDismiss: true) {
                        window.launchDraft.assignMember(member.id)
                        window.openLaunchDraft()
                    })
                }
            }
        }

        // Keep chats separate from ordinary threads (MA-50).
        let titleThreads = TeamPlan.ordinary(host.shell.threads.values.filter { row in
            !row.id.isEmpty && row.lifecycle != .archived
                && matches([VeilLabels.title(row), projectDisplayName(for: row.projectID) ?? ""])
        }).sorted { $0.updatedAtMs > $1.updatedAtMs }
        var seenThreadIDs = Set<String>()
        for thread in titleThreads.prefix(30) {
            seenThreadIDs.insert(thread.id)
            rows.append(Command(
                "thread-\(thread.id)",
                VeilLabels.title(thread),
                .rail(.threads),
                subtitle: projectDisplayName(for: thread.projectID),
                focusComposerAfterDismiss: true
            ) { window.go(.thread(thread.id)) })
        }

        // MAC-31: Merge full-text `thread.search` results only when they belong to the current query.
        if !trimmedQuery.isEmpty, searchHitsQuery == trimmedQuery {
            for hit in searchHits where !hit.thread.id.isEmpty && !seenThreadIDs.contains(hit.thread.id) && !TeamPlan.isChat(hit.thread) {
                seenThreadIDs.insert(hit.thread.id)
                let projectName = projectDisplayName(for: hit.thread.projectID)
                let snippet = hit.excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
                let subtitle = [projectName, snippet.isEmpty ? nil : snippet]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                rows.append(Command(
                    "search-\(hit.thread.id)",
                    VeilLabels.title(hit.thread),
                    .system("doc.text.magnifyingglass"),
                    subtitle: subtitle.isEmpty ? nil : subtitle,
                    focusComposerAfterDismiss: true
                ) {
                    window.go(.thread(hit.thread.id))
                })
            }
        }

        if host.isConnected {
            let chats = host.team.model.chatsByID.values.filter { matches($0.title) }.sorted { $0.updatedAtMs > $1.updatedAtMs }.prefix(20)
            for chat in chats {
                rows.append(Command("chat-\(chat.id)", chat.title, .system(chat.kind == .group ? "number" : "bubble.left")) {
                    window.go(.chats(chatID: chat.id))
                })
            }
        }
        return rows
    }

    var body: some View {
        let rows = results
        let activeRowID = rows.indices.contains(index) ? rows[index].id : nil
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("palette.search", text: $query).textFieldStyle(.plain).font(.title3)
                    .focused($focus)
                    .onSubmit {
                        let currentRows = results
                        if currentRows.indices.contains(index) { invoke(currentRows[index]) }
                    }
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
                                let isSelected = index == i
                                let safeTitle = HiddenControlVisuals.visualize(row.title)
                                let safeSubtitle = row.subtitle.flatMap { $0.isEmpty ? nil : HiddenControlVisuals.visualize($0) }
                                let axLabel = safeSubtitle.map { "\(safeTitle), \($0)" } ?? safeTitle
                                Button { invoke(row) } label: {
                                    HStack(spacing: 10) {
                                        row.icon.frame(width: 24)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: safeTitle).lineLimit(1)
                                            if let safeSubtitle {
                                                Text(verbatim: safeSubtitle)
                                                    .font(.system(size: 11.5))
                                                    .foregroundStyle(VeilTheme.secondaryText)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        if isSelected { Image(systemName: "return").accessibilityHidden(true) }
                                    }
                                    .padding(8)
                                    .background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text(verbatim: axLabel))
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                                .accessibilityRemoveTraits(isSelected ? [] : .isSelected)
                                .id(row.id)
                            }
                        }.padding(8)
                    }
                    .onChange(of: activeRowID) { _, id in
                        guard let id else { return }
                        scroll.scrollTo(id)
                    }
                }
            }
        }
        .frame(width: 560, height: 420)
        .onAppear { focus = true }
        .onChange(of: query) { oldValue, newValue in
            let oldKey = oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let newKey = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if oldKey != newKey {
                index = 0
                if searchHitsQuery != newKey {
                    searchHits = []
                    searchHitsQuery = ""
                }
            }
        }
        .onChange(of: rows.count) { _, count in index = min(index, max(0, count - 1)) }
        .task {
            guard host.isConnected else { return }
            if let resp = await host.listTasks(VPTaskListRequest.with { $0.onlyTerminal = true; $0.limit = 40 }) {
                terminalTasks = resp.tasks
            }
        }
        .task(id: "\(host.isConnected)|\(query.trimmingCharacters(in: .whitespacesAndNewlines))") {
            let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard host.isConnected, !key.isEmpty, key.utf8.count <= 512 else {
                searchHits = []
                searchHitsQuery = ""
                return
            }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            let response: VPThreadSearchResponse? = await host.call(.threadSearch, VPThreadSearchRequest.with { $0.query = key })
            guard !Task.isCancelled, query.trimmingCharacters(in: .whitespacesAndNewlines) == key else { return }
            searchHits = response?.matches ?? []
            searchHitsQuery = key
        }
    }

    private func invoke(_ command: Command) {
        if command.focusComposerAfterDismiss {
            window.scheduleComposerFocusAfterCommandsDismiss()
        }
        dismiss()
        command.perform()
    }
}
