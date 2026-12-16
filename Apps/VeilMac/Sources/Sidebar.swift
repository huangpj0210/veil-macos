import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The left column: a top bar under the traffic lights, the icon rail and the
/// thread list. Resizable at its trailing edge.
struct LeftPane: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.windowChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let columns: WorkspaceColumns

    private var inDirectory: Bool { window.route.isChats || window.route == .members }

    var body: some View {
        @Bindable var window = window
        let showsList = window.showsSidebarList
        VStack(spacing: 0) {
            if showsList {
                HStack(spacing: 2) {
                    Color.clear.frame(width: max(0, chrome.leadingInset - 8), height: 1)
                    ChromeButton("sidebar.left", help: "sidebar.toggle") {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { window.sidebarVisible = false }
                    }
                    Spacer(minLength: 0)
                    ChromeButton("chevron.left", help: "nav.back") { window.goBack() }.disabled(!window.canGoBack)
                    ChromeButton("chevron.right", help: "nav.forward") { window.goForward() }.disabled(!window.canGoForward)
                }
                .padding(.horizontal, 8)
                .frame(height: chrome.barHeight)
                .background(WindowDragArea())
                .background(VeilTheme.sidebar)
            } else {
                WindowDragArea()
                    .frame(height: chrome.barHeight)
                    .background(inDirectory ? VeilTheme.chatSidebar : VeilTheme.background)
            }

            HStack(alignment: .top, spacing: 0) {
                Rail(showsSeparator: showsList)
                    .zIndex(1)
                if showsList {
                    SidebarList()
                }
            }
            .background(inDirectory ? VeilTheme.chatSidebar : VeilTheme.sidebar)
        }
        .frame(width: VeilTheme.Metrics.railWidth + (showsList ? columns.sidebarWidth : 0))
        .clipped()
        .overlay(alignment: .trailing) {
            if showsList {
                ResizeHandle(
                    width: $window.sidebarWidth,
                    range: columns.sidebarRange
                )
                .offset(x: 3)
            } else {
                Rectangle()
                    .fill(VeilTheme.separator)
                    .frame(width: 1)
                    .padding(.top, chrome.barHeight)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Rail

enum NavigationSymbol {
    static let home = "house"
    static let threads = "square.stack.3d.up"
    static let chats = "bubble.left.and.bubble.right"
    static let members = "person.2"
    static let board = "rectangle.3.group"
    static let scheduled = "alarm"
    static let usage = "chart.bar"
    static let settings = "gearshape"
}

struct Rail: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    var showsSeparator = true

    var body: some View {
        let needsYouDot = host.shell.counts.needsYou > 0 || host.shell.threads.values.contains { $0.pendingRequests > 0 }
        let awaitingReviewDot = host.shell.awaitingReviewCount > 0
        VStack(spacing: 6) {
            // MAC-10: Home, Threads, Chats, Members, Board, Scheduled | divider | Agents, Usage, Skills, MCP | Settings, Personal menu
            RailButton(icon: .home,
                       help: "rail.home",
                       selected: window.route == .home,
                       badge: needsYouDot) {
                window.go(.home)
            }
            .accessibilityIdentifier("rail.home")

            RailButton(icon: .threads,
                       help: "rail.threads",
                       selected: window.route.isConversation) {
                window.showConversations()
            }
            .accessibilityIdentifier("rail.threads")

            if host.isConnected {
                let pendingChat = BoardColumn.activeChats(host.shell.threads.values, project: "")
                    .first { $0.pendingRequests > 0 && host.team.model.chatsByID[$0.id] != nil }
                RailButton(icon: .chats, help: "team.chats", selected: window.route.isChats,
                           badge: pendingChat != nil || host.team.model.chatsByID.values.contains { chat in
                               !chat.muted && host.shell.threads[chat.id].map {
                                   TeamPlan.hasUnread($0, lastSeenAtMs: TeamSeen.shared.lastSeen(chat.id))
                               } == true
                           }) {
                    window.go(.chats(chatID: pendingChat?.id ?? window.lastChatID))
                }
                .accessibilityIdentifier("rail.chats")
                RailButton(icon: .members, help: "team.section.members", selected: window.route == .members) {
                    window.go(.members)
                }
                .accessibilityIdentifier("rail.members")
            }

            RailButton(icon: .board,
                       help: "rail.board",
                       selected: window.route == .board,
                       badge: awaitingReviewDot) {
                window.go(.board)
            }
            .accessibilityIdentifier("rail.board")

            RailButton(
                icon: .scheduled,
                help: "rail.scheduled",
                selected: window.route == .scheduled,
                badge: host.schedules.activeRunningCount > 0
            ) {
                window.go(.scheduled)
            }
            .accessibilityIdentifier("rail.scheduled")

            Divider()
                .frame(width: 22)
                .padding(.vertical, 2)

            RailButton(icon: .agents, help: "rail.agents", selected: window.route == .agents, badge: agentsNeedAttention) {
                window.go(.agents)
            }
            RailButton(icon: .usage, help: "usage.title", selected: window.route == .usage) {
                window.go(.usage)
            }
            .accessibilityIdentifier("rail.usage")
            ForEach(AgentLibrarySection.allCases, id: \.self) { section in
                RailButton(icon: .library(section), help: section.title, selected: window.route == .library(section)) {
                    window.go(.library(section))
                }
                .accessibilityIdentifier("rail.\(section.rawValue)")
            }
            Spacer(minLength: 12)
            SettingsLink {
                RailIcon.settings.view()
                    .frame(width: 36, height: 36)
                    .foregroundStyle(VeilTheme.secondaryText)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
            .help(Text("rail.settings"))
            .accessibilityLabel(Text("rail.settings"))
            PersonalMenuButton()
        }
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(width: VeilTheme.Metrics.railWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .overlay(alignment: .trailing) {
            if showsSeparator {
                Rectangle()
                    .fill(VeilTheme.separator)
                    .frame(width: 1)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
        }
    }

    private var agentsNeedAttention: Bool {
        host.shell.hasSnapshot && host.shell.providers.values.filter { !$0.isSynthetic }.allSatisfy { ![.ready, .updateAvailable, .cannotAutoUpdate].contains($0.state) }
    }
}

struct RailButton: View {
    let icon: RailIcon
    let help: LocalizedStringKey
    let selected: Bool
    var badge = false
    let action: () -> Void

    @Environment(WindowModel.self) private var window
    private var chatDestination: Bool { window.route.isChats || window.route == .members }

    var body: some View {
        Button(action: action) {
            icon.view(selected: selected)
                .frame(width: 36, height: 36)
                .foregroundStyle(selected ? (chatDestination ? VeilTheme.chatAccent : VeilTheme.primaryText) : VeilTheme.secondaryText)
                .background(selected ? (chatDestination ? VeilTheme.chatSelected : VeilTheme.rowSelected) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if badge { Circle().fill(VeilTheme.badge).frame(width: 7, height: 7).offset(x: -3, y: 3) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Thread list

struct SidebarList: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var searching = false
    @State private var query = ""
    @State private var hits = [String: VPThreadSearchMatch]()
    @State private var matchedQuery = ""
    @State private var deletingProject: VPProject?
    @State private var renamingProject: ProjectSheetItem?
    @FocusState private var searchFocused: Bool
    @AppStorage("sidebar.filter") private var filterRaw = SidebarFilter.all.rawValue
    @AppStorage("sidebar.expanded.projects") private var expandedRaw = ""
    @AppStorage("sidebar.expanded.needsYou") private var needsYouExpanded = true
    @AppStorage("sidebar.expanded.recent") private var recentExpanded = true

    private var filter: SidebarFilter { SidebarFilter(rawValue: filterRaw) ?? .all }

    var body: some View {
        let plan = sidebarPlan
        VStack(alignment: .leading, spacing: 0) {
            header
            if searching {
                TextField(host.isConnected ? String(localized: "sidebar.search.all") : String(localized: "sidebar.search.placeholder"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    .onExitCommand { closeSearch() }
                    .task(id: "\(host.isConnected)|\(query)") {
                        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard host.isConnected, !key.isEmpty, key.utf8.count <= 512 else {
                            hits = [:]
                            matchedQuery = ""
                            return
                        }
                        do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
                        let response: VPThreadSearchResponse? = await host.call(.threadSearch, VPThreadSearchRequest.with { $0.query = key })
                        guard !Task.isCancelled else { return }
                        hits = Dictionary((response?.matches ?? []).map { ($0.thread.id, $0) }, uniquingKeysWith: { a, _ in a })
                        matchedQuery = key
                    }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filter != .all || !query.trimmingCharacters(in: .whitespaces).isEmpty {
                        filteredThreads(plan)
                    } else {
                        GettingStarted()
                        if !host.schedules.allTasks.isEmpty {
                            SidebarActionRow(
                                systemImage: NavigationSymbol.scheduled,
                                title: "scheduled.title",
                                selected: false,
                                badge: host.schedules.activeCount
                            ) {
                                window.go(.scheduled)
                            }
                        }
                        needsYouSection(plan)
                        projectsSection(plan)
                        recentSection(plan)
                        SidebarClosedThreadsSection()
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.automatic)
            if updatesAvailable > 0 {
                Divider()
                Button { window.go(.agents) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(VeilTheme.accent)
                        Text("sidebar.agents_update \(updatesAvailable)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .accessibilityIdentifier("sidebar.updates")
            }
        }
        .alert(
            "sidebar.project.delete.title",
            isPresented: Binding(get: { deletingProject != nil }, set: { if !$0 { deletingProject = nil } }),
            presenting: deletingProject
        ) { project in
            Button("sidebar.project.delete", role: .destructive) {
                deletingProject = nil
                Task { await deleteProject(project) }
            }
            Button("setup.confirm.cancel", role: .cancel) {
                deletingProject = nil
            }
        } message: { project in
            let label = project.displayName(in: host.shell.projects)
            if project.rootPath.isEmpty {
                Text("sidebar.project.delete.message \(label)")
            } else {
                Text("sidebar.project.delete.message \(label)") + Text(verbatim: "\n\(project.rootPath)")
            }
        }
        .sheet(item: $renamingProject) { item in
            RenameProjectSheet(project: item.project).environment(host)
        }
    }

    /// Installs Veil can update by itself, counted by unique driver (ONB-05, story S12).
    private var updatesAvailable: Int {
        Set(host.shell.providers.values.filter { (!$0.availableVersion.isEmpty || $0.state == .updateAvailable) && !$0.isSynthetic }.map(\.driver)).count
    }

    private var header: some View {
        HStack(spacing: 2) {
            SidebarActionRow(systemImage: "square.and.pencil", title: "sidebar.new_thread",
                             selected: window.route.isConversation && window.selectedThread == nil
                                && window.launchDraft.effectiveIntent == .thread) {
                window.beginNewThread(projectID: nil)
            }
            .accessibilityIdentifier("sidebar.newThread")
            Button { window.showingHistoryImport = true } label: {
                SessionImportIcon(size: 21).frame(width: 28, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
            .help(Text("history.import.menu"))
            .accessibilityLabel(Text("history.import.menu"))
            .disabled(!host.isConnected)
            .accessibilityIdentifier("sidebar.importHistory")
            Menu {
                Picker(selection: $filterRaw) {
                    Text("sidebar.filter.all").tag(SidebarFilter.all.rawValue)
                    Text("sidebar.filter.needs_you").tag(SidebarFilter.needsYou.rawValue)
                    Text("sidebar.filter.running").tag(SidebarFilter.running.rawValue)
                } label: { EmptyView() }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                    .font(.system(size: 13))
                    .frame(width: 28, height: 26)
                    .foregroundStyle(filter == .all ? VeilTheme.secondaryText : VeilTheme.accent)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(HoverHighlightStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("sidebar.filter"))
            .accessibilityLabel(Text("sidebar.filter"))
            .accessibilityIdentifier("sidebar.filter")
            ChromeButton("magnifyingglass", help: "sidebar.search", active: searching) {
                if searching { closeSearch() } else { searching = true }
            }
            .accessibilityIdentifier("sidebar.search")
        }
        .padding(.horizontal, 8)
        .frame(height: 48)
    }

    // MARK: Sections

    @ViewBuilder private func filteredThreads(_ plan: SidebarPlan) -> some View {
        if filter != .all {
            SectionHeader(title: filter == .running ? "sidebar.filter.running" : "sidebar.filter.needs_you") {
                Text(verbatim: String(plan.visible.count))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        if plan.visible.isEmpty {
            Text("sidebar.recent.no_match").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 10).padding(.vertical, 4)
        }
        ForEach(plan.visible, id: \.id) { thread in
            SidebarThreadRow(threadID: thread.id, indent: 0, fallback: thread)
            if let match = currentHits[thread.id], !match.excerpt.isEmpty {
                Button { window.go(.thread(thread.id)) } label: {
                    Text(verbatim: HiddenControlVisuals.visualize(match.excerpt))
                        .font(.caption).lineLimit(2).multilineTextAlignment(.leading)
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 36).padding(.trailing, 10).padding(.bottom, 5)
                }.buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private func needsYouSection(_ plan: SidebarPlan) -> some View {
        if !plan.waiting.isEmpty {
            SidebarActionRow(systemImage: "bell", title: "sidebar.needs_you", selected: false,
                             badge: Int(host.shell.counts.needsYou), disclosure: needsYouExpanded) {
                needsYouExpanded.toggle()
            }
            if needsYouExpanded {
                ForEach(plan.waiting, id: \.id) { thread in SidebarThreadRow(threadID: thread.id, indent: 16) }
            }
        }
    }

    @ViewBuilder private func projectsSection(_ plan: SidebarPlan) -> some View {
        SectionHeader(title: "sidebar.projects") {
            Button(action: addProject) {
                Image(systemName: "plus").font(.system(size: 11, weight: .medium)).frame(width: 22, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
            .foregroundStyle(VeilTheme.secondaryText)
            .help(Text("sidebar.add_project"))
        }
        let projects = host.shell.projects.values.sorted {
            let lhs = $0.displayName(in: host.shell.projects)
            let rhs = $1.displayName(in: host.shell.projects)
            let cmp = lhs.localizedStandardCompare(rhs)
            return cmp == .orderedSame
                ? $0.rootPath.localizedStandardCompare($1.rootPath) == .orderedAscending
                : cmp == .orderedAscending
        }
        if projects.isEmpty {
            Text("sidebar.projects.empty").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText).padding(.horizontal, 10).padding(.vertical, 4)
        }
        ForEach(projects, id: \.id) { project in
            let projectRows = plan.projects[project.id] ?? .init()
            let expanded = expandedProjects.contains(project.id)
            SidebarProjectRow(project: project, expanded: expanded, count: projectRows.count,
                              toggle: { toggle(project.id) },
                              onRename: { renamingProject = ProjectSheetItem(project: project) },
                              onDelete: { deletingProject = project })
            if expanded {
                if projectRows.rows.isEmpty {
                    Text("sidebar.project.no_threads").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                        .padding(.leading, 38).padding(.vertical, 4)
                }
                ForEach(projectRows.rows, id: \.id) { thread in SidebarThreadRow(threadID: thread.id, indent: 16) }
            }
        }
    }

    @ViewBuilder private func recentSection(_ plan: SidebarPlan) -> some View {
        if plan.showsRecentSection {
            SectionHeader(title: "sidebar.recent", expanded: $recentExpanded) {
                if !recentExpanded, !plan.recent.isEmpty {
                    Text(verbatim: "\(plan.recent.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
            }
            .accessibilityIdentifier("sidebar.recent")
            if recentExpanded {
                if plan.recent.isEmpty {
                    Text("sidebar.recent.empty")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                let disambiguatedTitles = crossProjectDuplicateTitles(in: plan.recent)
                ForEach(plan.recent, id: \.id) { thread in
                    SidebarThreadRow(
                        threadID: thread.id,
                        indent: 0,
                        showProjectSubtitle: disambiguatedTitles.contains(VeilLabels.title(thread))
                    )
                }
            }
        }
    }

    private func crossProjectDuplicateTitles(in threads: [VPThreadSummary]) -> Set<String> {
        var firstProjectByTitle: [String: String] = [:]
        var duplicates: Set<String> = []
        for thread in threads {
            let title = VeilLabels.title(thread)
            if let firstProject = firstProjectByTitle[title] {
                if firstProject != thread.projectID {
                    duplicates.insert(title)
                }
            } else {
                firstProjectByTitle[title] = thread.projectID
            }
        }
        return duplicates
    }

    // MARK: Helpers

    private var currentHits: [String: VPThreadSearchMatch] {
        searching && !matchedQuery.isEmpty && matchedQuery == query.trimmingCharacters(in: .whitespacesAndNewlines) ? hits : [:]
    }

    private var sidebarPlan: SidebarPlan {
        var rows = host.shell.threads
        for (id, hit) in currentHits where rows[id] == nil { rows[id] = hit.thread }
        return SidebarPlan(threads: Array(rows.values), projects: Array(host.shell.projects.values),
                    query: query, filter: filter, expandedProjects: expandedProjects, searchMatches: Set(currentHits.keys)) { VeilLabels.title($0) }
    }

    private var expandedProjects: Set<String> { Set(expandedRaw.split(separator: ",").map(String.init)) }

    private func toggle(_ id: String) {
        var set = expandedProjects
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
        expandedRaw = set.sorted().joined(separator: ",")
    }

    private func closeSearch() {
        searching = false
        query = ""
    }

    private func addProject() {
        Task {
            if let id = await ProjectPicker.choose(host: host) {
                if !expandedProjects.contains(id) { toggle(id) }
                window.beginNewThread(projectID: id)
            }
        }
    }

    private func deleteProject(_ project: VPProject) async {
        guard await host.deleteProject(id: project.id) else { return }
        var set = expandedProjects
        if set.remove(project.id) != nil {
            expandedRaw = set.sorted().joined(separator: ",")
        }
    }
}

/// Lets the user pick a folder and registers it as a project (HOST-02).
@MainActor
enum ProjectPicker {
    static func choose(host: HostStore) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "new.project.choose")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return await host.addProject(path: url.path)
    }
}

struct SectionHeader<Accessory: View>: View {
    let title: LocalizedStringKey
    var expanded: Binding<Bool>?
    @ViewBuilder let accessory: Accessory

    init(
        title: LocalizedStringKey,
        expanded: Binding<Bool>? = nil,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.expanded = expanded
        self.accessory = accessory()
    }

    var body: some View {
        Group {
            if let expanded {
                Button {
                    expanded.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .accessibilityAddTraits(.isHeader)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .accessibilityHidden(true)
                        Spacer(minLength: 0)
                        accessory
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle(cornerRadius: VeilTheme.Metrics.rowRadius))
            } else {
                HStack {
                    Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(VeilTheme.secondaryText)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    accessory
                }
                .frame(height: 24)
                .padding(.leading, 10)
                .padding(.trailing, 4)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 2)
    }
}

struct SidebarActionRow: View {
    let systemImage: String
    let title: LocalizedStringKey
    let selected: Bool
    var badge = 0
    var disclosure: Bool?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage).font(.system(size: 13)).frame(width: 18).foregroundStyle(VeilTheme.secondaryText)
                Text(title).font(.system(size: 13)).foregroundStyle(VeilTheme.primaryText).lineLimit(1)
                if let disclosure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(disclosure ? 90 : 0))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                Spacer(minLength: 0)
                if badge > 0 { CountBadge(count: badge) }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(selected ? VeilTheme.rowSelected : (hovering ? VeilTheme.rowHover : Color.clear),
                        in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct SidebarProjectRow: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let project: VPProject
    let expanded: Bool
    let count: Int
    let toggle: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        let label = project.displayName(in: host.shell.projects)
        let tooltip = project.rootPath.isEmpty ? label : project.rootPath
        let accessibilityText = project.rootPath.isEmpty ? label : "\(label), \(project.rootPath)"
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: expanded ? "folder.fill" : "folder")
                    .font(.system(size: 13))
                    .frame(width: 18)
                    .foregroundStyle(VeilTheme.secondaryText)
                Text(verbatim: label).font(.system(size: 13)).foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if hovering {
                    Button { window.beginNewThread(projectID: project.id) } label: {
                        Image(systemName: "square.and.pencil").font(.system(size: 11)).frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(VeilTheme.secondaryText)
                    .help(Text("sidebar.project.new_thread"))
                } else if !expanded, count > 0 {
                    Text(verbatim: "\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(VeilTheme.tertiaryText)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(hovering ? VeilTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(Text(verbatim: tooltip))
        .accessibilityLabel(Text(verbatim: accessibilityText))
        .contextMenu {
            Button("sidebar.project.new_thread") { window.beginNewThread(projectID: project.id) }
            Button("sidebar.project.rename", action: onRename)
            Button("sidebar.project.reveal") { Finder.reveal(project.rootPath) }
            Divider()
            Button("sidebar.project.delete", role: .destructive, action: onDelete)
        }
    }
}

/// The right-hand status mark of a row: work in progress, attention, or a count.
struct ThreadIndicator: View {
    let thread: VPThreadSummary

    var body: some View {
        if thread.pendingRequests > 0 {
            CountBadge(count: Int(thread.pendingRequests))
        } else {
            switch thread.status {
            case .starting, .running:
                ProgressView().controlSize(.mini).scaleEffect(0.8)
            case .queued, .preparing:
                Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(VeilTheme.tertiaryText)
            case .failed, .limited:
                Circle().fill(VeilTheme.danger).frame(width: 6, height: 6)
            case .cannotRun, .interrupted, .waitingApproval, .waitingAnswer, .waitingGate:
                Circle().fill(VeilTheme.warning).frame(width: 6, height: 6)
            case .waitingHandback:
                Circle().fill(VeilTheme.badge).frame(width: 6, height: 6)
            default:
                EmptyView()
            }
        }
    }
}

struct CountBadge: View {
    let count: Int

    var body: some View {
        Text(verbatim: "\(count)")
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 17, minHeight: 17)
            .background(VeilTheme.badge, in: Capsule())
    }
}

/// Pin, done, later, task controls and archive, shared by the row menu and the top bar (THR-18, THR-19, THR-22).
struct ThreadActions: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    /// A team chat cannot be forked, scheduled or promoted; the chats page manages it.
    private var chat: Bool { TeamPlan.isChat(thread) }
    private var isTaskThread: Bool { !thread.taskID.isEmpty }
    private var activeTask: VPTaskSummary? { isTaskThread ? host.shell.tasks[thread.taskID] : nil }
    private var isTaskTerminal: Bool {
        guard isTaskThread else { return false }
        if let activeTask { return activeTask.stage == .done || activeTask.stage == .cancelled }
        return thread.lifecycle == .done || thread.lifecycle == .archived
    }

    var body: some View {
        Button(thread.pinned ? "thread.action.unpin" : "thread.action.pin") {
            Task { await host.setLifecycle(thread: thread.id, pinned: !thread.pinned, fallbackSummary: thread) }
        }
        if !chat {
            Button("thread.action.rename") {
                window.renamingThread = .init(thread: thread)
            }
        }
        if thread.canTrackAsTask {
            Button("thread.action.convert_to_task") {
                window.convertingThreadToTask = .init(thread: thread)
            }
        }
        if isTaskThread {
            Divider()
            Button("task.action.details") { window.presentedTaskID = thread.taskID }
            if !isTaskTerminal {
                Button("task.action.cancel") { Task { _ = await host.cancelTask(id: thread.taskID) } }
            }
            Button("task.action.untrack") { Task { _ = await host.untrackTask(id: thread.taskID) } }
            if isTaskTerminal {
                Button("task.action.archive") { Task { _ = await host.archiveTask(id: thread.taskID) } }
            }
        } else {
            if thread.lifecycle != .active {
                Button("thread.action.reopen") {
                    Task { await host.setLifecycle(thread: thread.id, lifecycle: .active, fallbackSummary: thread) }
                }
            }
            if !chat, thread.lifecycle != .done {
                Button("thread.action.done") { Task { await host.setLifecycle(thread: thread.id, lifecycle: .done, fallbackSummary: thread) } }
            }
            if !chat, thread.lifecycle != .later {
                Button("thread.action.later") { Task { await host.setLifecycle(thread: thread.id, lifecycle: .later, fallbackSummary: thread) } }
            }
        }
        if !chat {
            Button("thread.action.fork") {
                Task {
                    if let newID = await host.forkThread(sourceThreadID: thread.id), !newID.isEmpty {
                        window.go(.thread(newID))
                    }
                }
            }
            Button("thread.action.schedule") {
                window.scheduledTaskEditor = .create(
                    threadID: thread.id,
                    projectID: thread.projectID.isEmpty ? nil : thread.projectID,
                    presetName: thread.title
                )
            }
        }
        if thread.canPromoteWorkspace {
            Button("thread.action.promote") { Task { await host.promote(thread: thread.id) } }
        }
        Divider()
        if !thread.workspacePath.isEmpty {
            Button("topbar.reveal_workspace") { Finder.reveal(thread.workspacePath) }
        }
        Button("topbar.copy_id") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(thread.id, forType: .string)
        }
        if !chat, !isTaskThread, thread.lifecycle != .archived {
            Divider()
            Button("thread.action.archive") { Task { await host.setLifecycle(thread: thread.id, lifecycle: .archived, fallbackSummary: thread) } }
        }
    }
}

enum Finder {
    /// Shows a local path in Finder, if it exists on this Mac.
    static func reveal(_ path: String) {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Opens a directory in the system's Terminal. This is explicitly external:
    /// it is not presented as Veil's host-owned integrated terminal (WS-06).
    static func openInTerminal(_ path: String) {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Terminal", path]
        try? process.run()
    }
}
