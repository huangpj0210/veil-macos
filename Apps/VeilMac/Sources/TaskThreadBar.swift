import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Thin wrapper binding `ThreadStore` to `ThreadPageContent` (moved here to keep `ConversationView.swift` under 1000 lines).
struct ThreadPage: View {
    @Environment(HostStore.self) private var host
    let store: ThreadStore
    let columns: WorkspaceColumns
    /// The team's record of this thread when it is a team chat (MA-50).
    var chat: VPTeamChat? = nil
    /// Opens a task's thread beside the chat (MA-53).
    var openTask: ((String) -> Void)? = nil

    var body: some View {
        let thread = store.thread ?? host.shell.threads[store.threadID]
        ThreadPageContent(
            store: store,
            columns: columns,
            thread: thread,
            provider: thread.flatMap { host.shell.providers[$0.selection.instanceID] },
            project: thread.flatMap { host.shell.projects[$0.projectID] },
            chat: chat.flatMap { ThreadChatConfig(chat: $0, team: host.team.model, turnMemberIDs: Array(Set(store.turns.values.compactMap(\.memberID)))) },
            openTask: openTask
        )
        .equatable()
    }
}

/// Strip below the thread TopBar on task-bound threads (THR-20, MA-76, MA-77).
/// Shows stage, title, assignee, round, Details, View Changes, and inline Accept / Request Changes
/// or post-acceptance Integration outlet while staying inside the thread.
struct TaskThreadBar: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let thread: VPThreadSummary?
    let onOpenChanges: () -> Void

    @State private var detailStore: TaskDetailStore?
    @State private var showDetailPanel = false
    @State private var showWorktreeManager = false
    @State private var submitting = false
    @State private var staleNotice = false

    private var taskID: String { thread?.taskID ?? "" }
    private var summary: VPTaskSummary? {
        guard !taskID.isEmpty else { return nil }
        return host.shell.tasks[taskID] ?? detailStore?.detail?.summary
    }

    var body: some View {
        if !taskID.isEmpty {
            VStack(spacing: 0) {
                if let summary {
                    HStack(spacing: 8) {
                        TaskStagePill(stage: summary.stage, roundCount: summary.roundCount)

                        if let member = TaskStageStyle.assigneeMember(for: summary, host: host) {
                            MemberAvatarView(member.author, size: 15, animate: false)
                        } else if summary.hasAssignee, !summary.assignee.driver.isEmpty {
                            AgentLogo(summary.assignee.driver, size: 12).foregroundStyle(VeilTheme.secondaryText)
                        }

                        Text(verbatim: TaskStageStyle.assigneeName(for: summary, host: host))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)

                        if summary.hasAssignee, summary.assignee.usedFallback, !summary.assignee.fallbackFrom.isEmpty {
                            Text("task.fallback_from \(summary.assignee.fallbackFrom)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(VeilTheme.warning)
                        }

                        if let sub = TaskStageStyle.substateLabel(summary.substate),
                           summary.stage == .inProgress || summary.stage == .needsYou {
                            Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                            Text(verbatim: sub)
                                .font(.system(size: 11.5))
                                .foregroundStyle(summary.stage == .needsYou ? VeilTheme.warning : VeilTheme.secondaryText)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 6)

                        Button("task.action.details") { showDetailPanel = true }
                            .buttonStyle(SecondaryCapsuleStyle())

                        Button("task.action.view_changes", action: onOpenChanges)
                            .buttonStyle(SecondaryCapsuleStyle())

                        stagePrimaryActions(summary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)

                    if staleNotice {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VeilTheme.warning)
                            Text("task.delivery.stale_notice")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.primaryText)
                            Spacer()
                            Button("task.action.deliver_current") {
                                staleNotice = false
                                Task {
                                    if let updated = await host.deliverTask(id: summary.id) {
                                        detailStore?.apply(updated)
                                    }
                                }
                            }
                            .buttonStyle(PrimaryCapsuleStyle())
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 7)
                    }
                }
                Rectangle().fill(VeilTheme.separator.opacity(0.65)).frame(height: 1)
            }
            .background(VeilTheme.background)
            .onAppear { ensureLoaded() }
            .onDisappear { detailStore?.detach() }
            .onChange(of: taskID) { ensureLoaded() }
            .onChange(of: host.shell.tasks[taskID]) { _, next in
                detailStore?.observeShellSummary(next)
            }
            .onChange(of: host.taskRevision) {
                detailStore?.refresh()
            }
            .sheet(isPresented: $showDetailPanel) {
                TaskDetailView(taskID: taskID, presentation: .threadPanel, onClose: { showDetailPanel = false })
                    .frame(minWidth: 560, minHeight: 520)
                    .environment(host)
                    .environment(window)
            }
            .sheet(isPresented: $showWorktreeManager) {
                if let projectID = summary?.projectID, !projectID.isEmpty {
                    WorktreeManager(projectID: projectID)
                        .environment(host)
                        .environment(window)
                }
            }
        }
    }

    @ViewBuilder
    private func stagePrimaryActions(_ summary: VPTaskSummary) -> some View {
        switch summary.stage {
        case .awaitingReview:
            Button("task.action.request_changes") { showDetailPanel = true }
                .buttonStyle(SecondaryCapsuleStyle())
            Button("task.action.accept") { accept(summary) }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(submitting || host.connection != .connected)
        case .inProgress where summary.substate == .paused:
            Button("task.action.deliver_current") {
                Task {
                    if let updated = await host.deliverTask(id: summary.id) {
                        detailStore?.apply(updated)
                    }
                }
            }
            .buttonStyle(PrimaryCapsuleStyle())
        case .done:
            if summary.integration == .unmerged {
                if summary.isDelegatedSubtask, !summary.threadID.isEmpty {
                    Button("task.integration.apply_parent") {
                        Task {
                            _ = await host.applySubtaskToParent(
                                childThreadID: summary.threadID,
                                parentThreadID: summary.source.threadID,
                                checkpoint: summary.currentDelivery.checkpoint
                            )
                        }
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                } else if summary.workspaceMode == .worktree, summary.isGit {
                    Button("task.integration.merge_queue") { showWorktreeManager = true }
                        .buttonStyle(PrimaryCapsuleStyle())
                } else if summary.workspaceMode == .scratch, !summary.threadID.isEmpty {
                    Button("thread.action.promote") {
                        Task { _ = await host.promote(thread: summary.threadID) }
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                }
            } else {
                Text(TaskStageStyle.integrationLabel(summary.integration))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(VeilTheme.added)
            }
        default:
            EmptyView()
        }
    }

    private func ensureLoaded() {
        detailStore?.detach()
        guard !taskID.isEmpty else { detailStore = nil; return }
        detailStore = host.makeTaskDetailStore(for: taskID)
    }

    private func accept(_ summary: VPTaskSummary) {
        let deliveryID = summary.currentDelivery.id
        guard !deliveryID.isEmpty else { return }
        submitting = true
        staleNotice = false
        Task {
            defer { submitting = false }
            do {
                let res = try await host.reviewTask(taskID: summary.id, deliveryID: deliveryID, verdict: .accepted)
                detailStore?.apply(res.task)
            } catch let remote as VPRemoteError {
                if remote.error.code == VPErrorCode.taskDeliveryStale {
                    staleNotice = true
                } else {
                    host.presentedError = remote.error
                }
            } catch {
                host.presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
            }
        }
    }
}

/// Composer hint & Reopen-and-Send banner on task-bound threads (THR-21).
struct TaskComposerBanner: View {
    @Environment(HostStore.self) private var host
    let thread: VPThreadSummary?
    let onReopenAndSend: () -> Void

    @State private var detail: VPTaskDetail?

    private var taskID: String { thread?.taskID ?? "" }
    private var stage: VPTaskStage? {
        guard !taskID.isEmpty else { return nil }
        return host.shell.tasks[taskID]?.stage ?? detail?.summary.stage
    }

    var body: some View {
        Group {
            if let stage {
                switch stage {
                case .awaitingReview:
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.uturn.left.circle")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.badge)
                        Text("task.composer.awaiting_review_hint")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)

                case .done, .cancelled:
                    HStack(spacing: 10) {
                        Image(systemName: stage == .done ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(TaskStageStyle.tint(for: stage))
                        Text(stage == .done ? "task.composer.closed_done" : "task.composer.closed_cancelled")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Spacer()
                        Button("task.composer.reopen_and_send", action: onReopenAndSend)
                            .buttonStyle(PrimaryCapsuleStyle())
                            .disabled(host.connection != .connected)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                    .padding(.bottom, 6)

                default:
                    EmptyView()
                }
            }
        }
        .task(id: "\(taskID)|\(host.taskRevision)|\(host.shell.tasks[taskID]?.stage.rawValue ?? 0)") {
            guard !taskID.isEmpty, host.shell.tasks[taskID] == nil else {
                detail = nil
                return
            }
            detail = try? await host.getTask(id: taskID)
        }
    }
}

struct ChatReadMarker: ViewModifier {
    let chatID: String?
    let store: ThreadStore
    @Environment(HostStore.self) private var host
    @Environment(\.controlActiveState) private var focus
    @State private var atBottom = false

    private var completion: Int64? {
        guard let chatID, let thread = store.thread, thread.id == chatID else { return nil }
        return TeamPlan.seenCompletion(thread, atBottom: atBottom, focused: focus == .key,
                                       live: host.isConnected && store.snapshotGeneration > 0)
    }

    func body(content: Content) -> some View {
        content.onGeometryChange(for: Bool.self) { geo in
            guard chatID != nil, let visible = geo.bounds(of: .scrollView) else { return false }
            return visible.height > 0 && visible.maxY >= geo.size.height - 2
        } action: { atBottom = $0 }
        .onChange(of: completion, initial: true) { _, value in
            if let chatID, let value { TeamSeen.shared.markSeen(chatID, through: value) }
        }
    }
}

struct PendingItemScrollModifier: ViewModifier {
    @Environment(WindowModel.self) private var window
    let store: ThreadStore
    let viewport: ConversationViewport
    let proxy: ScrollViewProxy
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: window.pendingScrollItemID, initial: true) { _, targetID in
                scrollIfPresent(targetID)
            }
            .onChange(of: store.timeline.sources.count) {
                scrollIfPresent(window.pendingScrollItemID)
            }
    }

    private func scrollIfPresent(_ targetID: String?) {
        guard let targetID, !targetID.isEmpty,
              store.timeline.sources.contains(where: { $0.id == targetID }) else { return }
        window.pendingScrollItemID = nil
        viewport.scrollTracker.pauseFollowing()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }
}
