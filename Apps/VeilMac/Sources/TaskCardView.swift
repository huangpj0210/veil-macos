import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Reusable live task card rendered on the Board Tasks view (MA-82) and in Team Chat timelines (MA-90).
/// Shows title, assignee (+ fallback), project/branch, substate/block reason, timing,
/// plus optional change stats, evidence badge, subtask progress, and one primary stage action.
struct TaskCardView: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let task: VPTaskSummary
    var selected: Bool = false
    var compact: Bool = false
    var onSelect: (() -> Void)? = nil

    @State private var hovering = false
    @State private var busy = false
    @State private var showWorktreeManager = false

    private var project: VPProject? { host.shell.projects[task.projectID] }
    private var member: VPTeamMember? { TaskStageStyle.assigneeMember(for: task, host: host) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header + body clickable to open task detail.
            Button {
                if let onSelect { onSelect() }
                else { window.presentedTaskID = task.id }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        if compact {
                            Circle()
                                .fill(TaskStageStyle.tint(for: task.stage))
                                .frame(width: 7, height: 7)
                                .padding(.top, 5)
                        }
                        Text(verbatim: task.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        if task.roundCount > 1 {
                            Text("task.round.short \(Int(task.roundCount))")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                    }

                    // Assignee + project/branch metadata row.
                    HStack(spacing: 6) {
                        if let member {
                            MemberAvatarView(member.author, size: 15, animate: false)
                        } else if task.hasAssignee, !task.assignee.driver.isEmpty {
                            AgentLogo(task.assignee.driver, size: 12).foregroundStyle(VeilTheme.secondaryText)
                        }
                        Text(verbatim: TaskStageStyle.assigneeName(for: task, host: host))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                        if task.hasAssignee, task.assignee.usedFallback, !task.assignee.fallbackFrom.isEmpty {
                            Text("task.fallback_from \(task.assignee.fallbackFrom)")
                                .font(.system(size: 10))
                                .foregroundStyle(VeilTheme.warning)
                                .lineLimit(1)
                        }
                        if let project {
                            Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                            Text(verbatim: project.displayName(in: host.shell.projects))
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .lineLimit(1)
                                .help(Text(verbatim: project.rootPath))
                        }
                        if !task.branch.isEmpty {
                            Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                            Text(verbatim: task.branch)
                                .font(.system(size: 10.5).monospaced())
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }

                    // Substate + timing row.
                    HStack(spacing: 6) {
                        Text(verbatim: TaskStageStyle.statusLabel(for: task))
                            .font(.system(size: 11))
                            .foregroundStyle(task.stage == .needsYou ? VeilTheme.warning : VeilTheme.secondaryText)
                            .lineLimit(1)
                        if task.subtaskTotal > 0 {
                            Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                            Text("home.subtask_progress \(Int(task.subtaskDone)) \(Int(task.subtaskTotal))")
                                .font(.system(size: 11))
                                .foregroundStyle(task.subtaskNeedsYou > 0 ? VeilTheme.warning : VeilTheme.secondaryText)
                        }
                        Spacer(minLength: 4)
                        TimelineView(.periodic(from: .now, by: task.stage == .inProgress ? 1 : 60)) { context in
                            Text(verbatim: timingLabel(now: context.date))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                        }
                    }

                    // Conditional metrics: change stats + evidence badge.
                    if task.hasCurrentDelivery && (task.currentDelivery.changeStats.files > 0 || task.stage == .awaitingReview || task.stage == .done) {
                        let del = task.currentDelivery
                        HStack(spacing: 6) {
                            if del.changeStats.files > 0 {
                                Text("task.changes.files \(Int(del.changeStats.files))")
                                    .font(.system(size: 11))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                Text(verbatim: "+\(del.changeStats.additions)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(VeilTheme.added)
                                Text(verbatim: "−\(del.changeStats.deletions)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(VeilTheme.removed)
                            }
                            Spacer(minLength: 4)
                            if task.stage == .awaitingReview || del.evidenceLevel != .unspecified {
                                Text(TaskStageStyle.evidenceLabel(del.evidenceLevel))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(TaskStageStyle.evidenceTint(del.evidenceLevel))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(TaskStageStyle.evidenceTint(del.evidenceLevel).opacity(0.12), in: Capsule())
                            }
                        }
                    }

                    // MA-79: File overlap hint from existing workspace conflict radar.
                    let overlaps = task.workspaceOverlaps.isEmpty
                        ? (host.shell.threads[task.threadID]?.workspaceOverlaps ?? [])
                        : task.workspaceOverlaps
                    if let first = overlaps.first {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                            Text("workspace.overlap.card \(Int(first.paths))")
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(VeilTheme.warning)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Single primary action per stage (§4.5, MA-82).
            primaryActionRow
        }
        .padding(compact ? 10 : 12)
        .background(selected ? VeilTheme.rowSelected : (hovering ? VeilTheme.surface : VeilTheme.background),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? VeilTheme.accent : VeilTheme.border, lineWidth: selected ? 1.2 : 1)
        )
        .onHover { hovering = $0 }
        .contextMenu { cardContextMenu }
        .sheet(isPresented: $showWorktreeManager) {
            if !task.projectID.isEmpty {
                WorktreeManager(projectID: task.projectID)
                    .environment(host)
                    .environment(window)
            }
        }
    }

    @ViewBuilder
    private var primaryActionRow: some View {
        switch task.stage {
        case .todo:
            let unassigned = !task.hasAssignee || task.substate == .unassigned
            HStack {
                if unassigned {
                    Text("task.substate.unassigned")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.warning)
                }
                Spacer()
                Button(unassigned ? "task.action.details" : "task.action.start") {
                    if unassigned {
                        if let onSelect { onSelect() } else { window.presentedTaskID = task.id }
                    } else {
                        busy = true
                        Task {
                            defer { busy = false }
                            _ = await host.startTask(id: task.id)
                        }
                    }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(!unassigned && (busy || !host.isConnected))
            }

        case .needsYou:
            needsYouAction

        case .awaitingReview:
            HStack {
                Spacer()
                Button("task.action.review_delivery") {
                    if let onSelect { onSelect() }
                    else { window.presentedTaskID = task.id }
                }
                .buttonStyle(PrimaryCapsuleStyle())
            }

        case .done:
            if task.substate != .returned {
                HStack(spacing: 6) {
                    Text(TaskStageStyle.integrationLabel(task.integration))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(task.integration == .merged || task.integration == .applied ? VeilTheme.added : VeilTheme.secondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                    Spacer()
                    if task.integration == .unmerged {
                        if task.isDelegatedSubtask, !task.threadID.isEmpty {
                            Button("task.integration.apply_parent") {
                                Task {
                                    _ = await host.applySubtaskToParent(
                                        childThreadID: task.threadID,
                                        parentThreadID: task.source.threadID,
                                        checkpoint: task.currentDelivery.checkpoint
                                    )
                                }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        } else if task.workspaceMode == .worktree, task.isGit {
                            Button("task.integration.merge_queue") { showWorktreeManager = true }
                                .buttonStyle(SecondaryCapsuleStyle())
                        } else if task.workspaceMode == .scratch, !task.threadID.isEmpty {
                            Button("thread.action.promote") {
                                Task { _ = await host.promote(thread: task.threadID) }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                }
            }

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var needsYouAction: some View {
        let store = task.threadID.isEmpty ? nil : host.cachedThreadStore(for: task.threadID)
        let req = AttentionRules.blocker(for: task, among: store?.openRequests ?? [])
        if let req, !AttentionRules.summary(req).isEmpty {
            let summary = HiddenControlVisuals.visualize(AttentionRules.summary(req))
            Text(verbatim: summary)
                .font(req.command.isEmpty ? .system(size: 12) : .system(size: 11.5, design: .monospaced))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(3)
                .help(Text(verbatim: summary))
        }
        if let req, AttentionRules.quickAction(for: req) == .approve {
            let decisions = AttentionRules.decisions(for: req)
            HStack(spacing: 6) {
                Spacer()
                Button("request.decline") {
                    busy = true
                    Task {
                        defer { busy = false }
                        _ = await host.respond(request: req.id, decision: decisions.decline)
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(busy || !host.isConnected)
                Button("request.approve") {
                    busy = true
                    Task {
                        defer { busy = false }
                        _ = await host.respond(request: req.id, decision: decisions.accept)
                    }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(busy || !host.isConnected)
            }
        } else if let thread = host.shell.threads[task.threadID],
                  let parent = BoardColumn.requestAncestor(thread, threads: host.shell.threads) {
            ParentRequestButton(thread: thread, parent: parent)
        } else if !task.threadID.isEmpty {
            HStack {
                Spacer()
                Button("launch.open_thread") { window.go(.thread(task.threadID)) }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
        }
    }

    @ViewBuilder
    private var cardContextMenu: some View {
        Button("task.action.details") {
            if let onSelect { onSelect() }
            else { window.presentedTaskID = task.id }
        }
        if !task.threadID.isEmpty {
            Button("launch.open_thread") { window.go(.thread(task.threadID)) }
        }
        Button("task.action.copy") { copyTaskToDraft() }
        Divider()
        if task.stage == .inProgress {
            if task.substate == .paused {
                Button("task.action.deliver_current") { Task { _ = await host.deliverTask(id: task.id) } }
            } else if !task.threadID.isEmpty {
                Button("composer.stop") { Task { await host.interrupt(thread: task.threadID) } }
            }
        }
        if task.stage == .done || task.stage == .cancelled {
            Button("task.action.reopen") { Task { _ = await host.reopenTask(id: task.id) } }
            if !task.archived {
                Button("task.action.archive") { Task { _ = await host.archiveTask(id: task.id) } }
            }
        } else {
            Button("task.action.cancel") { Task { _ = await host.cancelTask(id: task.id) } }
            if !task.threadID.isEmpty {
                Button("task.action.untrack") { Task { _ = await host.untrackTask(id: task.id) } }
            }
        }
    }

    /// MA-67: Copy Task prefills the shared LaunchDraft with the task's requirements, criteria, assignee, and project.
    private func copyTaskToDraft() {
        Task {
            let detail = try? await host.getTask(id: task.id)
            var next = window.launchDraft
            next.text = detail?.requirements ?? task.title
            next.acceptanceCriteria = detail?.acceptanceCriteria ?? ""
            next.projectID = task.projectID
            next.intent = .task
            if task.hasAssignee {
                switch task.assignee.kind {
                case .member:
                    next.assignee = .member(id: task.assignee.memberID)
                case .agent:
                    next.assignee = .agent(task.assignee.selection)
                default:
                    break
                }
            }
            window.launchDraft = next
            window.openLaunchDraft()
        }
    }

    private func timingLabel(now: Date) -> String {
        switch task.stage {
        case .todo:
            return TaskStageStyle.relativeTime(fromMs: task.createdAtMs, now: now)
        case .inProgress:
            return TaskStageStyle.elapsedText(fromMs: task.startedAtMs > 0 ? task.startedAtMs : task.createdAtMs, now: now)
        case .needsYou:
            return TaskStageStyle.relativeTime(fromMs: task.blockedSinceMs > 0 ? task.blockedSinceMs : task.updatedAtMs, now: now)
        case .awaitingReview:
            return TaskStageStyle.relativeTime(fromMs: task.deliveredAtMs > 0 ? task.deliveredAtMs : task.updatedAtMs, now: now)
        case .done, .cancelled:
            return TaskStageStyle.relativeTime(fromMs: task.completedAtMs > 0 ? task.completedAtMs : task.updatedAtMs, now: now)
        default:
            return ""
        }
    }
}
