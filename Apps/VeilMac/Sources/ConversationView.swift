import AppKit
import SwiftUI
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ThreadPage: View {
    @Environment(HostStore.self) private var host
    let store: ThreadStore
    let columns: WorkspaceColumns

    var body: some View {
        let thread = store.thread ?? host.shell.threads[store.threadID]
        ThreadPageContent(
            store: store,
            columns: columns,
            thread: thread,
            provider: thread.flatMap { host.shell.providers[$0.selection.instanceID] },
            project: thread.flatMap { host.shell.projects[$0.projectID] }
        )
        .equatable()
    }
}

private struct ThreadPageContent: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    let store: ThreadStore
    let columns: WorkspaceColumns
    let thread: VPThreadSummary?
    let provider: VPProviderInstance?
    let project: VPProject?
    @State private var viewport = ConversationViewport()
    @State private var showsScrollToBottom = false
    @State private var scrollToBottomToken = 0
    @State private var visibleMessages = VisibleMessages()
    @State private var requestHeight: CGFloat = 0
    @State private var composerHeight: CGFloat = 0
    @State private var dockedPlanHeight: CGFloat = 0
    @State private var dockHeight: CGFloat = 0
    @State private var expandedTurns: Set<String> = []
    @State private var expandedActivityGroups: Set<String> = []
    @State private var find = TimelineFindController()
    @State private var findObserverID: UUID?
    @State private var rollbackTargetTurnID: String?
    @State private var rollbackRestoreFiles = true
    @State private var postRollbackAction: PostRollbackAction?
    @State private var focusDiffPath: String?
    @State private var focusDiffTurnID: String?
    @AppStorage(TimelineToolDensity.storageKey) private var toolDensityRaw = TimelineToolDensity.standard.rawValue

    private enum PostRollbackAction {
        case edit(text: String, threadRefs: [String])
        case retry(text: String, attachments: [VPAttachment], threadRefs: [String], route: VPModelSelection?)
    }

    private var toolDensity: TimelineToolDensity {
        TimelineToolDensity(rawValue: toolDensityRaw) ?? .standard
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.columns == rhs.columns && lhs.thread == rhs.thread
            && lhs.provider == rhs.provider && lhs.project == rhs.project
    }

    private var running: Bool { store.activeTurn != nil }
    private var canStop: Bool { running || store.hasQueuedTurns }
    private var awaitingUser: Bool {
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
                : .working(startedAtMs: activeTurn.startedAtMs)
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
                || store.timeline.runningTurns.contains(activeTurn.id)
                || store.timeline.liveTrailingActivityRowID != nil
                || store.timeline.streamingReplyTurns.contains(activeTurn.id) {
                return nil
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
        let showsInspector = threadRightPane == .tools && thread != nil && window.splitThreadID == nil
        let hidesConversation = columns.hidesConversation && showsInspector
        HStack(alignment: .top, spacing: 0) {
            if !hidesConversation {
                VStack(spacing: 0) {
                    TopBar {
                        HStack(spacing: 7) {
                            Image(systemName: thread?.projectID.isEmpty == false ? "folder" : "bubble.left")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Text(verbatim: thread.map(VeilLabels.title) ?? "")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)
                                .help(Text(verbatim: thread.map(VeilLabels.title) ?? ""))
                            if let thread, thread.status.isActive || thread.status.needsAttention {
                                Text(verbatim: VeilLabels.status(thread.status))
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .fixedSize()
                            }
                            if let thread {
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

                    ScheduledTaskThreadBar(threadID: store.threadID)

                    GeometryReader { geometry in
                        let planLayout = FloatingPlanLayout(
                            conversationWidth: geometry.size.width,
                            conversationInset: columns.conversationInset,
                            showsTurnScrubber: store.timeline.userMessages.count > 1
                        )
                        let activePlan = store.failed == nil ? store.timeline.latestPlan : nil
                        let dockedPlan = planLayout.placement == .aboveComposer ? activePlan : nil
                        ZStack(alignment: .bottom) {
                            if let failed = store.failed {
                                ContentUnavailableView {
                                    Label("conversation.unavailable", systemImage: "exclamationmark.triangle")
                                } description: {
                                    Text(verbatim: ErrorText.describe(failed))
                                }
                                .padding(.bottom, dockHeight)
                            } else {
                                timeline
                            }
                            bottomDock(availableHeight: geometry.size.height, draft: draft, dockedPlan: dockedPlan)
                                .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { dockHeight = $0 }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .overlay(alignment: .topLeading) {
                            if let plan = activePlan, case let .leftGutter(leading, top, cardWidth) = planLayout.placement {
                                FloatingPlanOverlay(
                                    item: plan,
                                    threadStatus: planThreadStatus,
                                    availableHeight: geometry.size.height,
                                    leading: leading,
                                    top: top,
                                    cardWidth: cardWidth
                                )
                            }
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if threadRightPane == .overview, let thread {
                            RightPanel(thread: thread, items: store.timeline.sources, project: project)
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
                    isFullWidth: hidesConversation,
                    onToggleSidebar: { toggle(.tools) },
                    reviewComments: $draft.reviewComments,
                    focusFilePath: $focusDiffPath,
                    focusTurnID: $focusDiffTurnID
                )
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
        .onAppear {
            window.focusComposer()
            host.threadAppeared(store.threadID)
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
        .task(id: store.timelineRevision) {
            if let space = await host.browserSpace(for: store.threadID),
               window.consumeBrowserPresentSeq(space.presentSeq, for: store.threadID) {
                if space.presentRequested {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        let targetSurface = space.presentSurfaceID.isEmpty ? nil : space.presentSurfaceID
                        window.presentBrowser(surfaceID: targetSurface, for: store.threadID)
                    }
                } else if window.rightPane(for: store.threadID) == .tools, window.isShowingBrowser(for: store.threadID) {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        window.setRightPane(nil, for: store.threadID)
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { rollbackTargetTurnID != nil }, set: { if !$0 { rollbackTargetTurnID = nil; postRollbackAction = nil } })) {
            rollbackSheet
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
        let anchor = store.timeline.rows.first { viewport.visibleRowIDs.contains($0.id) }?.id ?? viewport.hiddenScrollAnchor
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
        if let saved = window.threadViewStates[threadID] {
            expandedTurns = saved.expandedTurns
            expandedActivityGroups = saved.expandedActivityGroups
            viewport.scrollTracker.reset(following: saved.atBottom)
            let shouldShow = viewport.scrollTracker.shouldShowJumpToBottom
            if showsScrollToBottom != shouldShow { showsScrollToBottom = shouldShow }
            if !saved.atBottom, let anchor = saved.anchorRowID {
                DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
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

    private func revealMatchedRow(_ rowID: String, proxy: ScrollViewProxy) {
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

    private var timeline: some View {
        let rows = store.timeline.rows
        let activeTurn = store.activeTurn?.id
        let awaitingUser = awaitingUser
        let messages = store.timeline.userMessages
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
        let canRetry = !canStop && host.connection == .connected
        let scheduleRevision = host.schedules.revision
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if store.hasMoreBefore {
                        Button("conversation.load_earlier") {
                            viewport.scrollTracker.pauseFollowing()
                            let anchor = store.timeline.rows.first?.id
                            Task {
                                await store.loadEarlier()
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
                    ForEach(rows) { row in
                        if store.timeline.workingAnchorRowID == row.id, let workingHeader {
                            WorkingHeaderRowView(workingHeader)
                                .id("working-header")
                        }
                        if let fold = store.timeline.turnFoldsByAnchor[row.id] {
                            TurnFoldRowView(
                                fold,
                                expanded: expandedTurns.contains(fold.turnID),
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
                        }
                        if !store.timeline.isRowHidden(row.id, expandedTurns: expandedTurns) {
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
                            .contextMenu {
                                if let info = rowForkRollbackInfo(row) {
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
                            .onAppear {
                                viewport.visibleRowIDs.insert(row.id)
                                if row.isUserMessage { visibleMessages.insert(row.id) }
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
                        BottomLiveStatusView(bottomLiveStatus)
                    }
                    ForEach(store.resolvedQuestions, id: \.id) { questionRequest in
                        ResolvedQuestionReceiptView(questionRequest)
                    }
                    // The scroll target ends *after* the space under the floating
                    // controls. Together with row spacing this leaves a 24 pt gap.
                    Color.clear.frame(height: dockHeight + 6).id("bottom")
                }
                .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
                .padding(.horizontal, columns.conversationInset)
                .padding(.top, 20)
                .frame(maxWidth: .infinity)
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
            .veilScrollInteractionObserver { interacting in
                viewport.syncScrollPhase(interacting: interacting, proxy: proxy, reduceMotion: reduceMotion, showsScrollToBottom: &showsScrollToBottom)
            }
            .environment(\.veilToolDensity, toolDensity)
            .environment(\.veilOpenFileLink, viewport.openFileLinkAction)
            .environment(\.veilOpenWebURL, viewport.openWebURLAction)
            .environment(\.veilOpenBrowser, viewport.openBrowserAction)
            .scrollIndicators(.automatic)
            // Follow new output only when the reader is already at the bottom;
            // agent activity never moves someone's reading position (§5.12).
            .onChange(of: store.timelineRevision) {
                viewport.perform(viewport.handleContentSignal(), proxy: proxy, reduceMotion: reduceMotion)
            }
            .onChange(of: scrollToBottomToken) {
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
                        }
                    )
                    .padding(.top, 10)
                    .padding(.trailing, 16)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .overlay(alignment: .leading) {
                if messages.count > 1 {
                    TurnScrubber(messages: messages, visibleMessages: visibleMessages) { id in
                        viewport.scrollTracker.pauseFollowing()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .top) }
                    }
                    .padding(.leading, max(0, columns.conversationInset - 22))
                    .padding(.bottom, dockHeight)
                }
            }
            .overlay(alignment: .bottom) {
                if showsScrollToBottom {
                    Button {
                        showsScrollToBottom = false
                        viewport.perform(viewport.requestScrollToBottom(animated: !reduceMotion), proxy: proxy, reduceMotion: reduceMotion)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .frame(width: 30, height: 30)
                            .background(VeilTheme.surfaceRaised, in: Circle())
                            .overlay(Circle().strokeBorder(VeilTheme.border))
                            .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, dockHeight + 12)
                    .help(Text("conversation.scroll_to_bottom"))
                    .accessibilityLabel(Text("conversation.scroll_to_bottom"))
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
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
                                ? { Task { await host.markReviewed(thread: store.threadID) } }
                                : nil
                            StatusBanner(thread: errorThread, openAgents: { window.go(.agents) }, onDismiss: dismiss)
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
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: requestHeight > 0 ? min(maxRequestHeight, requestHeight) : maxRequestHeight)
            }
            if !store.queuedTurns.isEmpty {
                QueuedTurnsStrip(
                    items: queuedDisplayItems,
                    canSteer: running && provider?.capabilities.steer == true,
                    onSteer: { turnID in
                        Task { _ = await host.cancelQueuedTurn(thread: store.threadID, turnID: turnID, steer: true) }
                    },
                    onCancel: { turnID in
                        Task { _ = await host.cancelQueuedTurn(thread: store.threadID, turnID: turnID, steer: false) }
                    }
                )
            }
            if let thread {
                VStack(spacing: 0) {
                    if let dockedPlan {
                        let maxPlanHeight = max(120, min(320, availableHeight - composerHeight - (hasRequestArea ? 200 : 120)))
                        DockedPlanPanel(item: dockedPlan, threadStatus: planThreadStatus, maxExpandedHeight: maxPlanHeight)
                            .padding(.horizontal, 20)
                            .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { dockedPlanHeight = $0 }
                    }
                    ComposerCard(draft: $draft.text, attachments: $draft.attachments, threadRefs: $draft.threadRefs, route: $draft.route, reviewComments: $draft.reviewComments,
                                 browserPageRefs: $draft.browserPageRefs, browserAnnotations: $draft.browserAnnotations,
                                 workspace: thread.workspacePath.isEmpty ? nil : thread.workspacePath, fileThreadID: thread.id, projectID: thread.projectID.isEmpty ? nil : thread.projectID,
                                 placeholder: String(localized: "composer.placeholder.agent \(provider.map(VeilLabels.instance) ?? VeilLabels.driver(thread.driver))"),
                                 provider: provider, mode: thread.runtimeMode, selection: thread.selection, inThread: true, running: running, canStop: canStop,
                                 enabled: host.connection == .connected && !draft.isSending, delivery: $draft.delivery,
                                 focusRequest: isSecondarySplitPane ? 0 : window.focusRequest,
                                 changeMode: { mode in Task { await host.setSelection(thread: thread.id, runtimeMode: mode) } },
                                 changeSelection: { selection in choose(selection, for: thread) },
                                 send: send, stop: stop) {
                        if thread.hasContextUsage { ContextUsageButton(usage: thread.contextUsage) }
                    }
                        .opacity(activeQuestionOpen ? 0.65 : 1)
                        .onGeometryChange(for: CGFloat.self) { ($0.size.height * 2).rounded() / 2 } action: { composerHeight = $0 }
                        .zIndex(1)
                }
            }
        }
        .onAppear {
            host.requestDrafts.reconcile(
                threadID: store.threadID,
                openRequests: store.openRequests,
                resolvedQuestions: store.resolvedQuestions
            )
        }
        .onChange(of: store.openRequests) {
            host.requestDrafts.reconcile(
                threadID: store.threadID,
                openRequests: store.openRequests,
                resolvedQuestions: store.resolvedQuestions
            )
        }
        .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
        .padding(.bottom, 20)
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
        .padding(.horizontal, columns.conversationInset)
        .frame(maxWidth: .infinity)
    }

    private func send() {
        let draft = host.draft(for: store.threadID)
        let userText = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let commentPrefix = ReviewCommentsFormatter.format(draft.reviewComments)
        let browserPrefix = BrowserContextFormatter.format(pages: draft.browserPageRefs, annotations: draft.browserAnnotations)
        let text = [commentPrefix, browserPrefix, userText].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let files = draft.attachments.compactMap(\.attachment)
        guard !draft.isSending, !text.isEmpty || !files.isEmpty else { return }
        draft.isSending = true
        let refs = draft.threadRefs.map(\.id)
        let routeOverride = draft.route
        let mode: VPDelivery = running && provider?.capabilities.steer == true ? draft.delivery : .queue
        scrollToBottomToken &+= 1
        if showsScrollToBottom { showsScrollToBottom = false }
        Task {
            defer { draft.isSending = false }
            guard await host.send(thread: store.threadID, text: text, delivery: mode, attachments: files, threadRefs: refs, route: routeOverride) else { return }
            draft.clear()
        }
    }

    private func stop() { Task { await host.interrupt(thread: store.threadID) } }

    private func canRollbackTurn(_ turnID: String) -> Bool {
        TurnRollbackPolicy.canRollback(
            turnID: turnID,
            threadID: store.threadID,
            threadSelection: thread?.selection,
            currentProvider: provider,
            providers: host.shell.providers,
            turns: store.turns,
            sessionBoundaryTurnOrdinals: store.timeline.sessionBoundaryTurnOrdinals,
            sessionBoundaryTurnIDs: store.timeline.sessionBoundaryTurnIDs,
            isBusy: canStop
        )
    }

    private func rowForkRollbackInfo(_ row: TimelinePresentation.Row) -> (ordinal: UInt64, turnID: String, canRollback: Bool)? {
        guard let ordinal = row.messageOrdinal else { return nil }
        return (ordinal, row.turnID, row.isUserMessage ? canRollbackTurn(row.turnID) : false)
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
                let model = ModelCatalog.model(of: entry.turn.selection, in: targetProvider)
                routeLabel = model.map(VeilLabels.model)
                    ?? (entry.turn.selection.model.isEmpty
                        ? targetProvider.map(VeilLabels.instance)
                        : entry.turn.selection.model)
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

    private func hasFileEditsAtOrAfter(turnID: String) -> Bool {
        guard thread?.isGit(project: project) == true,
              let targetTurn = store.turns[turnID],
              (targetTurn.threadID.isEmpty || targetTurn.threadID == store.threadID) else {
            return false
        }
        return store.turns.values.contains {
            ($0.threadID.isEmpty || $0.threadID == store.threadID)
                && $0.ordinal >= targetTurn.ordinal
                && $0.hasChangeStats && $0.changeStats.files > 0
        }
    }

    private func requestEditResend(_ item: VPItem) {
        guard canRollbackTurn(item.turnID) else { return }
        if item.textTruncated {
            Task {
                let text = await store.ensureFullText(itemID: item.id) ?? item.text
                guard canRollbackTurn(item.turnID) else { return }
                beginEditResend(turnID: item.turnID, text: text, threadRefs: item.threadRefs)
            }
            return
        }
        beginEditResend(turnID: item.turnID, text: item.text, threadRefs: item.threadRefs)
    }

    private func beginEditResend(turnID: String, text: String, threadRefs: [String]) {
        let action = PostRollbackAction.edit(text: text, threadRefs: threadRefs)
        if hasFileEditsAtOrAfter(turnID: turnID) {
            postRollbackAction = action
            rollbackRestoreFiles = true
            rollbackTargetTurnID = turnID
        } else {
            Task {
                if await host.rollbackThread(threadID: store.threadID, targetTurnID: turnID, restoreFiles: false) != nil {
                    applyPostRollbackAction(action)
                }
            }
        }
    }

    private func requestRetryTurn(_ turnID: String, route: VPModelSelection?) {
        guard !canStop,
              let userItem = store.timeline.userMessages.first(where: { $0.turnID == turnID }) else {
            return
        }
        if userItem.textTruncated {
            Task {
                let text = await store.ensureFullText(itemID: userItem.id) ?? userItem.text
                guard !canStop else { return }
                var resolved = userItem
                resolved.text = text
                resolved.textTruncated = false
                beginRetryTurn(turnID: turnID, userItem: resolved, route: route)
            }
            return
        }
        beginRetryTurn(turnID: turnID, userItem: userItem, route: route)
    }

    private func beginRetryTurn(turnID: String, userItem: VPItem, route: VPModelSelection?) {
        if canRollbackTurn(turnID) {
            let action = PostRollbackAction.retry(
                text: userItem.text,
                attachments: userItem.attachments,
                threadRefs: userItem.threadRefs,
                route: route
            )
            if hasFileEditsAtOrAfter(turnID: turnID) {
                postRollbackAction = action
                rollbackRestoreFiles = true
                rollbackTargetTurnID = turnID
            } else {
                Task {
                    if await host.rollbackThread(threadID: store.threadID, targetTurnID: turnID, restoreFiles: false) != nil {
                        applyPostRollbackAction(action)
                    }
                }
            }
        } else if let route {
            applyPostRollbackAction(.retry(
                text: userItem.text,
                attachments: userItem.attachments,
                threadRefs: userItem.threadRefs,
                route: route
            ))
        }
    }

    private func applyPostRollbackAction(_ action: PostRollbackAction) {
        switch action {
        case let .edit(text, threadRefs):
            let draft = host.draft(for: store.threadID)
            draft.text = text
            draft.threadRefs = threadRefs.map { refID in
                DraftThreadRef(id: refID, title: host.shell.threads[refID]?.title ?? VeilLabels.string("timeline.thread_ref"))
            }
            window.focusComposer()
        case let .retry(text, attachments, threadRefs, route):
            let draft = host.draft(for: store.threadID)
            guard !draft.isSending else { return }
            draft.isSending = true
            scrollToBottomToken &+= 1
            if showsScrollToBottom { showsScrollToBottom = false }
            Task {
                defer { draft.isSending = false }
                _ = await host.send(
                    thread: store.threadID,
                    text: text,
                    delivery: .queue,
                    attachments: attachments,
                    threadRefs: threadRefs,
                    route: route
                )
            }
        }
    }

    private var rollbackSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("thread.rollback.title").font(.system(size: 15, weight: .semibold))
            Text("thread.rollback.message").font(.system(size: 13)).foregroundStyle(VeilTheme.secondaryText)
            if thread?.isGit(project: project) == true {
                Toggle("thread.rollback.restore_files", isOn: $rollbackRestoreFiles)
                    .font(.system(size: 13))
            }
            HStack {
                Spacer()
                Button("action.cancel") {
                    postRollbackAction = nil
                    rollbackTargetTurnID = nil
                }
                .buttonStyle(SecondaryCapsuleStyle())
                Button("thread.rollback.confirm", role: .destructive) {
                    guard let turnID = rollbackTargetTurnID else { return }
                    let restore = rollbackRestoreFiles && (thread?.isGit(project: project) == true)
                    let followUp = postRollbackAction
                    postRollbackAction = nil
                    rollbackTargetTurnID = nil
                    Task {
                        if await host.rollbackThread(threadID: store.threadID, targetTurnID: turnID, restoreFiles: restore) != nil,
                           let followUp {
                            applyPostRollbackAction(followUp)
                        }
                    }
                }
                .buttonStyle(DestructiveCapsuleStyle())
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    /// Another agent takes the thread over from the next message (MA-21); a
    /// permission mode it lacks changes with it, as the picker said (MA-25).
    private func choose(_ selection: VPModelSelection, for thread: VPThreadSummary) {
        let modes = host.shell.providers[selection.instanceID]?.capabilities.permissionModes ?? []
        var runtimeMode: VPRuntimeMode?
        if selection.instanceID != thread.selection.instanceID, !modes.isEmpty, !modes.contains(thread.runtimeMode) {
            let fallback = host.shell.providers[selection.instanceID]?.capabilities.modeSupport.fallbackMode(for: thread.runtimeMode) ?? .supervised
            runtimeMode = modes.contains(fallback) ? fallback : .supervised
        }
        Task { await host.setSelection(thread: thread.id, selection: selection, runtimeMode: runtimeMode) }
    }
}
