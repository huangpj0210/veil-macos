import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MA-02: every thread across projects in three columns. Cards show the agent,
/// model, how long the turn ran, what changed and what is waiting; requests
/// can be answered on the card itself.
struct BoardPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var history = BoardHistory()
    @AppStorage("board.project") private var projectFilter = ""

    private var columns: [BoardColumn: [VPThreadSummary]] {
        let active = Array(host.shell.threads.values)
        let finished = history.threads.filter { host.shell.threads[$0.id] == nil }
        return BoardColumn.arrange((active + finished).filter { projectFilter.isEmpty || $0.projectID == projectFilter })
    }

    private static let gutter: CGFloat = 16
    private static let columnGap: CGFloat = 12
    // Allow all three lanes to narrow before resorting to horizontal scrolling.
    private static let minimumWidth: CGFloat = {
        let count = CGFloat(BoardColumn.lanes.count)
        return count * 216 + (count - 1) * columnGap + 2 * gutter
    }()

    /// Changes when threads enter or leave the active set, e.g. marked done.
    private var membership: String { host.shell.threads.keys.sorted().joined(separator: ",") }

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                GlobalPageTitle(image: Image(systemName: "rectangle.split.3x1"), title: "board.title")
            } trailing: {
                projectMenu
            }
            HStack(spacing: 12) {
                Text("board.scope").font(.callout).foregroundStyle(VeilTheme.secondaryText)
                Spacer(minLength: 0)
                let chats = BoardColumn.activeChats(host.shell.threads.values, project: projectFilter)
                if let first = chats.first {
                    Button { window.go(.chats(chatID: first.id)) } label: {
                        Label("board.chatActivity \(chats.count)", systemImage: "bubble.left.and.bubble.right")
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("board.openActiveChat")
                }
            }
            .padding(.horizontal, Self.gutter).padding(.top, 6)
            // Columns share the width; below the minimum the board scrolls sideways.
            GeometryReader { geometry in
                let groups = columns
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: Self.columnGap) {
                        ForEach(BoardColumn.lanes) { column in
                            BoardColumnView(column: column, threads: groups[column] ?? [],
                                            idle: column == .inProgress ? groups[.idle] ?? [] : [], history: history) {
                                Task { await loadDone(more: !history.next.isEmpty) }
                            }
                        }
                    }
                    .padding(.horizontal, Self.gutter)
                    .padding(.top, 12)
                    .padding(.bottom, Self.gutter)
                    .frame(width: max(geometry.size.width, Self.minimumWidth), height: geometry.size.height, alignment: .top)
                }
                .scrollIndicators(.automatic)
            }
        }
        .onAppear(perform: clearStaleProjectFilter)
        .onChange(of: host.shell.projects.keys.sorted()) { clearStaleProjectFilter() }
        .onChange(of: host.shell.hasSnapshot) { clearStaleProjectFilter() }
        .task(id: "\(host.connection)-\(projectFilter)-\(host.lifecycleRevision)-\(membership)-\(host.shell.projects.keys.sorted().joined(separator: ","))") {
            if host.connection == .connected { await loadDone() }
        }
    }

    private func clearStaleProjectFilter() {
        if !projectFilter.isEmpty, host.shell.hasSnapshot, host.shell.projects[projectFilter] == nil {
            projectFilter = ""
        }
    }

    private func loadDone(more: Bool = false) async {
        guard host.connection == .connected, !Task.isCancelled else { return }
        let (ticket, request) = history.begin(project: projectFilter, more: more)
        let response: VPThreadListResponse? = try? await host.request(.threadList, request)
        guard !Task.isCancelled, request.projectID == projectFilter else { return }
        history.finish(ticket, request: request, response: response)
    }

    private var projectMenu: some View {
        let projects = host.shell.projects.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Menu {
            Picker(selection: $projectFilter) {
                Text("board.project.all").tag("")
                ForEach(projects, id: \.id) { project in Text(verbatim: project.name).tag(project.id) }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: projectFilter.isEmpty ? "square.stack" : "folder",
                 text: host.shell.projects[projectFilter]?.name ?? String(localized: "board.project.all"))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 320, alignment: .trailing)
        .help(host.shell.projects[projectFilter].map { Text(verbatim: $0.name) } ?? Text("board.project"))
    }
}

struct BoardColumnView: View {
    let column: BoardColumn
    let threads: [VPThreadSummary]
    let idle: [VPThreadSummary]
    let history: BoardHistory
    let loadMore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 0)
                Text(verbatim: "\(threads.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(VeilTheme.secondaryText)
            }
            .frame(height: 28)
            .padding(.horizontal, 8)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(spacing: 10) {
                    if threads.isEmpty && !(column == .done && (history.loading || history.failed || !history.next.isEmpty)) {
                        Text(empty).font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    ForEach(threads, id: \.id) { thread in BoardCard(thread: thread) }
                    if !idle.isEmpty {
                        HStack {
                            Label("board.idle", systemImage: "pause.circle")
                            Spacer()
                            Text(verbatim: String(idle.count)).monospacedDigit()
                        }
                        .font(.callout.weight(.medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.top, 8)
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                        ForEach(idle, id: \.id) { thread in BoardCard(thread: thread) }
                    }
                    if column == .done {
                        if history.loading {
                            ProgressView().controlSize(.small)
                        } else if history.failed {
                            Text("board.loadFailed").font(.callout).foregroundStyle(VeilTheme.warning)
                            Button("conversation.retry", action: loadMore)
                        } else if !history.next.isEmpty {
                            Button("board.more", action: loadMore)
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollIndicators(.automatic)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(VeilTheme.sidebar, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
    }

    private var title: LocalizedStringKey {
        switch column {
        case .needsYou: "board.column.needs_you"
        case .inProgress: "board.column.in_progress"
        case .idle: "board.idle"
        case .done: "board.column.done"
        }
    }

    private var empty: LocalizedStringKey {
        switch column {
        case .needsYou: "board.empty.needs_you"
        case .inProgress, .idle: "board.empty.in_progress"
        case .done: "board.empty.done"
        }
    }

    private var tint: Color {
        switch column {
        case .needsYou: VeilTheme.warning
        case .inProgress: VeilTheme.badge
        case .idle: VeilTheme.secondaryText
        case .done: VeilTheme.added
        }
    }
}

struct BoardCard: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { window.go(.thread(thread.id)) } label: { summary }
                .buttonStyle(.plain)
            let store = host.cachedThreadStore(for: thread.id)
            let requests = store?.openRequests ?? []
            if let receipts = host.boardReceipts[thread.id] {
                DecisionReceiptsView(receipts)
            }
            if thread.pendingRequests > 0 {
                if let store, store.failed != nil {
                    Text("board.loadFailed").foregroundStyle(VeilTheme.warning)
                    Button("conversation.retry") { host.retryThread(store) }.disabled(!host.isConnected)
                    Button("board.openRequests") { window.go(.thread(thread.id)) }
                } else if requests.isEmpty {
                    if host.isConnected && store?.snapshotGeneration == 0 { ProgressView().controlSize(.small) }
                    Button("board.openRequests") { window.go(.thread(thread.id)) }
                } else {
                    RequestDockView(threadID: thread.id, requests: requests, draftStore: host.requestDrafts,
                                    compact: true, onOpenThread: {
                        let selected = host.requestDrafts.activeRequestID(for: thread.id, among: requests)
                        let handoff = requests.first(where: { $0.id == selected })?.kind == .browserHandoff
                        if handoff { window.closeSplit() }
                        window.go(.thread(thread.id))
                        if handoff {
                            window.presentBrowser(surfaceID: nil, for: thread.id)
                        }
                    }, respond: { id, decision in
                        guard host.connection == .connected,
                              host.cachedThreadStore(for: thread.id)?.openRequests.contains(where: { $0.id == id }) == true else { return false }
                        return await host.respond(request: id, decision: decision)
                    })
                    .disabled(host.connection != .connected)
                }
            } else if !host.requestDrafts.withdrawnNotices(for: thread.id).isEmpty {
                RequestDockView(threadID: thread.id, requests: [], draftStore: host.requestDrafts,
                                compact: true, respond: { _, _ in false })
            }
            if let parent = BoardColumn.requestAncestor(thread, threads: host.shell.threads) {
                Button("board.parentRequests") {
                    if let parentStore = host.cachedThreadStore(for: parent.id) {
                        host.requestDrafts.selectRequest(from: thread.id, in: parent.id, among: parentStore.openRequests)
                    }
                    window.go(TeamPlan.isChat(parent) ? .chats(chatID: parent.id) : .thread(parent.id))
                }
                .disabled(!host.isConnected)
            }
        }
        .padding(12)
        .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(hovering ? VeilTheme.secondaryText : VeilTheme.border))
        .onHover { hovering = $0 }
        .contextMenu { ThreadActions(thread: thread) }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: VeilLabels.title(thread)).font(.system(size: 13, weight: .medium)).foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if thread.pinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(VeilTheme.tertiaryText) }
            }
            StatusBadge(thread.status)
            if !thread.parentThreadID.isEmpty {
                if thread.isQuestion {
                    Label("board.question", systemImage: "bubble.left.and.bubble.right").font(.caption).foregroundStyle(.secondary)
                } else if let parent = host.shell.threads[thread.parentThreadID], TeamPlan.isChat(parent) {
                    Label("board.chatTask", systemImage: "bubble.left").font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("board.child", systemImage: "arrow.turn.down.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !thread.completionSummary.isEmpty && !thread.status.isActive {
                Text(verbatim: HiddenControlVisuals.visualize(thread.completionSummary))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            if let overlap = thread.workspaceOverlaps.first {
                Label("workspace.overlap.card \(Int(overlap.paths))", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(VeilTheme.warning)
                    .help(Text(verbatim: overlap.examplePath))
            }
            VStack(alignment: .leading, spacing: 3) {
                if let place { line(icon: thread.workspaceMode == .worktree ? "arrow.triangle.branch" : "folder", text: place) }
                let selectedProvider = host.shell.providers[thread.selection.instanceID]
                let agentName = selectedProvider.map(VeilLabels.instance) ?? VeilLabels.driver(thread.driver)
                let modelName = VeilLabels.selectionModel(thread.selection, in: selectedProvider)
                line(agent: selectedProvider?.driver ?? thread.driver, text: [agentName, modelName].filter { !$0.isEmpty }.joined(separator: " · "))
            }
            HStack(spacing: 10) {
                if thread.turnStartedAtMs > 0 {
                    if thread.status.isActive && thread.turnCompletedAtMs == 0 {
                        TimelineView(.periodic(from: .now, by: 1)) { context in elapsed(context.date) }
                    } else {
                        elapsed(Date())
                    }
                }
                Spacer(minLength: 0)
                if thread.changeStats.files > 0 {
                    Text("board.files \(Int(thread.changeStats.files))").font(.system(size: 11.5)).foregroundStyle(VeilTheme.secondaryText)
                    ChangeCounts(additions: Int(thread.changeStats.additions), deletions: Int(thread.changeStats.deletions))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var place: String? {
        let name = host.shell.projects[thread.projectID]?.name
        let parts = [name, thread.branch.isEmpty ? nil : thread.branch].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A symbol and a line of text; `agent` shows that agent's mark instead.
    private func line(icon: String = "", agent: String? = nil, text: String) -> some View {
        HStack(spacing: 6) {
            Group {
                if let agent { AgentLogo(agent, size: 11) } else { Image(systemName: icon).font(.system(size: 10)) }
            }
            .foregroundStyle(VeilTheme.tertiaryText)
            .frame(width: 14)
            Text(verbatim: text).font(.system(size: 11.5)).foregroundStyle(VeilTheme.secondaryText).lineLimit(1).truncationMode(.middle)
        }
    }

    @ViewBuilder private func elapsed(_ now: Date) -> some View {
        if let duration = thread.turnDuration(now: now) {
            Label {
                Text(verbatim: duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)))
            } icon: {
                Image(systemName: "timer")
            }
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(VeilTheme.secondaryText)
            .labelStyle(.titleAndIcon)
            .help(Text("board.elapsed"))
        }
    }
}
