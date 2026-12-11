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
        let changedPaths = isGit ? store.timeline.fileItems.flatMap(\.fileChanges).map(\.path) : []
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
            NSWorkspace.shared.open(URL(fileURLWithPath: filePath))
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
    let thread: VPThreadSummary
    let openAgents: () -> Void
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(thread.status == .failed ? VeilTheme.danger : VeilTheme.warning)
            Text(verbatim: ErrorText.describe(thread.statusError)).font(.system(size: 13)).foregroundStyle(VeilTheme.primaryText)
            Spacer(minLength: 8)
            if thread.statusError.recovery.contains(where: { if case .runSetup = $0.kind { true } else { false } }) {
                Button("banner.open_agents", action: openAgents).buttonStyle(SecondaryCapsuleStyle())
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
        case .waitingApproval, .waitingAnswer, .waitingGate, .failed, .limited, .cannotRun, .interrupted, .needsReview, .waitingHandback: true
        default: false
        }
    }
}

/// Reading the observable value here confines streamed text to this row.
struct ConversationRow: View, Equatable {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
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
                planThreadStatus: planThreadStatus
            )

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
        let model = turn?.selection.model.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modelLabel: String
        if !model.isEmpty {
            modelLabel = model
        } else if let driver = turn?.driver, !driver.isEmpty {
            modelLabel = VeilLabels.driver(driver)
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
}

struct TimelineFindOverlay: View {
    let find: TimelineFindController
    let store: ThreadStore
    let workspaceRoot: String?
    let revealRow: (String) -> Void
    let onClose: () -> Void

    var body: some View {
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
