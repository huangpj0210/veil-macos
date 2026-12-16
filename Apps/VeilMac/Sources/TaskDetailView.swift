import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Single reusable Task Detail & Acceptance component shared across Board side/overlay panel,
/// Home & Chat popovers/sheets, and Thread panel (MA-70 ~ MA-78).
struct TaskDetailView: View {
    enum Presentation {
        case sidePanel
        case sheet
        case popover
        case threadPanel
    }

    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let taskID: String
    var presentation: Presentation = .sheet
    var onClose: (() -> Void)? = nil
    var onOpenTask: ((String) -> Void)? = nil

    @State private var detailStore: TaskDetailStore?
    @State private var revisionComment = ""
    @State private var showFullReply = false
    @State private var submitting = false
    @State private var staleDeliveryNotice = false
    @State private var verifying = false
    @State private var pendingVerifyTrust: PendingVerifyTrust?
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var editingTodo = false
    @State private var reqDraft = ""
    @State private var criteriaDraft = ""
    @State private var reviewAttempt = FormAttempt<String>()
    @State private var showWorktreeManager = false
    @FocusState private var commentFocused: Bool

    private struct PendingVerifyTrust: Identifiable {
        let id = UUID()
        let commandName: String
        let commandText: String
        let digest: String
    }

    private var detail: VPTaskDetail? { detailStore?.detail }
    private var summary: VPTaskSummary? { detail?.summary ?? host.shell.tasks[taskID] }
    private var threadReviewComments: [ReviewComment] {
        guard let tid = summary?.threadID, !tid.isEmpty else { return [] }
        return host.draft(for: tid).reviewComments
    }

    var body: some View {
        VStack(spacing: 0) {
            if let summary {
                header(summary)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if summary.stage == .todo {
                            TaskTodoAssigneeBar(summary: summary) { detailStore?.apply($0) }
                        }
                        if !summary.threadID.isEmpty, let thread = host.shell.threads[summary.threadID],
                           !thread.workspaceOverlaps.isEmpty {
                            WorkspaceOverlapCard(thread: thread)
                        }
                        if let detail {
                            requirementsSection(detail)
                            if detail.hasCurrentDelivery {
                                deliverySection(detail)
                            }
                            if !detail.rounds.isEmpty {
                                roundsSection(detail)
                            }
                            if !detail.subtasks.isEmpty {
                                subtasksSection(detail)
                            }
                            if summary.hasSource, summary.source.kind != .unspecified {
                                sourceSection(summary)
                            }
                        } else if detailStore?.loading == true {
                            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                        }
                    }
                    .padding(18)
                }
                Divider()
                footer(summary)
            } else if detailStore?.loading == true {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("task.detail.not_found", systemImage: "checklist")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(VeilTheme.background)
        .onAppear { attachStore() }
        .onDisappear { detailStore?.detach() }
        .onChange(of: taskID) { attachStore() }
        .onChange(of: host.shell.tasks[taskID]) { _, next in
            detailStore?.observeShellSummary(next)
        }
        .onChange(of: host.taskRevision) {
            detailStore?.refresh()
        }
        .onChange(of: host.connection) { _, conn in
            if conn == .connected { detailStore?.refresh() }
        }
        .alert(item: $pendingVerifyTrust) { trust in
            Alert(
                title: Text("task.verify.trust.title"),
                message: Text("task.verify.trust.message \(trust.commandText)"),
                primaryButton: .default(Text("task.verify.trust.confirm")) {
                    runVerify(trustDigest: trust.digest)
                },
                secondaryButton: .cancel(Text("action.cancel"))
            )
        }
        .sheet(isPresented: $showWorktreeManager) {
            if let projectID = summary?.projectID, !projectID.isEmpty {
                WorktreeManager(projectID: projectID)
                    .environment(host)
                    .environment(window)
            }
        }
    }

    // MARK: Header

    private func header(_ summary: VPTaskSummary) -> some View {
        let project = host.shell.projects[summary.projectID]
        let member = TaskStageStyle.assigneeMember(for: summary, host: host)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if editingTitle {
                    TextField("task.title.placeholder", text: $titleDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 15, weight: .semibold))
                        .onSubmit { commitRename() }
                    Button("action.save") { commitRename() }.buttonStyle(PrimaryCapsuleStyle())
                    Button("action.cancel") { editingTitle = false }.buttonStyle(SecondaryCapsuleStyle())
                } else {
                    Text(verbatim: summary.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(2)
                        .onTapGesture(count: 2) {
                            titleDraft = summary.title
                            editingTitle = true
                        }
                    Spacer(minLength: 6)
                    TaskStagePill(stage: summary.stage, roundCount: summary.roundCount)
                    if summary.stage == .done, summary.substate == .returned,
                       let sub = TaskStageStyle.substateLabel(summary.substate) {
                        Text(verbatim: sub)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .accessibilityLabel(Text("action.close"))
                }
            }

            HStack(spacing: 8) {
                if let member {
                    MemberAvatarView(member.author, size: 16, animate: false)
                } else if summary.hasAssignee, !summary.assignee.driver.isEmpty {
                    AgentLogo(summary.assignee.driver, size: 13).foregroundStyle(VeilTheme.secondaryText)
                }
                Text(verbatim: TaskStageStyle.assigneeName(for: summary, host: host))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                if summary.hasAssignee, summary.assignee.usedFallback, !summary.assignee.fallbackFrom.isEmpty {
                    Text("task.fallback_from \(summary.assignee.fallbackFrom)")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VeilTheme.warning.opacity(0.12), in: Capsule())
                }
                if let project {
                    Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                    Label(project.displayName(in: host.shell.projects), systemImage: "folder")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .help(Text(verbatim: project.rootPath))
                }
                if !summary.branch.isEmpty {
                    Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                    Label(summary.branch, systemImage: "arrow.triangle.branch")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if !summary.threadID.isEmpty, presentation != .threadPanel {
                    Button("launch.open_thread") {
                        onClose?()
                        window.go(.thread(summary.threadID))
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    // MARK: Requirements & Acceptance Criteria

    private func requirementsSection(_ detail: VPTaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("task.section.requirements")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer()
                if detail.summary.stage == .todo && !editingTodo {
                    Button("action.edit") {
                        reqDraft = detail.requirements
                        criteriaDraft = detail.acceptanceCriteria
                        editingTodo = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.accent)
                }
            }

            if editingTodo {
                TextEditor(text: $reqDraft)
                    .font(.system(size: 13))
                    .frame(minHeight: 72, maxHeight: 160)
                    .padding(6)
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                Text("task.section.criteria")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField("launch.criteria.placeholder", text: $criteriaDraft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                HStack {
                    Spacer()
                    Button("action.cancel") { editingTodo = false }.buttonStyle(SecondaryCapsuleStyle())
                    Button("action.save") { commitTodoEdits() }.buttonStyle(PrimaryCapsuleStyle())
                }
            } else {
                Text(verbatim: detail.requirements.isEmpty ? detail.summary.title : detail.requirements)
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.primaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if !detail.acceptanceCriteria.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("task.section.criteria")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text(verbatim: detail.acceptanceCriteria)
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.primaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    // MARK: Delivery & 3-Tier Evidence (MA-70, MA-71)

    private func deliverySection(_ detail: VPTaskDetail) -> some View {
        let delivery = detail.currentDelivery
        let hasHostVerify = delivery.hasHostVerification
        let hasTurnCmds = !delivery.commandEvidence.isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("task.section.delivery")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer()
                if delivery.createdAtMs > 0 {
                    Text(verbatim: TaskStageStyle.relativeTime(fromMs: delivery.createdAtMs))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                // Tier 3: Agent Self-Report Summary + expandable full final reply.
                if !delivery.summary.isEmpty || !delivery.finalReplyText.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(verbatim: delivery.summary.isEmpty ? delivery.finalReplyText : delivery.summary)
                            .font(.system(size: 13))
                            .foregroundStyle(VeilTheme.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Text("task.evidence.self_report")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.05), in: Capsule())
                    }
                    if !delivery.finalReplyText.isEmpty, delivery.finalReplyText != delivery.summary {
                        DisclosureGroup(isExpanded: $showFullReply) {
                            Text(verbatim: delivery.finalReplyText)
                                .font(.system(size: 12.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                        } label: {
                            Text("task.delivery.full_reply")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.accent)
                        }
                    }
                }

                // Change stats + View Changes button (MA-76).
                if delivery.hasChangeStats && delivery.changeStats.files > 0 {
                    HStack(spacing: 10) {
                        Text("task.changes.files \(Int(delivery.changeStats.files))")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text(verbatim: "+\(delivery.changeStats.additions)")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(VeilTheme.added)
                        Text(verbatim: "−\(delivery.changeStats.deletions)")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(VeilTheme.removed)
                        Spacer()
                        if !detail.summary.threadID.isEmpty {
                            Button("task.action.view_changes") {
                                openChanges(threadID: detail.summary.threadID)
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                }

                // Tier 1: Host Verification (HS-07).
                if hasHostVerify {
                    let v = delivery.hostVerification
                    let passed = v.exitCode == 0 && !v.invalidated
                    HStack(spacing: 8) {
                        Image(systemName: v.invalidated ? "exclamationmark.triangle" : (passed ? "checkmark.circle.fill" : "xmark.circle.fill"))
                            .foregroundStyle(v.invalidated ? VeilTheme.warning : (passed ? VeilTheme.added : VeilTheme.danger))
                        Text(verbatim: v.commandName.isEmpty ? "verify" : v.commandName)
                            .font(.system(size: 12, weight: .medium).monospaced())
                        Text("task.verify.exit_duration \(Int(v.exitCode)) \(TaskStageStyle.durationText(ms: v.durationMs))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                        if v.invalidated {
                            Text("task.verify.invalidated")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.warning)
                        }
                        Spacer()
                        Text("task.evidence.host_verified")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                }

                // Tier 2: Turn Commands (HS-08).
                if hasTurnCmds {
                    ForEach(delivery.commandEvidence, id: \.itemID) { cmd in
                        HStack(spacing: 8) {
                            Image(systemName: cmd.exitCode == 0 ? "checkmark" : "xmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(cmd.exitCode == 0 ? VeilTheme.added : VeilTheme.danger)
                            Text(verbatim: cmd.command)
                                .font(.system(size: 11.5).monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("task.command.exit \(Int(cmd.exitCode))")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Text(cmd.afterLastFileChange ? "task.command.after_edit" : "task.command.before_edit")
                                .font(.system(size: 10.5))
                                .foregroundStyle(cmd.afterLastFileChange ? VeilTheme.secondaryText : VeilTheme.warning)
                            Spacer()
                            Text("task.evidence.turn_commands")
                                .font(.system(size: 10.5))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                    }
                }

                // Unverified state + Run Verify button (MA-71).
                if !hasHostVerify && !hasTurnCmds {
                    HStack(spacing: 8) {
                        Image(systemName: "shield.slash")
                            .foregroundStyle(VeilTheme.tertiaryText)
                        Text("task.evidence.unverified")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Spacer()
                        if detail.projectHasVerify {
                            verifyButton
                        }
                    }
                } else if detail.projectHasVerify {
                    HStack {
                        Spacer()
                        verifyButton
                    }
                }
            }
            .padding(12)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private var verifyButton: some View {
        Button {
            runVerify(trustDigest: "")
        } label: {
            if verifying {
                ProgressView().controlSize(.mini)
            } else {
                Text("task.action.run_verify")
            }
        }
        .buttonStyle(SecondaryCapsuleStyle())
        .disabled(verifying || host.connection != .connected)
    }

    // MARK: Rounds, Subtasks, Source

    private func roundsSection(_ detail: VPTaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("task.section.rounds")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
            ForEach(detail.rounds, id: \.id) { round in
                Button {
                    guard !detail.summary.threadID.isEmpty else { return }
                    if !round.startItemID.isEmpty {
                        window.pendingScrollItemID = round.startItemID
                    }
                    onClose?()
                    window.go(.thread(detail.summary.threadID))
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("task.round.short \(Int(round.number))")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .frame(width: 52, alignment: .leading)
                        Text(verbatim: roundExecutor(round))
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                        if round.usedFallback && !round.fallbackFrom.isEmpty {
                            Text("task.fallback_from \(round.fallbackFrom)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(VeilTheme.warning)
                        }
                        Spacer(minLength: 4)
                        Text(verbatim: TaskStageStyle.elapsedText(fromMs: round.startedAtMs, toMs: round.completedAtMs))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(VeilTheme.tertiaryText)
                        Text(verbatim: roundOutcomeLine(round))
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(VeilTheme.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func subtasksSection(_ detail: VPTaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("task.section.subtasks")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
            ForEach(detail.subtasks, id: \.id) { sub in
                Button {
                    if let onOpenTask { onOpenTask(sub.id) }
                    else { window.presentedTaskID = sub.id }
                } label: {
                    HStack(spacing: 8) {
                        Circle().fill(TaskStageStyle.tint(for: sub.stage)).frame(width: 7, height: 7)
                        Text(verbatim: sub.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        Spacer()
                        Text(verbatim: TaskStageStyle.assigneeName(for: sub, host: host))
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text(TaskStageStyle.title(for: sub.stage))
                            .font(.system(size: 11))
                            .foregroundStyle(TaskStageStyle.tint(for: sub.stage))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(VeilTheme.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func sourceSection(_ summary: VPTaskSummary) -> some View {
        HStack(spacing: 8) {
            Text("task.section.source")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
            Button { jumpToSource(summary) } label: {
                HStack(spacing: 5) {
                    Image(systemName: sourceIcon(summary.source.kind))
                        .font(.system(size: 11))
                    Text(verbatim: sourceDescription(summary))
                        .font(.system(size: 12))
                }
                .foregroundStyle(VeilTheme.accent)
            }
            .buttonStyle(.plain)
            Spacer()
        }
    }

    // MARK: Footer Actions (MA-73, MA-74, MA-77)

    @ViewBuilder
    private func footer(_ summary: VPTaskSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if staleDeliveryNotice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VeilTheme.warning)
                    Text("task.delivery.stale_notice")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer()
                    Button("task.action.refresh") {
                        staleDeliveryNotice = false
                        detailStore?.refresh()
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    Button("task.action.deliver_current") {
                        deliverCurrent(summary)
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                }
                .padding(10)
                .background(VeilTheme.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            switch summary.stage {
            case .todo:
                let unassigned = !summary.hasAssignee || summary.substate == .unassigned
                HStack {
                    Button("task.action.cancel") { Task { _ = await host.cancelTask(id: summary.id) } }
                        .buttonStyle(SecondaryCapsuleStyle())
                    Spacer()
                    Button("task.action.start") {
                        submitting = true
                        Task {
                            defer { submitting = false }
                            if let updated = await host.startTask(id: summary.id) {
                                detailStore?.apply(updated)
                            }
                        }
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(submitting || host.connection != .connected || unassigned)
                }

            case .inProgress:
                HStack {
                    if summary.substate == .paused {
                        Button("task.action.deliver_current") { deliverCurrent(summary) }
                            .buttonStyle(PrimaryCapsuleStyle())
                    } else if !summary.threadID.isEmpty {
                        Button("composer.stop") {
                            Task { await host.interrupt(thread: summary.threadID) }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                    Spacer()
                    Button("task.action.cancel") { Task { _ = await host.cancelTask(id: summary.id) } }
                        .buttonStyle(SecondaryCapsuleStyle())
                }

            case .needsYou:
                HStack {
                    Button("task.action.cancel") { Task { _ = await host.cancelTask(id: summary.id) } }
                        .buttonStyle(SecondaryCapsuleStyle())
                    Spacer()
                    if !summary.threadID.isEmpty {
                        Button("launch.open_thread") {
                            onClose?()
                            window.go(.thread(summary.threadID))
                        }
                        .buttonStyle(PrimaryCapsuleStyle())
                    }
                }

            case .awaitingReview:
                VStack(alignment: .leading, spacing: 8) {
                    if !threadReviewComments.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "text.bubble").font(.system(size: 11)).foregroundStyle(VeilTheme.accent)
                            Text("task.review.inline_comments \(threadReviewComments.count)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    TextField("task.review.comment_placeholder", text: $revisionComment, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                        .focused($commentFocused)
                    HStack(spacing: 8) {
                        Button("task.action.request_changes") {
                            if combinedRevisionComment.isEmpty {
                                commentFocused = true
                            } else {
                                submitReview(summary, verdict: .changesRequested)
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(submitting || host.connection != .connected || combinedRevisionComment.isEmpty)
                        .keyboardShortcut(.return, modifiers: [.command, .shift])

                        Spacer()

                        Button("task.action.accept") {
                            submitReview(summary, verdict: .accepted)
                        }
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(submitting || host.connection != .connected)
                        .keyboardShortcut(.return, modifiers: .command)
                    }
                }

            case .done:
                VStack(alignment: .leading, spacing: 8) {
                    // MA-77: Integration outlet after acceptance.
                    if summary.substate != .returned {
                        HStack(spacing: 8) {
                            Text(TaskStageStyle.integrationLabel(summary.integration))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(summary.integration == .merged || summary.integration == .applied ? VeilTheme.added : VeilTheme.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.06), in: Capsule())

                            if summary.integration == .unmerged {
                                if summary.isDelegatedSubtask, !summary.threadID.isEmpty {
                                    Button("task.integration.apply_parent") {
                                        Task {
                                            if await host.applySubtaskToParent(
                                                childThreadID: summary.threadID,
                                                parentThreadID: summary.source.threadID,
                                                checkpoint: summary.currentDelivery.checkpoint
                                            ) {
                                                detailStore?.refresh()
                                            }
                                        }
                                    }
                                    .buttonStyle(SecondaryCapsuleStyle())
                                } else if summary.workspaceMode == .worktree, summary.isGit {
                                    Button("task.integration.merge_queue") { showWorktreeManager = true }
                                        .buttonStyle(SecondaryCapsuleStyle())
                                    if !summary.threadID.isEmpty {
                                        Button("task.integration.commit_pr") { openChanges(threadID: summary.threadID) }
                                            .buttonStyle(SecondaryCapsuleStyle())
                                    }
                                } else if summary.workspaceMode == .scratch, !summary.threadID.isEmpty {
                                    Button("thread.action.promote") {
                                        Task { _ = await host.promote(thread: summary.threadID) }
                                    }
                                    .buttonStyle(SecondaryCapsuleStyle())
                                }
                                Button("task.integration.mark_merged") {
                                    Task {
                                        if let updated = await host.setTaskIntegration(taskID: summary.id, integration: .merged) {
                                            detailStore?.apply(updated)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                            }
                            Spacer()
                        }
                    }

                    HStack(spacing: 8) {
                        Button("task.action.reopen") {
                            Task {
                                if let updated = await host.reopenTask(id: summary.id) { detailStore?.apply(updated) }
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        Spacer()
                        if !summary.archived {
                            Button("task.action.archive") {
                                Task {
                                    if let updated = await host.archiveTask(id: summary.id) { detailStore?.apply(updated) }
                                }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                }

            case .cancelled:
                HStack(spacing: 8) {
                    Button("task.action.reopen") {
                        Task {
                            if let updated = await host.reopenTask(id: summary.id) { detailStore?.apply(updated) }
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    Spacer()
                    if !summary.archived {
                        Button("task.action.archive") {
                            Task {
                                if let updated = await host.archiveTask(id: summary.id) { detailStore?.apply(updated) }
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                }

            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: Helpers & Mutations

    private var combinedRevisionComment: String {
        let trimmed = revisionComment.trimmingCharacters(in: .whitespacesAndNewlines)
        let inline = ReviewCommentsFormatter.format(threadReviewComments)
        switch (trimmed.isEmpty, inline.isEmpty) {
        case (true, true): return ""
        case (false, true): return trimmed
        case (true, false): return inline
        case (false, false): return "\(trimmed)\n\n\(inline)"
        }
    }

    private func attachStore() {
        detailStore?.detach()
        detailStore = host.makeTaskDetailStore(for: taskID)
        staleDeliveryNotice = false
    }

    private func commitRename() {
        let next = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTitle = false
        guard !next.isEmpty else { return }
        Task {
            if let updated = await host.updateTask(VPTaskUpdateRequest.with {
                $0.taskID = taskID
                $0.title = next
            }) {
                detailStore?.apply(updated)
            }
        }
    }

    private func commitTodoEdits() {
        editingTodo = false
        Task {
            if let updated = await host.updateTask(VPTaskUpdateRequest.with {
                $0.taskID = taskID
                $0.requirements = reqDraft
                $0.acceptanceCriteria = criteriaDraft
            }) {
                detailStore?.apply(updated)
            }
        }
    }

    private func deliverCurrent(_ summary: VPTaskSummary) {
        submitting = true
        staleDeliveryNotice = false
        Task {
            defer { submitting = false }
            if let updated = await host.deliverTask(id: summary.id) {
                detailStore?.apply(updated)
            }
        }
    }

    private func submitReview(_ summary: VPTaskSummary, verdict: VPTaskReviewVerdict) {
        let deliveryID = summary.currentDelivery.id
        guard !deliveryID.isEmpty else { return }
        let comment = verdict == .changesRequested ? combinedRevisionComment : ""
        let key = "\(summary.id)|\(deliveryID)|\(verdict.rawValue)|\(comment)"
        let cmdID = reviewAttempt.command(for: key)
        submitting = true
        staleDeliveryNotice = false
        Task {
            defer { submitting = false }
            do {
                let res = try await host.reviewTask(
                    taskID: summary.id,
                    deliveryID: deliveryID,
                    verdict: verdict,
                    comment: comment,
                    commandID: cmdID
                )
                reviewAttempt.clear()
                detailStore?.apply(res.task)
                if verdict == .changesRequested {
                    revisionComment = ""
                    if !summary.threadID.isEmpty {
                        host.draft(for: summary.threadID).reviewComments.removeAll()
                    }
                }
            } catch let remote as VPRemoteError {
                if remote.error.code == VPErrorCode.taskDeliveryStale {
                    staleDeliveryNotice = true
                } else {
                    host.presentedError = remote.error
                }
            } catch {
                host.presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
            }
        }
    }

    private func runVerify(trustDigest: String) {
        verifying = true
        Task {
            defer { verifying = false }
            do {
                let res = try await host.verifyTask(
                    taskID: taskID,
                    deliveryID: summary?.currentDelivery.id ?? "",
                    trustDigest: trustDigest
                )
                if res.requiresTrust {
                    pendingVerifyTrust = PendingVerifyTrust(
                        commandName: res.commandName,
                        commandText: res.commandText,
                        digest: res.commandDigest
                    )
                } else {
                    detailStore?.apply(res.task)
                }
            } catch let remote as VPRemoteError {
                host.presentedError = remote.error
            } catch {
                host.presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
            }
        }
    }

    private func openChanges(threadID: String) {
        onClose?()
        window.go(.thread(threadID))
        window.setRightPane(.tools, for: threadID)
    }

    private func jumpToSource(_ summary: VPTaskSummary) {
        let src = summary.source
        switch src.kind {
        case .chatMessage, .chatComposer:
            guard !src.chatID.isEmpty else { return }
            if !src.messageItemID.isEmpty {
                window.pendingScrollItemID = src.messageItemID
            }
            onClose?()
            window.go(.chats(chatID: src.chatID))
        case .delegation:
            if !summary.parentTaskID.isEmpty {
                if let onOpenTask { onOpenTask(summary.parentTaskID) }
                else { window.presentedTaskID = summary.parentTaskID }
            } else if !src.threadID.isEmpty {
                onClose?()
                window.go(host.team.chat(id: src.threadID) != nil ? .chats(chatID: src.threadID) : .thread(src.threadID))
            }
        case .thread:
            if !src.threadID.isEmpty {
                onClose?()
                window.go(.thread(src.threadID))
            }
        default:
            break
        }
    }

    private func roundExecutor(_ round: VPTaskRound) -> String {
        let driver = round.driver.isEmpty ? "" : VeilLabels.driver(round.driver)
        if !round.memberName.isEmpty {
            return driver.isEmpty ? round.memberName : "\(round.memberName) (\(driver))"
        }
        return driver
    }

    private func roundOutcomeLine(_ round: VPTaskRound) -> String {
        let base = TaskStageStyle.roundOutcomeLabel(round.outcome)
        if !round.reviewComment.isEmpty {
            return "\(base): \(round.reviewComment)"
        }
        return base
    }

    private func sourceIcon(_ kind: VPTaskSourceKind) -> String {
        switch kind {
        case .chatMessage, .chatComposer: NavigationSymbol.chats
        case .delegation: "arrow.triangle.branch"
        case .thread: NavigationSymbol.threads
        case .board: NavigationSymbol.board
        case .member: "person"
        default: NavigationSymbol.home
        }
    }

    private func sourceDescription(_ summary: VPTaskSummary) -> String {
        let src = summary.source
        switch src.kind {
        case .chatMessage, .chatComposer:
            if let chat = host.team.chat(id: src.chatID) {
                return chat.title.isEmpty ? String(localized: "task.source.chat") : chat.title
            }
            return String(localized: "task.source.chat")
        case .delegation:
            if !summary.parentTaskID.isEmpty, let parent = host.shell.tasks[summary.parentTaskID] {
                return parent.title
            }
            return String(localized: "task.source.delegation")
        case .thread:
            return String(localized: "task.source.thread")
        case .board:
            return String(localized: "task.source.board")
        case .member:
            return String(localized: "task.source.member")
        default:
            return String(localized: "task.source.home")
        }
    }
}
