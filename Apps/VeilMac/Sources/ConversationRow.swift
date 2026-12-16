import AppKit
import Observation
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

@MainActor @Observable
final class VisibleMessages {
    private(set) var ids: Set<String> = []

    func insert(_ id: String) {
        if !ids.contains(id) {
            ids.insert(id)
        }
    }

    func remove(_ id: String) {
        if ids.contains(id) {
            ids.remove(id)
        }
    }
}

/// Non-observable scroll, visibility, and action coordinator for `ThreadPageContent`.
/// Keeping scroll range, visible row tracking, and environment action tokens out of
/// SwiftUI `@State` prevents scroll/layout feedback loops and preserves `.equatable()`
/// barriers across all descendant `InlineText` and `ActivityGroupView` subtrees.
@MainActor
final class ConversationViewport {
    var scrollTracker = AutoScrollTracker(following: true)
    var atBottom: Bool { scrollTracker.isFollowing }
    var scrollRange: CGFloat { scrollTracker.scrollRange }
    var visibleRowIDs: Set<String> = []
    var hiddenScrollAnchor: String?
    var restoredThreadID: String?
    var pendingRestore: String?
    var navigationEpoch = 0

    func handleMetrics(_ metrics: ScrollViewportMetrics) -> AutoScrollTracker.Action {
        scrollTracker.handleMetrics(metrics, now: ProcessInfo.processInfo.systemUptime)
    }

    func handleScrollPhase(interacting: Bool) -> AutoScrollTracker.Action {
        scrollTracker.handleScrollPhase(interacting: interacting, now: ProcessInfo.processInfo.systemUptime)
    }

    func handleContentSignal() -> AutoScrollTracker.Action {
        scrollTracker.handleContentSignal(now: ProcessInfo.processInfo.systemUptime)
    }

    func requestScrollToBottom(animated: Bool) -> AutoScrollTracker.Action {
        scrollTracker.requestScrollToBottom(animated: animated, now: ProcessInfo.processInfo.systemUptime)
    }

    func perform(_ action: AutoScrollTracker.Action, proxy: ScrollViewProxy, reduceMotion: Bool) {
        switch action {
        case .none:
            return
        case let .scrollToBottom(animated):
            if animated && !reduceMotion {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    func syncMetrics(_ metrics: ScrollViewportMetrics, proxy: ScrollViewProxy, reduceMotion: Bool, showsScrollToBottom: inout Bool) {
        perform(handleMetrics(metrics), proxy: proxy, reduceMotion: reduceMotion)
        let shouldShow = scrollTracker.shouldShowJumpToBottom
        if showsScrollToBottom != shouldShow { showsScrollToBottom = shouldShow }
    }

    func syncScrollPhase(interacting: Bool, proxy: ScrollViewProxy, reduceMotion: Bool, showsScrollToBottom: inout Bool) {
        perform(handleScrollPhase(interacting: interacting), proxy: proxy, reduceMotion: reduceMotion)
        let shouldShow = scrollTracker.shouldShowJumpToBottom
        if showsScrollToBottom != shouldShow { showsScrollToBottom = shouldShow }
    }

    weak var store: ThreadStore?
    weak var window: WindowModel?
    var thread: VPThreadSummary?
    var project: VPProject?
    var reduceMotion = false
    var focusDiffPath: Binding<String?>?

    private(set) lazy var openFileLinkAction = MarkdownFileLinkAction(id: ObjectIdentifier(self)) { [weak self] ref in
        self?.openFileLink(ref)
    }

    private(set) lazy var openWebURLAction = MarkdownWebLinkAction(id: ObjectIdentifier(self)) { [weak self] url in
        self?.openWebURL(url) ?? false
    }

    private(set) lazy var openBrowserAction = TimelineVoidAction(id: ObjectIdentifier(self)) { [weak self] in
        self?.openBrowser()
    }

    func bind(
        store: ThreadStore,
        window: WindowModel,
        thread: VPThreadSummary?,
        project: VPProject?,
        reduceMotion: Bool,
        focusDiffPath: Binding<String?>
    ) {
        self.store = store
        self.window = window
        self.thread = thread
        self.project = project
        self.reduceMotion = reduceMotion
        self.focusDiffPath = focusDiffPath
    }

    func openBrowser() {
        guard let store, let window else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            window.presentBrowser(surfaceID: nil, for: store.threadID)
        }
    }

    private func openWebURL(_ url: URL) -> Bool {
        guard let store, let window, BrowserPreferences.shouldOpenInBuiltInBrowser(url) else { return false }
        window.openBrowserURL(url.absoluteString, for: store.threadID)
        return true
    }

    private func openFileLink(_ ref: MarkdownFileReference) {
        guard let store, let window else { return }
        let workspaceRoot = thread?.workspacePath.isEmpty == false ? thread?.workspacePath : nil
        let isGit = thread?.isGit(project: project) == true
        let changedPaths = isGit ? store.timeline.fileItems.filter(\.isAppliedFileChange).flatMap(\.fileChanges).map(\.path) : []
        let resolution = MarkdownFileLinks.resolve(ref, workspaceRoot: workspaceRoot, changedPaths: changedPaths)
        if let diffPath = resolution.diffPath, isGit {
            focusDiffPath?.wrappedValue = diffPath
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                window.openTool(.changes, for: store.threadID)
            }
        } else if let filePath = resolution.filePath {
            if let workspaceRoot, !workspaceRoot.isEmpty {
                let normalizedRoot = workspaceRoot.hasSuffix("/") ? workspaceRoot : workspaceRoot + "/"
                if filePath.hasPrefix(normalizedRoot) {
                    let relative = String(filePath.dropFirst(normalizedRoot.count))
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        window.openTool(.files, for: store.threadID, filePath: relative)
                    }
                    return
                }
            }
            SafeExternalOpen.open(filePath)
        }
    }
}

/// Ticks for each of the user's messages; click one to jump to it.
struct TurnScrubber: View {
    let messages: [VPItem]
    let visibleMessages: VisibleMessages
    let jump: (String) -> Void

    var body: some View {
        let recent = messages.suffix(40)
        let current = messages.first { visibleMessages.ids.contains($0.id) }?.id
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(recent, id: \.id) { message in
                    Button { jump(message.id) } label: {
                        Capsule()
                            .fill(message.id == current ? VeilTheme.tickActive : VeilTheme.tick)
                            .frame(width: message.id == current ? 12 : 8, height: 2)
                            .frame(width: 16, height: 11, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: String(message.text.prefix(120))))
                    .help(Text(verbatim: String(message.text.prefix(120))))
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.never)
        .frame(width: 16)
        .frame(maxHeight: CGFloat(recent.count) * 11)
    }
}

struct StatusBanner: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var resuming = false
    @State private var togglingResetResume = false
    let thread: VPThreadSummary
    let openAgents: () -> Void
    var onRetry: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(thread.status == .failed ? VeilTheme.danger : VeilTheme.warning)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: ErrorText.describe(thread.statusError))
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if thread.status == .limited, thread.limitResetAtMs > 0 {
                    let date = Date(timeIntervalSince1970: TimeInterval(thread.limitResetAtMs) / 1000)
                    let formatted = Calendar.current.isDateInToday(date)
                        ? date.formatted(date: .omitted, time: .shortened)
                        : date.formatted(date: .abbreviated, time: .shortened)
                    Text("thread.limit_reset_at \(formatted)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            Spacer(minLength: 8)
            if thread.status == .limited, host.isConnected {
                Button(thread.resumeOnReset ? "thread.cancel_resume_on_reset" : "thread.resume_on_reset") {
                    togglingResetResume = true
                    let id = thread.id, enabled = !thread.resumeOnReset
                    Task {
                        defer { togglingResetResume = false }
                        await host.perform { try await $0.resumeOnReset(thread: id, enabled: enabled) }
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(togglingResetResume)
            }
            if !thread.restartTurnID.isEmpty, host.isConnected {
                Button("thread.resume_interrupted") {
                    resuming = true
                    let id = thread.id, turn = thread.restartTurnID
                    Task {
                        defer { resuming = false }
                        await host.perform { try await $0.resume(thread: id, turn: turn) }
                    }
                }.buttonStyle(SecondaryCapsuleStyle()).disabled(resuming)
            }
            if thread.statusError.recovery.contains(where: { if case .runSetup = $0.kind { true } else { false } }) {
                if let target = TeamPlan.setupTarget(thread.statusError), let provider = host.shell.providers[target],
                   let step = SetupNextStep.of(provider, running: false) {
                    switch step {
                    case .configureProviders:
                        Button(step.title) { window.providerSetup = .modelProviders(provider) }
                            .buttonStyle(SecondaryCapsuleStyle())
                    case .logIn where !provider.capabilities.accountLoginTargets.isEmpty:
                        Menu(step.title) { AccountLoginButtons(provider: provider) }.fixedSize()
                    case .logIn, .setUp, .copyCommand, .update:
                        Button(step.title) {
                            Task {
                                guard let plan = await host.setupPlan(instance: provider.id) else { return }
                                window.providerSetup = .login(provider, "", plan)
                            }
                        }.buttonStyle(SecondaryCapsuleStyle())
                    default:
                        Button("banner.open_agents", action: openAgents).buttonStyle(SecondaryCapsuleStyle())
                    }
                } else {
                    Button("banner.open_agents", action: openAgents).buttonStyle(SecondaryCapsuleStyle())
                }
            }
            if thread.statusError.code == VPErrorCode.workspaceFolderDenied || thread.statusError.code == VPErrorCode.workspaceFolderTimeout {
                Button("workspace.permissions.open_settings") { WorkspacePrivacy.openSettings() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            if let onRetry {
                Button("conversation.retry", action: onRetry)
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .help(Text("action.close"))
                .accessibilityLabel(Text("action.close"))
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension VPThreadStatus {
    var needsAttention: Bool {
        switch self {
        case .waitingApproval, .waitingAnswer, .waitingGate, .failed, .limited, .cannotRun, .interrupted, .waitingHandback: true
        default: false
        }
    }
}

/// Reading the observable value here confines streamed text to this row.
struct ConversationRow: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var pendingModeChange: ModeChangeConfirmation?
    let store: ThreadStore
    let row: TimelinePresentation.Row
    let turnActive: Bool
    let isLiveTrailing: Bool
    let workspaceRoot: String?
    let currentSelection: VPModelSelection
    let isTerminalAssistant: Bool
    let isActivityExpanded: Bool
    let isGit: Bool
    let canRollback: Bool
    let canRetry: Bool
    /// Who said it, in a team chat (MA-50).
    var chat: ChatPresentation? = nil
    let scheduleRevision: Int
    var planThreadStatus: VPThreadStatus? = nil
    let onToggleActivityExpanded: () -> Void
    let openFileDiff: ((String) -> Void)?
    let openTurnDiff: ((String) -> Void)?
    let onRollbackTurn: ((String) -> Void)?
    let onEditResend: ((VPItem) -> Void)?
    let onRetryTurn: ((String, VPModelSelection?) -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.store === rhs.store,
              lhs.row === rhs.row,
              lhs.turnActive == rhs.turnActive,
              lhs.isLiveTrailing == rhs.isLiveTrailing,
              lhs.workspaceRoot == rhs.workspaceRoot,
              lhs.isTerminalAssistant == rhs.isTerminalAssistant,
              lhs.isActivityExpanded == rhs.isActivityExpanded,
              lhs.isGit == rhs.isGit,
              lhs.canRollback == rhs.canRollback,
              lhs.scheduleRevision == rhs.scheduleRevision,
              lhs.chat == rhs.chat,
              lhs.planThreadStatus == rhs.planThreadStatus else {
            return false
        }
        if lhs.isTerminalAssistant {
            return lhs.currentSelection == rhs.currentSelection && lhs.canRetry == rhs.canRetry
        }
        return true
    }

    var body: some View {
        let value = row.value
        VStack(alignment: .leading, spacing: 10) {
            if case let .activity(group) = value { OperationCards(items: group.items) }
            if let chat, case let .assistant(item) = value {
                let metadata = isTerminalAssistant ? meta(for: item) : nil
                ChatMessageRow(chat: chat, item: item, store: store, metadata: metadata) {
                    AssistantMessageView(item, meta: metadata,
                                         onFork: isTerminalAssistant ? { fork(from: item) } : nil,
                                         onOpenTurnDiff: isTerminalAssistant ? openTurnDiff : nil,
                                         onRollbackTurn: (isTerminalAssistant && canRollback) ? onRollbackTurn : nil,
                                         retryActions: isTerminalAssistant && canRetry ? retryActions(for: item) : nil).footer
                }
            } else if let chat, case let .user(item) = value {
                ChatMessageRow(chat: chat, item: item, store: store, edit: canRollback ? onEditResend : nil) { EmptyView() }
            } else {
                TimelineRowView(
                    value,
                    turnActive: turnActive,
                    isLiveTrailing: isLiveTrailing && turnActive,
                    workspaceRoot: workspaceRoot,
                    threadTitle: { host.shell.threads[$0]?.title },
                    assistantMeta: isTerminalAssistant ? { meta(for: $0) } : nil,
                    openFileDiff: openFileDiff,
                    onOpenTurnDiff: isTerminalAssistant ? openTurnDiff : nil,
                    onRollbackTurn: (isTerminalAssistant && canRollback) ? onRollbackTurn : nil,
                    isActivityExpanded: isActivityExpanded,
                    onToggleActivityExpanded: onToggleActivityExpanded,
                    loadFullText: { id in Task { await store.loadFullText(itemID: id) } },
                    onFork: isTerminalAssistant ? { fork(from: $0) } : nil,
                    onEditResend: canRollback ? onEditResend : nil,
                    retryActions: (isTerminalAssistant && canRetry) ? { retryActions(for: $0) } : nil,
                    watchCommandOutput: store.watchCommandOutput,
                    planThreadStatus: planThreadStatus,
                    onNoticeAction: handleNoticeAction
                )
                .confirmModeChange($pendingModeChange)
            }

            if case let .activity(group) = value {
                WorkResultCards(items: group.items, openFileDiff: openFileDiff, openLog: onToggleActivityExpanded)
            }

            if case let .activity(group) = value, group.otherToolCount > 0 {
                let entries = ScheduledTaskPayloadParser.extractEntries(from: group.items)
                if !entries.isEmpty {
                    ForEach(entries) { entry in
                        let live = host.schedules.tasksByID[entry.snapshot.id]
                        let displayed = live ?? entry.snapshot
                        ScheduledTaskInlineCard(
                            task: displayed,
                            isDeleted: host.schedules.model.hasSnapshot && live == nil,
                            onEdit: { window.scheduledTaskEditor = .edit(displayed) },
                            onTogglePause: { Task { _ = await host.toggleScheduledTaskPause(displayed) } },
                            onRunNow: { Task { _ = await host.runScheduledTaskNow(id: displayed.id) } },
                            onOpenHub: { window.go(.scheduled) },
                            onDelete: { Task { _ = await host.deleteScheduledTask(id: displayed.id) } }
                        )
                    }
                }
            }
        }
    }

    private func retryActions(for item: VPItem) -> AssistantRetryActions? {
        guard !item.turnID.isEmpty,
              let onRetryTurn,
              store.timeline.userMessages.contains(where: { $0.turnID == item.turnID }) else {
            return nil
        }
        let groups = RetryModelCatalog.groups(
            providers: Array(host.shell.providers.values),
            currentSelection: currentSelection
        )
        let sameSupported = canRollback
        let retryWithModelAvailable = !groups.isEmpty && (canRollback || host.connection == .connected)
        guard sameSupported || retryWithModelAvailable else { return nil }
        return AssistantRetryActions(
            canRetrySame: sameSupported,
            usesRollback: canRollback,
            modelGroups: groups,
            onRetry: sameSupported ? { onRetryTurn(item.turnID, nil) } : nil,
            onRetryWithModel: retryWithModelAvailable ? { selection in onRetryTurn(item.turnID, selection) } : nil
        )
    }

    private func meta(for item: VPItem) -> AssistantMessageMeta? {
        let turn = store.turns[item.turnID]
        let modelLabel: String
        if let turn {
            let provider = host.shell.providers[turn.selection.instanceID]
            modelLabel = VeilLabels.selectionModel(turn.selection, in: provider, fallbackDriver: turn.driver)
        } else {
            modelLabel = ""
        }
        let timestampMs = item.updatedAtMs > 0
            ? item.updatedAtMs
            : ((turn?.completedAtMs ?? 0) > 0 ? (turn?.completedAtMs ?? 0) : item.createdAtMs)
        let usage = turn?.hasUsage == true ? turn?.usage : nil
        let changeStats = (turn?.hasChangeStats == true && (turn?.changeStats.files ?? 0) > 0) ? turn?.changeStats : nil
        guard !modelLabel.isEmpty || timestampMs > 0 || usage != nil || changeStats != nil || !item.turnID.isEmpty else {
            return nil
        }
        return AssistantMessageMeta(
            modelLabel: modelLabel,
            timestampMs: timestampMs,
            turnID: item.turnID,
            usage: usage,
            changeStats: changeStats
        )
    }

    private func fork(from item: VPItem) {
        Task {
            if let newID = await host.forkThread(sourceThreadID: store.threadID, upToOrdinal: item.ordinal),
               !newID.isEmpty {
                window.go(.thread(newID))
            }
        }
    }

    private func handleNoticeAction(_ action: VeilNoticeAction) {
        guard host.connection == .connected else { return }
        switch action {
        case .compactNow:
            let request = VPTurnSendRequest.with {
                $0.threadID = store.threadID
                $0.delivery = .queue
                $0.message = .with {
                    $0.text = "/compact"
                    $0.clientMessageID = UUID().uuidString
                }
            }
            Task {
                let _: VPTurnSendResponse? = await host.call(.turnSend, request)
            }
        case let .switchAgent(driver: targetDriver):
            guard !targetDriver.isEmpty else { return }
            let target = host.shell.providers.values
                .filter { $0.driver == targetDriver && $0.isReady && !$0.isSynthetic }
                .sorted { ($0.isDefault ? 0 : 1, $0.id) < ($1.isDefault ? 0 : 1, $1.id) }
                .first
            guard let target, let thread = host.shell.threads[store.threadID] else { return }
            let nextMode = ModelPickerSwitchDiff.modeChange(from: thread.selection.instanceID, to: target,
                                                            mode: thread.runtimeMode, inThread: true)
            let selection = VPModelSelection.with {
                $0.instanceID = target.id
                if !target.preferences.defaultModel.isEmpty {
                    $0.model = target.preferences.defaultModel
                }
            }
            let apply: () -> Void = {
                guard let current = host.shell.threads[store.threadID], current.selection == thread.selection,
                      current.runtimeMode == thread.runtimeMode, let live = host.shell.providers[target.id], live.isReady,
                      ModelPickerSwitchDiff.modeChange(from: current.selection.instanceID, to: live,
                                                      mode: current.runtimeMode, inThread: true) == nextMode else { return }
                Task { await host.setSelection(thread: store.threadID, selection: selection, runtimeMode: nextMode) }
            }
            if let nextMode {
                pendingModeChange = ModeChangeConfirmation(from: thread.runtimeMode, to: nextMode, target: target,
                                                          selection: selection, apply: apply)
            } else {
                apply()
            }
        }
    }
}

struct TimelineFindOverlay: View {
    let find: TimelineFindController
    let store: ThreadStore
    let workspaceRoot: String?
    let revealRow: (String) -> Void
    let onClose: () -> Void
    @State private var searchID: UUID?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            bar
            if searchID != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("conversation.searching_earlier")
                    Button("action.cancel") { searchID = nil }
                }
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            } else if (store.hasMoreBefore || !store.searchablePreviews.isEmpty),
                      !find.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("conversation.search_earlier") { searchID = UUID() }
            }
        }
        .font(.system(size: 12))
        .onChange(of: find.query) { searchID = nil }
        .task(id: searchID) {
            guard let id = searchID else { return }
            defer { if searchID == id { searchID = nil } }
            let query = find.query
            let known = Set(find.matches)
            let generation = store.snapshotGeneration
            while !Task.isCancelled, find.query == query, store.snapshotGeneration == generation {
                if let preview = store.searchablePreviews.first {
                    guard await store.ensureFullText(itemID: preview) != nil else { return }
                } else {
                    guard store.hasMoreBefore, await store.loadEarlier() else { return }
                }
                guard !Task.isCancelled, searchID == id, store.snapshotGeneration == generation else { return }
                if let match = await find.selectNewMatch(excluding: known, query: query) {
                    revealRow(match)
                    return
                }
            }
        }
    }

    private var bar: some View {
        TimelineFindBar(
            query: Binding(
                get: { find.query },
                set: { newValue in
                    find.setQuery(newValue, presentation: store.timeline, workspaceRoot: workspaceRoot) { firstID in
                        revealRow(firstID)
                    }
                }
            ),
            matchCount: find.matches.count,
            currentIndex: find.matches.isEmpty ? 0 : min(find.currentIndex, find.matches.count - 1),
            onPrevious: {
                if let rowID = find.step(-1) { revealRow(rowID) }
            },
            onNext: {
                if let rowID = find.step(1) { revealRow(rowID) }
            },
            onClose: onClose
        )
    }
}
