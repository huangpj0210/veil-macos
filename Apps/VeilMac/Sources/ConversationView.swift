import AppKit
import SwiftUI
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ThreadPageContent: View, Equatable {
    @Environment(HostStore.self) var host
    @Environment(WindowModel.self) var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    let store: ThreadStore
    let columns: WorkspaceColumns
    let thread: VPThreadSummary?
    let provider: VPProviderInstance?
    let project: VPProject?
    /// Set on the chats page: this thread is a chat between the user and members.
    var chat: ThreadChatConfig? = nil
    /// The chats page opens a task's thread beside the chat (MA-53).
    var openTask: ((String) -> Void)? = nil
    @State private var orchestration: VPOrchestratorState?
    @State private var missingWorkspacePath: String?
    @State var viewport = ConversationViewport()
    @State var showsScrollToBottom = false
    @State var scrollToBottomToken = 0
    @State private var visibleMessages = VisibleMessages()
    @State private var requestHeight: CGFloat = 0
    @State private var composerHeight: CGFloat = 0
    @State private var dockedPlanHeight: CGFloat = 0
    @State private var expandedPlanID: String?
    @State var dockHeight: CGFloat = 0
    @State private var expandedTurns: Set<String> = []
    @State private var expandedActivityGroups: Set<String> = []
    @State private var find = TimelineFindController()
    @State private var findObserverID: UUID?
    @State var preparingRollback = false
    @State var rollbackTargetTurnID: String?
    @State var rollbackRestoreFiles = true
    @State var postRollbackAction: PostRollbackAction?
    @State private var focusDiffPath: String?
    @State private var focusDiffTurnID: String?
    @State private var chatTerminalTasksByMessage: [String: [VPTaskSummary]] = [:]
    @AppStorage(TimelineToolDensity.storageKey) private var toolDensityRaw = TimelineToolDensity.standard.rawValue

    enum PostRollbackAction {
        case edit(ComposerContents)
        case retry(ComposerContents, memberID: String)
    }

    private var toolDensity: TimelineToolDensity {
        TimelineToolDensity(rawValue: toolDensityRaw) ?? .standard
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.columns == rhs.columns && lhs.thread == rhs.thread
            && lhs.provider == rhs.provider && lhs.project == rhs.project && lhs.chat == rhs.chat
    }

    private var running: Bool { store.activeTurn != nil }
    var canStop: Bool { running || store.hasQueuedTurns }
    var awaitingUser: Bool {
        !store.openRequests.isEmpty || (thread.map { [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback].contains($0.status) } ?? false)
    }
    private var planThreadStatus: VPThreadStatus? {
        if awaitingUser {
            if let status = thread?.status, [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback].contains(status) {
                return status
            }
            return .waitingApproval
        }
        if running {
            if let status = thread?.status, [.running, .starting, .preparing].contains(status) {
                return status
            }
            return .running
        }
        return thread?.status
    }
    private var workingHeader: WorkingHeader? {
        if let activeTurn = store.activeTurn {
            return store.timeline.activeCompactionTurns.contains(activeTurn.id)
                ? .compacting(startedAtMs: activeTurn.startedAtMs)
                : (chat == nil ? .working(startedAtMs: activeTurn.startedAtMs) : nil)
        }
        if thread?.status == .preparing {
            return .preparing
        }
        return nil
    }
    private var activeSubagentCount: Int {
        guard let activeTurn = store.activeTurn?.id else { return 0 }
        return store.nativeSubagents.filter {
            $0.status == .inProgress && ($0.turnID.isEmpty || $0.turnID == activeTurn)
        }.count
    }
    private var bottomLiveStatus: BottomLiveStatus? {
        guard !awaitingUser, let thread else { return nil }
        if let activeTurn = store.activeTurn {
            if store.timeline.activeCompactionTurns.contains(activeTurn.id)
                || (chat == nil && (store.timeline.runningTurns.contains(activeTurn.id)
                    || store.timeline.liveTrailingActivityRowID != nil))
                || store.timeline.streamingReplyTurns.contains(activeTurn.id) {
                return nil
            }
            if chat != nil, let activity = store.timeline.chatActivity(in: activeTurn.id) {
                return activity.status
            }
            if thread.status == .starting {
                let driver = activeTurn.driver.isEmpty ? thread.driver : activeTurn.driver
                return .startingAgent(driver: driver)
            }
            if activeSubagentCount > 0 {
                return .waitingSubagents(count: activeSubagentCount)
            }
            return .processing
        }
        return thread.status == .queued ? .queued : nil
    }
    /// Finished file edits, commands, and tool calls so far; the review refreshes when this changes.
    private var settledEdits: Int { store.timeline.settledWorkCount }
    private var chatTerminalTasksLoadKey: String {
        guard let chatID = chat?.chatID else { return "" }
        let ids = host.shell.tasks(forChat: chatID).map(\.id).sorted().joined(separator: ",")
        return "\(chatID)|\(host.taskRevision)|\(host.isConnected)|\(ids)"
    }

    var body: some View {
        @Bindable var window = window
        @Bindable var draft = host.draft(for: store.threadID)
        let _ = viewport.bind(
            store: store,
            window: window,
            thread: thread,
            project: project,
            reduceMotion: reduceMotion,
            focusDiffPath: $focusDiffPath
        )
        let isGit = thread?.isGit(project: project) == true
        let reported = isGit ? [] : ReportedFileChange.collect(store.timeline.fileItems)
        let threadRightPane = window.rightPane(for: store.threadID)
        let showsInspector = threadRightPane == .tools && thread != nil && window.splitThreadID == nil && chat == nil
        let hidesConversation = columns.hidesConversation && showsInspector
        HStack(alignment: .top, spacing: 0) {
            if !hidesConversation {
                VStack(spacing: 0) {
                    if chat == nil {
                        TopBar {
                            HStack(spacing: 7) {
                                if let thread {
                                    ThreadWorkspaceButton(thread: thread, project: project, missingPath: $missingWorkspacePath).id(thread.id)
                                }
                                Text(verbatim: thread.map(VeilLabels.title) ?? "")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .lineLimit(1)
                                    .help(Text(verbatim: thread.map(VeilLabels.title) ?? ""))
                                    .onTapGesture(count: 2) {
                                        if let thread { window.renamingThread = .init(thread: thread) }
                                    }
                                if let thread, thread.status.isActive || thread.status.needsAttention {
                                    Text(verbatim: VeilLabels.status(thread.status))
                                        .font(.system(size: 12))
                                        .foregroundStyle(VeilTheme.secondaryText)
                                        .fixedSize()
                                }
                                if let thread {
                                    if host.isConnected {
                                        OrchestrationMenu(thread: thread, config: orchestration)
                                    }
                                    Menu { ThreadActions(thread: thread) } label: {
                                        Image(systemName: "ellipsis").font(.system(size: 13)).frame(width: 28, height: 26).contentShape(Rectangle())
                                    }
                                    .menuStyle(.button)
                                    .buttonStyle(HoverHighlightStyle())
                                    .menuIndicator(.hidden)
                                    .fixedSize()
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .help(Text("topbar.actions"))
                                    .accessibilityLabel(Text("topbar.actions"))
                                    .disabled(host.connection != .connected)
                                    .accessibilityIdentifier("thread.actions")
                                }
                            }
                        } trailing: {
                            if thread != nil {
                                ChromeButton("rectangle.grid.1x2", help: "menu.toggle_overview", active: threadRightPane == .overview) {
                                    toggle(.overview)
                                }
                                .accessibilityAddTraits(threadRightPane == .overview ? .isSelected : [])
                                .accessibilityIdentifier("thread.overview")
                                if !showsInspector {
                                    ChromeButton("sidebar.right", help: "menu.toggle_panel", active: false) {
                                        toggle(.tools)
                                    }
                                    .accessibilityIdentifier("thread.tools")
                                }
                            }
                        }
                        TaskThreadBar(thread: thread, onOpenChanges: {
                            window.setRightPane(.tools, for: store.threadID)
                        })
                        ScheduledTaskThreadBar(threadID: store.threadID)
                    }

                    GeometryReader { geometry in
                        let planLayout = FloatingPlanLayout(
                            conversationWidth: geometry.size.width,
                            conversationInset: columns.conversationInset,
                            showsTurnScrubber: chat == nil && store.timeline.userMessages.count > 1
                        )
                        let activePlan = store.failed == nil ? store.timeline.latestPlan : nil
                        let dockedPlan = planLayout.placement == .aboveComposer ? activePlan : nil
                        ZStack(alignment: .bottom) {
                            if let failed = store.failed {
                                ContentUnavailableView {
                                    Label("conversation.unavailable", systemImage: "exclamationmark.triangle")
                                } description: {
                                    Text(verbatim: ErrorText.describe(failed))
                                } actions: {
                                    Button("host.retry") { host.retryThread(store) }.disabled(!host.isConnected)
                                }
                                .padding(.bottom, dockHeight)
                            } else {
                                timeline(viewportHeight: geometry.size.height)
                            }
                            bottomDock(availableHeight: geometry.size.height, draft: draft, dockedPlan: dockedPlan)
                                .disabled(store.failed != nil)
                                .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { dockHeight = $0 }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .overlay(alignment: .topLeading) {
                            if let plan = activePlan, case let .leftGutter(leading, top, cardWidth) = planLayout.placement {
                                PlanPanel(
                                    item: plan,
                                    threadStatus: planThreadStatus,
                                    placement: .floating,
                                    maxHeight: max(160, geometry.size.height - top - FloatingPlanLayout.bottomInset),
                                    expandedPlanID: $expandedPlanID
                                )
                                .frame(width: cardWidth)
                                .padding(.top, top)
                                .padding(.leading, leading)
                            }
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if threadRightPane == .overview, chat == nil, let thread {
                            RightPanel(thread: thread, items: store.timeline.sources, project: project, missingPath: missingWorkspacePath)
                                .frame(width: VeilTheme.Metrics.panelWidth)
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .topTrailing)))
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            if showsInspector, let thread {
                InspectorPanel(
                    thread: thread,
                    turns: Array(store.turns.values),
                    isGit: isGit,
                    settledEdits: settledEdits,
                    reportedChanges: reported,
                    nativeChildren: store.nativeSubagents,
                    browserSpace: store.browserSpace,
                    isFullWidth: hidesConversation,
                    onToggleSidebar: { toggle(.tools) },
                    reviewComments: $draft.reviewComments,
                    focusFilePath: $focusDiffPath,
                    focusTurnID: $focusDiffTurnID
                )
                // Give each thread a fresh store before child viewers start watching.
                .id(thread.id)
                .frame(width: hidesConversation ? nil : columns.inspectorWidth)
                .frame(maxWidth: hidesConversation ? .infinity : nil, maxHeight: .infinity)
                .overlay(alignment: .leading) {
                    if !hidesConversation {
                        Rectangle().fill(VeilTheme.separator).frame(width: 1).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .leading) {
                    if !hidesConversation {
                        ResizeHandle(width: $window.reviewWidth, range: columns.inspectorRange, growsLeading: true)
                            .offset(x: -3)
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .environment(\.chatTerminalTasksByMessage, chatTerminalTasksByMessage)
        .onAppear {
            window.focusComposer()
            host.threadAppeared(store.threadID)
            applyBrowserPresentation(store.browserSpace)
        }
        .onDisappear {
            saveViewState(for: store.threadID)
            detachFindObserver()
            host.threadDisappeared(store.threadID)
        }
        .onChange(of: hidesConversation) { _, hidden in
            if hidden {
                viewport.hiddenScrollAnchor = store.timeline.rows.first { viewport.visibleRowIDs.contains($0.id) }?.id
            }
        }
        .onChange(of: store.threadID) { oldID, _ in
            saveViewState(for: oldID)
            viewport.hiddenScrollAnchor = nil
            viewport.restoredThreadID = nil
            detachFindObserver()
            find.close()
            viewport.visibleRowIDs.removeAll()
        }
        .onChange(of: store.browserSpace) { _, space in
            applyBrowserPresentation(space)
        }
        .onChange(of: chat?.chatID) { _, _ in chatTerminalTasksByMessage = [:] }
        .task(id: chatTerminalTasksLoadKey) { await loadChatTerminalTasks() }
        .sheet(isPresented: Binding(get: { rollbackTargetTurnID != nil }, set: { if !$0 { rollbackTargetTurnID = nil; postRollbackAction = nil } })) {
            rollbackSheet
        }
    }

    private func loadChatTerminalTasks() async {
        guard let chatID = chat?.chatID, host.isConnected else { return }
        let resp = await host.listTasks(VPTaskListRequest.with { $0.onlyTerminal = true; $0.limit = 200 })
        guard !Task.isCancelled, let resp else { return }
        let grouped = Dictionary(grouping: resp.tasks.filter {
            TeamPlan.matchesChat($0, chatID: chatID) && $0.hasSource && !$0.source.messageItemID.isEmpty
        }) { $0.source.messageItemID }
        if chatTerminalTasksByMessage != grouped { chatTerminalTasksByMessage = grouped }
    }

    private func applyBrowserPresentation(_ space: VPBrowserSpace?) {
        guard !isSecondarySplitPane else { return }
        switch window.consumeBrowserPresentation(space: space, hostStartedAtMs: store.hostStartedAtMs, for: store.threadID) {
        case .none:
            break
        case let .present(targetSurface, pageIDs):
            if UserDefaults.standard.bool(forKey: BrowserPreferences.floatAgentPagesKey),
               let targetSurface, let thread, let space, host.surfaceClient != nil {
                window.surfaceWindows.browser(targetSurface, space: space, thread: thread, host: host, owner: window, requested: true)
                return
            }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                window.presentBrowser(surfaceID: targetSurface, pages: pageIDs, for: store.threadID)
            }
        case .hideIfShowingBrowser:
            window.surfaceWindows.finishPresentation(store.threadID)
            if window.rightPane(for: store.threadID) == .tools, window.isShowingBrowser(for: store.threadID) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    window.setRightPane(nil, for: store.threadID)
                }
            }
        }
    }

    private func toggle(_ pane: RightPane) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { window.togglePane(pane, for: store.threadID) }
    }

    private func openFileDiff(_ path: String) {
        focusDiffPath = path
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            window.openTool(.changes, for: store.threadID)
        }
    }

    private func openTurnDiff(_ turnID: String) {
        focusDiffPath = nil
        focusDiffTurnID = turnID
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            window.openTool(.changes, for: store.threadID)
        }
    }

    private func isActivityExpanded(_ rowID: String) -> Bool {
        let contains = expandedActivityGroups.contains(rowID)
        return toolDensity == .detailed ? !contains : contains
    }

    private func toggleActivityExpanded(_ rowID: String) {
        if !expandedActivityGroups.insert(rowID).inserted {
            expandedActivityGroups.remove(rowID)
        }
    }

    private func saveViewState(for threadID: String) {
        let anchor = viewport.pendingRestore ?? store.timeline.rows.first { viewport.visibleRowIDs.contains($0.id) }?.id ?? viewport.hiddenScrollAnchor
        window.threadViewStates[threadID] = WindowModel.ThreadViewMemory(
            expandedTurns: expandedTurns,
            expandedActivityGroups: expandedActivityGroups,
            atBottom: viewport.atBottom,
            anchorRowID: anchor
        )
        if window.threadViewStates.count > 64,
           let oldest = window.threadViewStates.keys.first(where: { $0 != threadID }) {
            window.threadViewStates.removeValue(forKey: oldest)
        }
    }

    private func restoreViewState(for threadID: String, proxy: ScrollViewProxy) {
        viewport.pendingRestore = nil
        if let saved = window.threadViewStates[threadID] {
            expandedTurns = saved.expandedTurns
            expandedActivityGroups = saved.expandedActivityGroups
            viewport.scrollTracker.reset(following: saved.atBottom)
            let shouldShow = viewport.scrollTracker.shouldShowJumpToBottom
            if showsScrollToBottom != shouldShow { showsScrollToBottom = shouldShow }
            if !saved.atBottom, let anchor = saved.anchorRowID {
                viewport.pendingRestore = anchor
            } else {
                viewport.perform(viewport.requestScrollToBottom(animated: false), proxy: proxy, reduceMotion: reduceMotion)
            }
        } else {
            expandedTurns = []
            expandedActivityGroups = []
            viewport.scrollTracker.reset(following: true)
            if showsScrollToBottom { showsScrollToBottom = false }
            viewport.perform(viewport.requestScrollToBottom(animated: false), proxy: proxy, reduceMotion: reduceMotion)
        }
    }

    private func prepareHistory(proxy: ScrollViewProxy) async {
        guard store.snapshotGeneration > 0 else { return }
        let epoch = viewport.navigationEpoch
        if let anchor = viewport.pendingRestore {
            while !store.timeline.rows.contains(where: { $0.id == anchor }), store.hasMoreBefore {
                guard !Task.isCancelled, viewport.navigationEpoch == epoch, await store.loadEarlier(quietly: true) else { return }
            }
            await Task.yield()
            guard !Task.isCancelled, viewport.navigationEpoch == epoch, viewport.pendingRestore == anchor else { return }
            viewport.pendingRestore = nil
            proxy.scrollTo(anchor, anchor: .top)
            return
        }
        // Render the small first snapshot before backfilling. Avoid moving
        // history under a reader, or eagerly paging through large tool output.
        guard viewport.atBottom, store.hasMoreBefore, store.model.order.count < 200 else { return }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        while viewport.navigationEpoch == epoch, viewport.atBottom, !find.isOpen,
              !Task.isCancelled, store.hasMoreBefore, store.model.order.count < 200 {
            guard await store.loadEarlier(limit: min(80, 200 - store.model.order.count), quietly: true) else { return }
            await Task.yield()
        }
    }

    private func revealMatchedRow(_ rowID: String, proxy: ScrollViewProxy) {
        viewport.pendingRestore = nil
        viewport.navigationEpoch &+= 1
        if let foldTurnID = store.timeline.foldTurnID(for: rowID) {
            expandedTurns.insert(foldTurnID)
        }
        if let matched = store.timeline.rows.first(where: { $0.id == rowID }),
           case .activity = matched.unobservedValue {
            if toolDensity == .detailed {
                expandedActivityGroups.remove(rowID)
            } else {
                expandedActivityGroups.insert(rowID)
            }
        }
        viewport.scrollTracker.pauseFollowing()
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                proxy.scrollTo(rowID, anchor: .center)
            }
        }
    }

    private func attachFindObserver() {
        guard findObserverID == nil else { return }
        findObserverID = store.addTimelineObserver { change in
            let root = store.thread?.workspacePath.isEmpty == false ? store.thread?.workspacePath : nil
            switch change {
            case let .patched(rows):
                find.applyPatchedRows(rows, workspaceRoot: root)
            case let .rebuilt(presentation):
                find.applyRebuiltPresentation(presentation, workspaceRoot: root)
            }
        }
    }

    private func detachFindObserver() {
        if let id = findObserverID {
            store.removeTimelineObserver(id)
            findObserverID = nil
        }
    }

    // MARK: Timeline

    private func timelineScroll(viewportHeight: CGFloat, proxy: ScrollViewProxy) -> some View {
        let rowSpacing: CGFloat = chat == nil ? 18 : ChatLayout.rowGap
        let activeTurn = store.activeTurn?.id
        let awaitingUser = awaitingUser
        let workspaceRoot = thread?.workspacePath.isEmpty == false ? thread?.workspacePath : nil
        let isGit = thread?.isGit(project: project) == true
        var rollbackCache: [String: Bool] = [:]
        func cachedCanRollback(_ turnID: String) -> Bool {
            guard !turnID.isEmpty else { return false }
            if let hit = rollbackCache[turnID] { return hit }
            let computed = canRollbackTurn(turnID)
            rollbackCache[turnID] = computed
            return computed
        }
        let currentSelection = thread?.selection ?? VPModelSelection()
        let canRetry = !canStop && canStartMessage
        let scheduleRevision = host.schedules.revision
        let prompts = chatPrompts
        let timeLeads = ThreadPageContent.timeLeads(store.timeline.rows, turns: store.turns, chat: chat) {
            store.timeline.isRowHidden($0, expandedTurns: expandedTurns)
        }
        let groups = chatGroups(expandedTurns: expandedTurns, separators: timeLeads, prompts: prompts)
        return ScrollView {
                VStack(alignment: .leading, spacing: rowSpacing) {
                    if store.hasMoreBefore {
                        Button("conversation.load_earlier") {
                            viewport.scrollTracker.pauseFollowing()
                            let anchor = store.timeline.rows.first?.id
                            Task {
                                let epoch = viewport.navigationEpoch
                                guard await store.loadEarlier(), viewport.navigationEpoch == epoch else { return }
                                if let anchor {
                                    DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
                                }
                            }
                        }
                            .buttonStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity)
                    }
                    TimelineRowStack(store.timeline, expandedTurns: expandedTurns, spacing: rowSpacing) { row in
                        if let gap = timeLeads[row.id] { ChatTimeSeparator(gap: gap) }
                        if store.timeline.workingAnchorRowID == row.id, let workingHeader {
                            WorkingHeaderRowView(workingHeader)
                                .id("working-header")
                        }
                        if let fold = store.timeline.turnFoldsByAnchor[row.id] {
                            TurnFoldRowView(
                                fold,
                                expanded: expandedTurns.contains(fold.turnID),
                                chat: chat != nil,
                                onOpenTurnDiff: isGit ? { openTurnDiff($0) } : nil
                            ) {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                    if !expandedTurns.insert(fold.turnID).inserted {
                                        expandedTurns.remove(fold.turnID)
                                    }
                                }
                            }
                            .equatable()
                            .id(fold.id)
                            if !expandedTurns.contains(fold.turnID) {
                                ForEach(store.timeline.foldedActivityRows[fold.anchorRowID] ?? [], id: \.id) { row in
                                    if case let .activity(group) = row.unobservedValue {
                                        OperationCards(items: group.items)
                                        WorkResultCards(items: group.items, openFileDiff: isGit ? { openFileDiff($0) } : nil, openLog: {
                                            expandedTurns.insert(fold.turnID)
                                            if !isActivityExpanded(row.id) { toggleActivityExpanded(row.id) }
                                        })
                                    }
                                }
                            }
                        }
                        if let task = chat == nil ? nil : returnedTask(row) {
                            // A task came back, a member was asked, a note was written (MA-53 … MA-55).
                            chatLinkRow(task, open: openTask)
                                .id(row.id)
                        } else if !store.timeline.isRowHidden(row.id, expandedTurns: expandedTurns) {
                            let rowTurnActive = row.tracksTurnActive && !awaitingUser && !row.turnID.isEmpty && row.turnID == activeTurn
                            ConversationRow(
                                store: store,
                                row: row,
                                turnActive: rowTurnActive,
                                isLiveTrailing: row.id == store.timeline.liveTrailingActivityRowID,
                                workspaceRoot: workspaceRoot,
                                currentSelection: currentSelection,
                                isTerminalAssistant: store.timeline.terminalAssistantItemIDs.contains(row.id),
                                isActivityExpanded: isActivityExpanded(row.id),
                                isGit: isGit,
                                canRollback: cachedCanRollback(row.turnID),
                                canRetry: canRetry,
                                chat: chatPresentation(for: row, prompts: prompts, grouping: groups[row.id] ?? .init()),
                                scheduleRevision: row.isActivity ? scheduleRevision : 0,
                                planThreadStatus: row.id == store.timeline.latestPlan?.id ? planThreadStatus : nil,
                                onToggleActivityExpanded: { toggleActivityExpanded(row.id) },
                                openFileDiff: isGit ? { openFileDiff($0) } : nil,
                                openTurnDiff: isGit ? { openTurnDiff($0) } : nil,
                                onRollbackTurn: { turnID in
                                    postRollbackAction = nil
                                    rollbackRestoreFiles = isGit
                                    rollbackTargetTurnID = turnID
                                },
                                onEditResend: { requestEditResend($0) },
                                onRetryTurn: { turnID, route in requestRetryTurn(turnID, route: route) }
                            )
                            .equatable()
                            .environment(\.veilChatActivity, chat != nil)
                            .padding(.leading, chat != nil && row.isActivity ? ChatLayout.gutter : 0)
                            .contextMenu {
                                if chat == nil, let info = rowForkRollbackInfo(row) {
                                    Button("thread.action.fork_from_here") {
                                        Task {
                                            if let newID = await host.forkThread(sourceThreadID: store.threadID, upToOrdinal: info.ordinal),
                                               !newID.isEmpty {
                                                window.go(.thread(newID))
                                            }
                                        }
                                    }
                                    if info.canRollback {
                                        Button("thread.action.rollback_before", role: .destructive) {
                                            rollbackRestoreFiles = thread?.isGit(project: project) == true
                                            rollbackTargetTurnID = info.turnID
                                        }
                                    }
                                }
                            }
                            .id(row.id)
                            // The measured end of the timeline stays mounted offscreen.
                            .onGeometryChange(for: Bool.self) { geometry in
                                guard let bounds = geometry.bounds(of: .scrollView) else { return false }
                                return bounds.intersects(CGRect(origin: .zero, size: geometry.size))
                            } action: { visible in
                                if visible {
                                    viewport.visibleRowIDs.insert(row.id)
                                    if row.isUserMessage { visibleMessages.insert(row.id) }
                                } else {
                                    viewport.visibleRowIDs.remove(row.id)
                                    if row.isUserMessage { visibleMessages.remove(row.id) }
                                }
                            }
                            .onDisappear {
                                viewport.visibleRowIDs.remove(row.id)
                                if row.isUserMessage { visibleMessages.remove(row.id) }
                            }
                        }
                    }
                    if store.timeline.workingAnchorRowID == nil, let workingHeader {
                        WorkingHeaderRowView(workingHeader)
                            .id("working-header")
                    }
                    if let bottomLiveStatus {
                        if chat != nil, let activeTurn,
                           let activity = store.timeline.chatActivity(in: activeTurn) {
                            Button {
                                revealMatchedRow(activity.rowID, proxy: proxy)
                            } label: {
                                HStack(spacing: 6) {
                                    BottomLiveStatusView(activity.status)
                                    Image(systemName: "chevron.right").font(.caption2)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, ChatLayout.gutter)
                        } else {
                            BottomLiveStatusView(bottomLiveStatus)
                                .padding(.leading, chat == nil ? 0 : ChatLayout.gutter)
                        }
                    }
                    ForEach(store.resolvedQuestions, id: \.id) { questionRequest in
                        ResolvedQuestionReceiptView(questionRequest)
                    }
                    if let thread, !thread.pipelineTemplate.isEmpty {
                        PipelineResults(thread: thread).id(thread.id)
                    }
                    if !store.recentDecisions.isEmpty {
                        DecisionReceiptsView(store.recentDecisions)
                    }
                    // The scroll target ends *after* the space under the floating
                    // controls. Together with row spacing this leaves a 24 pt gap.
                    Color.clear.frame(height: dockHeight + (chat == nil ? 6 : 14)).id("bottom")
                }
                .frame(maxWidth: chat == nil ? VeilTheme.Metrics.conversationMaxWidth : ChatLayout.column)
                .padding(.horizontal, chat == nil ? columns.conversationInset : ChatLayout.inset)
                .padding(.top, chat == nil ? 20 : 8)
                .frame(maxWidth: .infinity, minHeight: chat == nil ? nil : viewportHeight, alignment: .bottom)
                .modifier(ChatReadMarker(chatID: chat?.chatID, store: store))
                .onGeometryChange(for: ScrollViewportMetrics?.self) { geometry in
                    guard let visible = geometry.bounds(of: .scrollView) else { return nil }
                    return ScrollViewportMetrics.quantized(
                        contentHeight: geometry.size.height,
                        visibleBounds: visible
                    )
                } action: { metrics in
                    guard let metrics else { return }
                    viewport.syncMetrics(metrics, proxy: proxy, reduceMotion: reduceMotion, showsScrollToBottom: &showsScrollToBottom)
                }
            }
    }

    private func timeline(viewportHeight: CGFloat) -> some View {
        let messages = store.timeline.userMessages
        let workspaceRoot = thread?.workspacePath.isEmpty == false ? thread?.workspacePath : nil
        return ScrollViewReader { proxy in
            timelineScroll(viewportHeight: viewportHeight, proxy: proxy)
            .overlay(alignment: .top) {
                if chat != nil {
                    LinearGradient(colors: [VeilTheme.background, VeilTheme.background.opacity(0)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 14)
                        .allowsHitTesting(false)
                }
            }
            .veilScrollInteractionObserver { interacting in
                if interacting {
                    viewport.pendingRestore = nil
                    viewport.navigationEpoch &+= 1
                }
                viewport.syncScrollPhase(interacting: interacting, proxy: proxy, reduceMotion: reduceMotion, showsScrollToBottom: &showsScrollToBottom)
            }
            .environment(\.veilToolDensity, toolDensity)
            .environment(\.veilOpenFileLink, viewport.openFileLinkAction)
            .environment(\.veilOpenWebURL, viewport.openWebURLAction)
            .environment(\.veilOpenBrowser, viewport.openBrowserAction)
            .scrollIndicators(.automatic)
            // Follow new output only when the reader is already at the bottom;
            // agent activity never moves someone's reading position (§5.10).
            .task(id: store.snapshotGeneration) { await prepareHistory(proxy: proxy) }
            .onChange(of: store.timelineRevision) {
                viewport.perform(viewport.handleContentSignal(), proxy: proxy, reduceMotion: reduceMotion)
            }
            .onChange(of: scrollToBottomToken) {
                viewport.pendingRestore = nil
                viewport.navigationEpoch &+= 1
                if showsScrollToBottom { showsScrollToBottom = false }
                viewport.perform(viewport.requestScrollToBottom(animated: false), proxy: proxy, reduceMotion: reduceMotion)
            }
            .onAppear {
                if viewport.restoredThreadID == store.threadID {
                    if viewport.atBottom {
                        viewport.perform(viewport.requestScrollToBottom(animated: false), proxy: proxy, reduceMotion: reduceMotion)
                    } else if let anchor = viewport.hiddenScrollAnchor {
                        viewport.scrollTracker.pauseFollowing()
                        DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
                    }
                } else {
                    viewport.restoredThreadID = store.threadID
                    restoreViewState(for: store.threadID, proxy: proxy)
                }
            }
            .onChange(of: store.threadID) { _, newID in
                viewport.restoredThreadID = newID
                restoreViewState(for: newID, proxy: proxy)
            }
            .onChange(of: window.findRequest) {
                guard !isSecondarySplitPane else { return }
                attachFindObserver()
                find.open(presentation: store.timeline, workspaceRoot: workspaceRoot)
            }
            .overlay(alignment: .topTrailing) {
                if find.isOpen {
                    TimelineFindOverlay(
                        find: find,
                        store: store,
                        workspaceRoot: workspaceRoot,
                        revealRow: { revealMatchedRow($0, proxy: proxy) },
                        onClose: {
                            detachFindObserver()
                            find.close()
                            window.focusComposer()
                        }
                    )
                    .padding(.top, 10)
                    .padding(.trailing, 16)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .overlay(alignment: .leading) {
                if chat == nil, messages.count > 1 {
                    TurnScrubber(messages: messages, visibleMessages: visibleMessages) { id in
                        viewport.scrollTracker.pauseFollowing()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .top) }
                    }
                    .padding(.leading, max(0, columns.conversationInset - 22))
                    .padding(.bottom, dockHeight)
                }
            }
            .overlay(alignment: .bottom) { bottomOverlays(proxy: proxy, reduceMotion: reduceMotion) }
            .modifier(PendingItemScrollModifier(store: store, viewport: viewport, proxy: proxy, reduceMotion: reduceMotion))
        }
    }

    // MARK: Requests, status and composer

    private func bottomDock(availableHeight: CGFloat, draft: ThreadDraftModel, dockedPlan: VPItem?) -> some View {
        @Bindable var draft = draft
        let errorThread = thread.flatMap {
            $0.hasStatusError && [.failed, .cannotRun, .limited, .interrupted].contains($0.status) ? $0 : nil
        }
        let hasRequestArea = errorThread != nil || !store.openRequests.isEmpty || !host.requestDrafts.withdrawnNotices(for: store.threadID).isEmpty
        let effectivePlanHeight = dockedPlan == nil ? 0 : dockedPlanHeight
        // Keep a few lines of conversation visible even with a multiline draft.
        let maxRequestHeight = max(104, min(availableHeight / 2, availableHeight - composerHeight - effectivePlanHeight - 160))
        let activeQuestionOpen: Bool = {
            guard let activeID = host.requestDrafts.activeRequestID(for: store.threadID, among: store.openRequests),
                  let active = store.openRequests.first(where: { $0.id == activeID }),
                  active.kind == .question else { return false }
            return !host.requestDrafts.draft(for: active.id).isCollapsed
        }()
        return VStack(spacing: 12) {
            if hasRequestArea {
                // Keep the same answer fields mounted as the window resizes.
                // Long requests scroll independently of both editor and timeline.
                ScrollView {
                    VStack(spacing: 12) {
                        if let errorThread {
                            let dismiss: (() -> Void)? = errorThread.status == .interrupted && errorThread.statusError.code == VPErrorCode.turnInterruptedByRestart
                                ? { Task { await host.dismissRestartInterruption(thread: store.threadID) } }
                                : nil
                            let needsSetup = errorThread.statusError.recovery.contains(where: {
                                if case .runSetup = $0.kind { true } else { false }
                            })
                            let lastTurn = store.turns.values.max(by: { $0.ordinal < $1.ordinal })
                            let failedTurnID = lastTurn?.status == .failed ? lastTurn?.id : nil
                            let canRetryFailed = errorThread.status == .failed
                                && canStartMessage
                                && !canStop
                                && !preparingRollback
                                && errorThread.restartTurnID.isEmpty
                                && !needsSetup
                                && failedTurnID.map { id in
                                    !id.isEmpty && store.timeline.userMessages.contains(where: { $0.turnID == id })
                                } == true
                            let retryFailed: (() -> Void)? = if canRetryFailed, let failedTurnID {
                                { requestRetryTurn(failedTurnID, route: nil, allowDirectResend: true) }
                            } else {
                                nil
                            }
                            StatusBanner(thread: errorThread, openAgents: { window.go(.agents) }, onRetry: retryFailed, onDismiss: dismiss)
                        }
                        if host.requestDrafts.activeApproval(in: store.threadID, among: store.openRequests) {
                            ApprovalGuide()
                        }
                        RequestDockView(
                            threadID: store.threadID,
                            requests: store.openRequests,
                            draftStore: host.requestDrafts,
                            respond: { id, decision in await host.respond(request: id, decision: decision) }
                        )
                        .environment(\.veilOpenBrowser, viewport.openBrowserAction)
                        .environment(\.veilBrowserVisible, window.rightPane(for: store.threadID) == .tools && window.splitThreadID == nil && window.isShowingBrowser(for: store.threadID))
                    }
                    .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { requestHeight = $0 }
                }
                .disabled(host.connection != .connected)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: requestHeight > 0 ? min(maxRequestHeight, requestHeight) : maxRequestHeight)
            }
            if host.connection != .connected || draft.pending != nil || !draft.saved.isEmpty || draft.saveFailed {
                ConversationDeliveryStatus(draft: draft, store: store, retry: submit)
            }
            if !store.queuedTurns.isEmpty {
                QueuedTurnsStrip(
                    items: queuedDisplayItems,
                    canSteer: chat == nil && running && provider?.capabilities.steer == true,
                    onSteer: { turnID in
                        Task { _ = await host.cancelQueuedTurn(thread: store.threadID, turnID: turnID, steer: true) }
                    },
                    onCancel: { turnID in
                        Task { _ = await host.cancelQueuedTurn(thread: store.threadID, turnID: turnID, steer: false) }
                    }
                )
                .disabled(host.connection != .connected)
            }
            if let thread, !thread.pipelineTemplate.isEmpty {
                PipelineControls(thread: thread)
            } else if let thread, let parent = host.shell.threads[thread.parentThreadID], !parent.pipelineTemplate.isEmpty {
                Button("pipeline.return") { window.go(.thread(parent.id)) }.padding()
            } else if let thread {
                VStack(spacing: 0) {
                    if let dockedPlan {
                        let maxPlanHeight = max(120, min(320, availableHeight - composerHeight - (hasRequestArea ? 200 : 120)))
                        PlanPanel(item: dockedPlan, threadStatus: planThreadStatus, placement: .docked,
                                  maxHeight: maxPlanHeight, expandedPlanID: $expandedPlanID)
                            .padding(.bottom, 10)
                            .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { dockedPlanHeight = $0 }
                    }
                    TaskComposerBanner(thread: thread) {
                        guard !thread.taskID.isEmpty else { return }
                        Task {
                            if await host.reopenTask(id: thread.taskID) != nil {
                                send()
                            }
                        }
                    }
                    ComposerCard(draft: $draft.text, attachments: $draft.attachments, threadRefs: $draft.threadRefs, roleID: $draft.roleID, roles: chat == nil ? OrchestrationRecommendations.selectable(orchestration) : [], route: $draft.route, reviewComments: $draft.reviewComments,
                                 browserPageRefs: $draft.browserPageRefs, browserAnnotations: $draft.browserAnnotations,
                                 workspace: thread.workspacePath.isEmpty ? nil : thread.workspacePath, fileThreadID: thread.id, projectID: thread.projectID.isEmpty ? nil : thread.projectID,
                                 chat: chat,
                                 placeholder: chat?.placeholder ?? String(localized: "composer.placeholder.agent \(provider.map(VeilLabels.instance) ?? VeilLabels.driver(thread.driver))"),
                                 provider: provider, mode: thread.runtimeMode, selection: thread.selection, inThread: true, running: running, canStop: canStop && host.connection == .connected,
                                 enabled: canStartMessage, delivery: $draft.delivery,
                                 focusRequest: isSecondarySplitPane ? 0 : window.focusRequest,
                                 changeMode: { mode in Task { await host.setSelection(thread: thread.id, runtimeMode: mode) } },
                                 changeSelection: { selection in choose(selection, for: thread) },
                                 send: send, stop: stop) {
                        if usesChatJump && showsScrollToBottom {
                            Button { scrollToBottomToken &+= 1 } label: {
                                Image(systemName: "arrow.down.to.line")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(VeilTheme.chatAccent)
                                    .frame(width: 28, height: 28)
                                    .background(VeilTheme.chatSelected, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("conversation.scroll_to_bottom"))
                            .help(Text("conversation.scroll_to_bottom"))
                        }
                        if thread.hasContextUsage {
                            ContextUsageButton(usage: thread.contextUsage, showsTitle: chat != nil && !showsScrollToBottom)
                        }
                        if let chat {
                            ChatDispatchTaskButton(chat: chat, draft: draft, enabled: canStartMessage)
                        }
                    }
                        .opacity(activeQuestionOpen ? 0.65 : 1)
                        .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { composerHeight = $0 }
                        .zIndex(1)
                }
            }
        }
        .task(id: "\(store.threadID)|\(host.isConnected)|\(host.orchestrationRevision)") {
            guard thread?.parentThreadID.isEmpty != false else { orchestration = nil; return }
            let result = await host.orchestration(thread: store.threadID)
            if !Task.isCancelled { orchestration = result }
        }
        .frame(maxWidth: chat == nil ? VeilTheme.Metrics.conversationMaxWidth : ChatLayout.column)
        .padding(.bottom, chat == nil ? 20 : 16)
        .background {
            // Soften text as it passes under the top edge, including when a
            // request is open. Keep the gaps between controls free of text.
            VStack(spacing: 0) {
                LinearGradient(colors: [VeilTheme.background.opacity(0), VeilTheme.background],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 44)
                VeilTheme.background
            }
            .padding(.top, -24)
            .allowsHitTesting(false)
        }
        .padding(.horizontal, chat == nil ? columns.conversationInset : ChatLayout.inset)
        .frame(maxWidth: .infinity)
    }

    private var queuedDisplayItems: [QueuedTurnDisplay] {
        store.queuedTurns.map { entry in
            let preview = (entry.item?.text ?? "")
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let routeLabel: String?
            if let current = thread?.selection, entry.turn.selection != current {
                let targetProvider = host.shell.providers[entry.turn.selection.instanceID]
                let formatted = VeilLabels.selectionModel(entry.turn.selection, in: targetProvider)
                routeLabel = formatted.isEmpty ? targetProvider.map(VeilLabels.instance) : formatted
            } else {
                routeLabel = nil
            }
            return QueuedTurnDisplay(
                id: entry.id,
                preview: preview,
                attachmentCount: entry.item?.attachments.count ?? 0,
                routeLabel: routeLabel,
                isCompaction: entry.item?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "/compact"
            )
        }
    }

    var canStartMessage: Bool {
        host.connection == .connected && !preparingRollback && host.draft(for: store.threadID).pending == nil
    }

    private func send() {
        guard canStartMessage else { return }
        let draft = host.draft(for: store.threadID)
        let mode: VPDelivery = draft.roleID.isEmpty && draft.route == nil && running && provider?.capabilities.steer == true ? draft.delivery : .queue
        let memberID = chat?.mentionedMemberID(in: draft.text) ?? ""
        if let message = draft.beginSend(threadID: store.threadID, delivery: mode, memberID: memberID) {
            submit(message)
        }
    }

    func submit(_ message: OutgoingMessage) {
        let draft = host.draft(for: store.threadID)
        scrollToBottomToken &+= 1
        if showsScrollToBottom { showsScrollToBottom = false }
        Task { await host.send(message, from: draft) }
    }

    private func stop() { Task { await host.interrupt(thread: store.threadID) } }

    /// Another agent takes the thread over from the next message (MA-21); a
    /// permission mode it lacks changes with it, as the picker said (MA-25).
    private func choose(_ selection: VPModelSelection, for thread: VPThreadSummary) {
        let runtimeMode = host.shell.providers[selection.instanceID].flatMap {
            ModelPickerSwitchDiff.modeChange(from: thread.selection.instanceID, to: $0, mode: thread.runtimeMode, inThread: true)
        }
        Task { await host.setSelection(thread: thread.id, selection: selection, runtimeMode: runtimeMode) }
    }
}
