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

struct Rail: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    var showsSeparator = true

    var body: some View {
        VStack(spacing: 6) {
            RailButton(systemImage: window.route.isConversation ? "house.fill" : "house", help: "rail.threads", selected: window.route.isConversation) {
                window.showConversations()
            }
            if host.isConnected {
                let pendingChat = BoardColumn.activeChats(host.shell.threads.values, project: "")
                    .first { $0.pendingRequests > 0 && host.team.model.chatsByID[$0.id] != nil }
                RailButton(systemImage: "bubble.left", help: "team.chats", selected: window.route.isChats,
                           badge: pendingChat != nil || host.team.model.chatsByID.values.contains { chat in
                               !chat.muted && host.shell.threads[chat.id].map {
                                   TeamPlan.hasUnread($0, lastSeenAtMs: TeamSeen.shared.lastSeen(chat.id))
                               } == true
                           }) {
                    window.go(.chats(chatID: pendingChat?.id ?? window.lastChatID))
                }
                .accessibilityIdentifier("rail.chats")
                RailButton(systemImage: "person", help: "team.section.members", selected: window.route == .members) {
                    window.go(.members)
                }
                .accessibilityIdentifier("rail.members")
            }
            RailButton(systemImage: "rectangle.split.3x1", help: "rail.board", selected: window.route == .board) {
                window.go(.board)
            }
            RailButton(
                systemImage: "calendar.badge.clock",
                help: "rail.scheduled",
                selected: window.route == .scheduled,
                badge: host.schedules.activeRunningCount > 0
            ) {
                window.go(.scheduled)
            }
            .accessibilityIdentifier("rail.scheduled")
            RailButton(image: .agent, help: "rail.agents", selected: window.route == .agents, badge: agentsNeedAttention) {
                window.go(.agents)
            }
            RailButton(systemImage: "chart.bar.xaxis", help: "usage.title", selected: window.route == .usage) {
                window.go(.usage)
            }
            .accessibilityIdentifier("rail.usage")
            ForEach(AgentLibrarySection.allCases, id: \.self) { section in
                RailButton(image: section.icon, help: section.title, selected: window.route == .library(section)) {
                    window.go(.library(section))
                }
                .accessibilityIdentifier("rail.\(section.rawValue)")
            }
            Spacer(minLength: 12)
            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 17))
                    .frame(width: 36, height: 36)
                    .foregroundStyle(VeilTheme.secondaryText)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
            .help(Text("rail.settings"))
            .accessibilityLabel(Text("rail.settings"))
            HostAvatar()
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
    let image: Image
    let help: LocalizedStringKey
    let selected: Bool
    var badge = false
    let action: () -> Void

    init(image: Image, help: LocalizedStringKey, selected: Bool, badge: Bool = false, action: @escaping () -> Void) {
        self.image = image
        self.help = help
        self.selected = selected
        self.badge = badge
        self.action = action
    }

    init(systemImage: String, help: LocalizedStringKey, selected: Bool, badge: Bool = false, action: @escaping () -> Void) {
        self.init(image: Image(systemName: systemImage), help: help, selected: selected, badge: badge, action: action)
    }

    @Environment(WindowModel.self) private var window
    private var chatDestination: Bool { window.route.isChats || window.route == .members }

    var body: some View {
        Button(action: action) {
            image
                .font(.system(size: 17))
                .frame(width: 36, height: 36)
                .foregroundStyle(selected ? (chatDestination ? VeilTheme.chatAccent : VeilTheme.primaryText) : VeilTheme.secondaryText)
                .background(selected ? (chatDestination ? VeilTheme.chatSelected : VeilTheme.rowSelected) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if badge { Circle().fill(VeilTheme.badge).frame(width: 7, height: 7).offset(x: -5, y: 5) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The host as an avatar: its initial, ringed by the connection state.
struct HostAvatar: View {
    @Environment(HostStore.self) private var host
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Text(verbatim: initial)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(VeilTheme.accent, in: Circle())
                .overlay(Circle().strokeBorder(ring, lineWidth: 2).padding(-3))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text("rail.host"))
        .accessibilityLabel(Text("rail.host"))
        .popover(isPresented: $showing, arrowEdge: .trailing) { HostStatusView().environment(host).frame(width: 300) }
    }

    private var initial: String { host.hostName.first.map { String($0).uppercased() } ?? "V" }

    private var ring: Color {
        switch host.connection {
        case .connected: VeilTheme.added
        case .connecting: VeilTheme.warning
        case .unreachable: VeilTheme.danger
        }
    }
}

struct HostStatusView: View {
    @Environment(HostStore.self) private var host

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: host.hostName.isEmpty ? "—" : host.hostName).font(.headline)
            LabeledContent("settings.host.status") { Text(statusKey) }
            if !host.hostVersion.isEmpty { LabeledContent("settings.host.version") { Text(verbatim: host.hostVersion) } }
            LabeledContent("settings.host.socket") {
                Text(verbatim: host.socketPath).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
            if host.connection != .connected {
                Button("host.retry") { host.retryNow() }
            }
        }
        .padding(14)
    }

    private var statusKey: LocalizedStringKey {
        switch host.connection {
        case .connected: "settings.host.connected"
        case .connecting: "settings.host.connecting"
        case .unreachable: "settings.host.unreachable"
        }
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
                                systemImage: "calendar.badge.clock",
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
            Text("sidebar.project.delete.message \(project.name)")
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
                             selected: window.route == .newThread(projectID: nil)) {
                if window.route == .newThread(projectID: nil) {
                    window.focusComposer()
                } else {
                    window.go(.newThread(projectID: nil))
                }
            }
            .accessibilityIdentifier("sidebar.newThread")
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
        let projects = host.shell.projects.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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
                ForEach(plan.recent, id: \.id) { thread in SidebarThreadRow(threadID: thread.id, indent: 0) }
            }
        }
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
                window.go(.newThread(projectID: id))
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
    @Environment(WindowModel.self) private var window
    let project: VPProject
    let expanded: Bool
    let count: Int
    let toggle: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: expanded ? "folder.fill" : "folder")
                    .font(.system(size: 13))
                    .frame(width: 18)
                    .foregroundStyle(VeilTheme.secondaryText)
                Text(verbatim: project.name).font(.system(size: 13)).foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1).truncationMode(.middle).help(Text(verbatim: project.name))
                Spacer(minLength: 0)
                if hovering {
                    Button { window.go(.newThread(projectID: project.id)) } label: {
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
        .contextMenu {
            Button("sidebar.project.new_thread") { window.go(.newThread(projectID: project.id)) }
            Button("sidebar.project.rename", action: onRename)
            Button("sidebar.project.reveal") { Finder.reveal(project.rootPath) }
            Divider()
            Button("sidebar.project.delete", role: .destructive, action: onDelete)
        }
    }
}

struct SidebarThreadRow: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let indent: CGFloat
    var fallback: VPThreadSummary? = nil
    @State private var hovering = false
    @State private var dropTargeted = false

    private var selected: Bool { window.selectedThread == threadID }

    var body: some View {
        // A lazy row can move from its project to Needs You on the same update.
        // Observe its current summary even when SwiftUI reuses the row by ID.
        if let thread = host.shell.threads[threadID] ?? fallback {
            row(for: thread)
        }
    }

    private func row(for thread: VPThreadSummary) -> some View {
        Button { window.go(.thread(thread.id)) } label: {
            HStack(spacing: 8) {
                Group {
                    if thread.pinned {
                        Image(systemName: "pin.fill").font(.system(size: 10))
                    } else {
                        AgentLogo(thread.driver, size: 14)
                    }
                }
                .frame(width: 18)
                .foregroundStyle(VeilTheme.secondaryText)
                Text(verbatim: VeilLabels.title(thread))
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.primaryText.opacity(0.92))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ThreadIndicator(thread: thread).fixedSize()
            }
            .padding(.leading, 10 + indent)
            .padding(.trailing, 10)
            .frame(height: 30)
            .background(selected ? VeilTheme.rowSelected : (hovering ? VeilTheme.rowHover : Color.clear),
                        in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous)
                    .strokeBorder(VeilTheme.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            ComposerDropHelper.handleDrop(
                providers: providers,
                onFiles: { urls in
                    host.enqueueDroppedURLs(urls, for: thread.id)
                    window.go(.thread(thread.id))
                },
                onImageData: { _ in }
            )
        }
        .help(Text(verbatim: "\(VeilLabels.title(thread)) · \(VeilLabels.status(thread.status))"))
        .contextMenu { ThreadActions(thread: thread) }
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

/// Pin, done, later and archive, shared by the row menu and the top bar.
struct ThreadActions: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    /// A team chat cannot be forked, scheduled or promoted; the chats page manages it.
    private var chat: Bool { TeamPlan.isChat(thread) }

    var body: some View {
        Button(thread.pinned ? "thread.action.unpin" : "thread.action.pin") {
            Task { await host.setLifecycle(thread: thread.id, pinned: !thread.pinned, fallbackSummary: thread) }
        }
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
        if !chat, thread.workspaceMode == .scratch, thread.projectID.isEmpty, !thread.workspacePath.isEmpty {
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
        if !chat, thread.lifecycle != .archived {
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
