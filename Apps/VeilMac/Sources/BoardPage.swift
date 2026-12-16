import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The board always shows tasks. Thread activity is a temporary, per-window disclosure.
struct BoardPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @AppStorage("board.project") private var projectFilter = ""

    private var shell: ShellModel {
        // The reduced model is observation-ignored. Observe its two activity inputs.
        _ = host.shell.threads
        _ = host.shell.tasks
        return host.shell.model
    }

    var body: some View {
        @Bindable var window = window
        VStack(spacing: 0) {
            TopBar {
                GlobalPageTitle(image: Image(systemName: NavigationSymbol.board), title: "board.title")
                projectMenu
            } trailing: {
                activityButton
            }

            GeometryReader { geometry in
                VStack(spacing: 0) {
                    if let activity = window.boardActivity {
                        ThreadActivityList(
                            activity: activity,
                            projectID: projectFilter,
                            threads: activity.rows(in: shell, projectID: projectFilter),
                            maxHeight: min(320, geometry.size.height * 0.42)
                        )
                        .id(activity)
                        Divider()
                    }
                    TaskBoardView(projectFilter: $projectFilter, selectedTaskID: $window.boardTaskID)
                }
            }
        }
        .onAppear { clearStaleProjectFilter() }
        .onChange(of: host.shell.projects.keys.sorted()) { clearStaleProjectFilter() }
        .onChange(of: host.shell.hasSnapshot) { clearStaleProjectFilter() }
        .onChange(of: window.boardTaskID) {
            if window.boardTaskID != nil { window.boardActivity = nil }
        }
        .onDisappear {
            window.boardActivity = nil
            window.boardTaskID = nil
        }
    }

    private var activityButton: some View {
        let count = BoardActivity.untrackedNeedsYou(in: shell, projectID: projectFilter)
        let expanded = window.boardActivity != nil
        return Button {
            window.boardTaskID = nil
            window.boardActivity = expanded ? nil : .all
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "waveform.path.ecg")
                Text("board.activity.title")
                if count > 0, window.boardActivity != .needsYou {
                    Divider().frame(height: 13)
                    Text("board.activity.untracked \(count)")
                        .foregroundStyle(VeilTheme.warning)
                        .monospacedDigit()
                }
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(expanded ? VeilTheme.primaryText : VeilTheme.secondaryText)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(expanded ? VeilTheme.rowSelected : VeilTheme.sidebar, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
        .fixedSize()
        .accessibilityValue(Text(expanded ? "board.activity.expanded" : "board.activity.collapsed"))
        .accessibilityIdentifier("board.activity")
    }

    private func clearStaleProjectFilter() {
        if !projectFilter.isEmpty, host.shell.hasSnapshot, host.shell.projects[projectFilter] == nil {
            projectFilter = ""
        }
    }

    private var projectMenu: some View {
        let projects = host.shell.projects.values.sorted {
            $0.displayName(in: host.shell.projects).localizedStandardCompare($1.displayName(in: host.shell.projects)) == .orderedAscending
        }
        let selectedProject = host.shell.projects[projectFilter]
        return Menu {
            Picker(selection: $projectFilter) {
                Text("board.project.all").tag("")
                ForEach(projects, id: \.id) { project in
                    Text(verbatim: project.displayName(in: host.shell.projects)).tag(project.id)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: projectFilter.isEmpty ? "square.stack" : "folder",
                 text: selectedProject?.displayName(in: host.shell.projects) ?? String(localized: "board.project.all"))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 320, alignment: .leading)
        .help(selectedProject.map { Text(verbatim: $0.rootPath) } ?? Text("board.project"))
    }
}

/// The Home jump is an uncapped, all-project list. The normal disclosure follows
/// the board's project, and loads completed thread history only on demand.
private struct ThreadActivityList: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let activity: BoardActivity
    let projectID: String
    let threads: [VPThreadSummary]
    let maxHeight: CGFloat
    @State private var contentHeight: CGFloat = 0
    @State private var showHistory = false

    var body: some View {
        VStack(spacing: 0) {
            if activity == .needsYou {
                HStack {
                    Text("board.activity.all_requests")
                        .font(.system(size: 12.5, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("board.activity.show_all") { window.boardActivity = .all }
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                }
                .frame(height: 32)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if threads.isEmpty {
                        Text(activity == .needsYou ? "board.empty.needs_you" : "board.activity.empty")
                            .font(.callout)
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    ForEach(threads, id: \.id) { thread in
                        ThreadActivityRow(thread: thread)
                        Divider()
                    }
                    if activity == .all {
                        historyAndChats
                        if showHistory {
                            CompletedThreadActivity(projectFilter: projectID).id(projectID)
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(maxHeight, contentHeight > 0 ? contentHeight : maxHeight))
        }
        .padding(.horizontal, TaskBoardLayout.gutter + 6)
        .accessibilityIdentifier("board.activity.list")
    }

    private var historyAndChats: some View {
        HStack(spacing: 12) {
            Button {
                showHistory.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showHistory ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text("board.activity.completed")
                }
                .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
            Spacer()
            let chats = BoardColumn.activeChats(host.shell.threads.values, project: projectID)
            if let first = chats.first {
                Button { window.go(.chats(chatID: first.id)) } label: {
                    Label("board.chatActivity \(chats.count)", systemImage: NavigationSymbol.chats)
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("board.openActiveChat")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .frame(height: 34)
    }
}

private struct CompletedThreadActivity: View {
    @Environment(HostStore.self) private var host
    let projectFilter: String
    @State private var history = BoardHistory()

    var body: some View {
        let done = history.threads.filter { host.shell.threads[$0.id] == nil && BoardColumn.of($0) == .done }
        LazyVStack(spacing: 0) {
            ForEach(done, id: \.id) { thread in
                ThreadActivityRow(thread: thread)
                Divider()
            }
            if history.loading {
                ProgressView().controlSize(.small)
            } else if history.failed {
                Text("board.loadFailed").foregroundStyle(VeilTheme.warning)
                Button("conversation.retry") { Task { await loadDone(more: !history.next.isEmpty) } }
            } else if !history.next.isEmpty {
                Button("board.more") { Task { await loadDone(more: true) } }
            } else if done.isEmpty {
                Text("board.empty.done").font(.callout).foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .padding(.bottom, 8)
        .task(id: "\(host.connection)-\(host.lifecycleRevision)-\(host.shell.threads.keys.sorted())") {
            await loadDone()
        }
    }

    private func loadDone(more: Bool = false) async {
        guard host.connection == .connected, !Task.isCancelled else { return }
        let (ticket, request) = history.begin(project: projectFilter, more: more)
        let response: VPThreadListResponse? = try? await host.request(.threadList, request)
        guard !Task.isCancelled, request.projectID == projectFilter else { return }
        history.finish(ticket, request: request, response: response)
    }
}

private struct ThreadActivityRow: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    @State private var showingRequests = false

    private var chat: Bool { TeamPlan.isChat(thread) }
    private var task: VPTaskSummary? { host.shell.task(forThread: thread.id) }
    private var taskID: String { task?.id ?? thread.taskID }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button(action: openThread) { summary }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 7))
                    .help(Text(verbatim: helpText))
                if !taskID.isEmpty {
                    Button("board.activity.view_task") { window.boardTaskID = taskID }
                        .buttonStyle(SecondaryCapsuleStyle())
                } else if thread.canTrackAsTask {
                    Button("thread.action.convert_to_task") {
                        window.convertingThreadToTask = .init(thread: thread)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(!host.isConnected)
                }
                requestButton
            }
            .frame(minHeight: 46)
            if let receipts = host.boardReceipts[thread.id] {
                DecisionReceiptsView(receipts).padding(.bottom, 6)
            }
            if thread.pendingRequests > 0 && showingRequests {
                requestDock.padding(.vertical, 8)
            } else if !host.requestDrafts.withdrawnNotices(for: thread.id).isEmpty {
                RequestDockView(threadID: thread.id, requests: [], draftStore: host.requestDrafts,
                                compact: true, respond: { _, _ in false })
                    .padding(.bottom, 8)
            }
        }
        .onChange(of: thread.pendingRequests) {
            if thread.pendingRequests == 0 { showingRequests = false }
        }
        .contextMenu { ThreadActions(thread: thread) }
    }

    private var summary: some View {
        HStack(spacing: 10) {
            Group {
                if thread.lifecycle == .done {
                    Label("board.column.done", systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(VeilTheme.added)
                } else {
                    StatusBadge(thread.status)
                }
            }
            .lineLimit(1)
            .frame(width: 108, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if thread.pinned { Image(systemName: "pin.fill").font(.system(size: 9)) }
                    Text(verbatim: VeilLabels.title(thread))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    if let request = host.cachedThreadStore(for: thread.id)?.openRequests.first,
                       thread.pendingRequests > 0, !AttentionRules.summary(request).isEmpty {
                        Text(verbatim: HiddenControlVisuals.visualize(AttentionRules.summary(request)))
                            .foregroundStyle(VeilTheme.warning)
                    } else {
                        if let place {
                            Text(verbatim: place).truncationMode(.middle)
                            Text(verbatim: "·")
                        }
                        Text(verbatim: agent)
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let overlap = thread.workspaceOverlaps.first {
                Label("workspace.overlap.card \(Int(overlap.paths))", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(VeilTheme.warning)
                    .help(Text(verbatim: overlap.examplePath))
            }
            if thread.changeStats.files > 0 {
                ChangeCounts(additions: Int(thread.changeStats.additions), deletions: Int(thread.changeStats.deletions))
                    .help(Text("board.files \(Int(thread.changeStats.files))"))
            }
            if thread.turnStartedAtMs > 0 {
                if thread.status.isActive && thread.turnCompletedAtMs == 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { context in elapsed(context.date) }
                } else {
                    elapsed(Date())
                }
            }
            association
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
                .frame(minWidth: 80, alignment: .trailing)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 42)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var association: some View {
        if let task {
            Label(TaskStageStyle.title(for: task.stage), systemImage: "checklist")
                .foregroundStyle(TaskStageStyle.tint(for: task.stage))
        } else if !taskID.isEmpty {
            Label("board.activity.bound", systemImage: "checklist")
        } else if chat {
            Label("team.chats", systemImage: NavigationSymbol.chats)
        } else if thread.isQuestion {
            Text("board.question")
        } else if let parent = host.shell.threads[thread.parentThreadID], TeamPlan.isChat(parent) {
            Text("board.chatTask")
        } else if !thread.parentThreadID.isEmpty {
            Text("board.child")
        } else {
            Text("board.activity.ordinary")
        }
    }

    private var agent: String {
        let provider = host.shell.providers[thread.selection.instanceID]
        let name = provider.map(VeilLabels.instance) ?? VeilLabels.driver(thread.driver)
        let model = VeilLabels.selectionModel(thread.selection, in: provider)
        return [name, model].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var helpText: String {
        [VeilLabels.title(thread), place ?? "", agent, HiddenControlVisuals.visualize(thread.completionSummary)]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func openThread() {
        window.go(chat ? .chats(chatID: thread.id) : .thread(thread.id))
    }

    @ViewBuilder private var requestButton: some View {
        if chat {
            Button("home.action.view", action: openThread).buttonStyle(SecondaryCapsuleStyle())
        } else if thread.pendingRequests > 0 {
            Button {
                showingRequests.toggle()
            } label: {
                Label(showingRequests ? "board.activity.hide_request" : "board.activity.view_request",
                      systemImage: showingRequests ? "chevron.up" : "chevron.down")
            }
            .buttonStyle(SecondaryCapsuleStyle())
        } else if let parent = BoardColumn.requestAncestor(thread, threads: host.shell.threads) {
            ParentRequestButton(thread: thread, parent: parent)
        } else if AttentionRules.needsYou(thread) {
            Button("home.action.view", action: openThread).buttonStyle(SecondaryCapsuleStyle())
        }
    }

    @ViewBuilder private var requestDock: some View {
        let store = host.cachedThreadStore(for: thread.id)
        let requests = store?.openRequests ?? []
        if let store, store.failed != nil {
            Text("board.activity.request_failed").foregroundStyle(VeilTheme.warning)
            Button("conversation.retry") { host.retryThread(store) }.disabled(!host.isConnected)
            Button("board.openRequests", action: openThread)
        } else if requests.isEmpty {
            if host.isConnected && store?.snapshotGeneration == 0 { ProgressView().controlSize(.small) }
            Button("board.openRequests", action: openThread)
        } else {
            RequestDockView(threadID: thread.id, requests: requests, draftStore: host.requestDrafts,
                            compact: true, onOpenThread: {
                let selected = host.requestDrafts.activeRequestID(for: thread.id, among: requests)
                let handoff = requests.first(where: { $0.id == selected })?.kind == .browserHandoff
                if handoff { window.closeSplit() }
                openThread()
                if handoff { window.presentBrowser(surfaceID: nil, for: thread.id) }
            }, respond: { id, decision in
                guard host.isConnected,
                      host.cachedThreadStore(for: thread.id)?.openRequests.contains(where: { $0.id == id }) == true else { return false }
                return await host.respond(request: id, decision: decision)
            })
            .disabled(!host.isConnected)
        }
    }

    private var project: VPProject? { host.shell.projects[thread.projectID] }

    private var place: String? {
        let name = project?.displayName(in: host.shell.projects)
        let parts = [name, thread.branch.isEmpty ? nil : thread.branch].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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

/// Forwarded requests are answered in the presenting thread or chat.
struct ParentRequestButton: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    let parent: VPThreadSummary

    var body: some View {
        Button("board.parentRequests") {
            if let parentStore = host.cachedThreadStore(for: parent.id) {
                host.requestDrafts.selectRequest(from: thread.id, in: parent.id, among: parentStore.openRequests)
            }
            window.go(TeamPlan.isChat(parent) ? .chats(chatID: parent.id) : .thread(parent.id))
        }
        .buttonStyle(SecondaryCapsuleStyle())
        .disabled(!host.isConnected)
    }
}
