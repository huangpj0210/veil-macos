import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Shared handoff text, diff stats, and detail-loading rules for task cards rendered in team chat.
private enum ChatTaskHandoff {
    static func cleanSummary(_ raw: String) -> String {
        TeamPlan.replyParts(raw).body
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func matchingDetailDelivery(task: VPTaskSummary?, detail: VPTaskDetail?) -> VPTaskDelivery? {
        guard let detail, detail.hasCurrentDelivery else { return nil }
        if let task {
            guard task.hasCurrentDelivery else { return nil }
            if !task.currentDelivery.id.isEmpty, !detail.currentDelivery.id.isEmpty,
               detail.currentDelivery.id != task.currentDelivery.id {
                return nil
            }
        }
        return detail.currentDelivery
    }

    static func deliverySummary(
        task: VPTaskSummary?,
        detail: VPTaskDetail?,
        thread: VPThreadSummary?,
        title: String,
        allowThreadFallback: Bool
    ) -> String? {
        let normalizedTitle = cleanSummary(title)
        func accept(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let cleaned = cleanSummary(raw)
            guard !cleaned.isEmpty else { return nil }
            if !normalizedTitle.isEmpty, cleaned.caseInsensitiveCompare(normalizedTitle) == .orderedSame {
                return nil
            }
            return cleaned
        }

        if let task, task.hasCurrentDelivery, let summary = accept(task.currentDelivery.summary) {
            return summary
        }
        if let delivery = matchingDetailDelivery(task: task, detail: detail) {
            if let summary = accept(delivery.summary) { return summary }
            if let reply = accept(delivery.finalReplyText) { return reply }
        }
        let canUseThread = allowThreadFallback
            || task?.hasCurrentDelivery == true
            || task?.stage == .awaitingReview
            || task?.stage == .done
        if canUseThread, let thread, !thread.status.isActive,
           let summary = accept(thread.completionSummary) {
            return summary
        }
        return nil
    }

    static func changeStats(task: VPTaskSummary?, detail: VPTaskDetail?) -> VPChangeStats? {
        if let task, task.hasCurrentDelivery, task.currentDelivery.hasChangeStats,
           task.currentDelivery.changeStats.files > 0 {
            return task.currentDelivery.changeStats
        }
        if let delivery = matchingDetailDelivery(task: task, detail: detail),
           delivery.hasChangeStats, delivery.changeStats.files > 0 {
            return delivery.changeStats
        }
        return nil
    }

    static func needsDetailFetch(shellSummary: VPTaskSummary?, loadedDetail: VPTaskDetail?) -> Bool {
        guard let live = shellSummary else { return true }
        guard live.hasCurrentDelivery else { return false }
        guard cleanSummary(live.currentDelivery.summary).isEmpty else { return false }
        if let detail = loadedDetail, detail.hasCurrentDelivery,
           !live.currentDelivery.id.isEmpty, detail.currentDelivery.id == live.currentDelivery.id {
            return false
        }
        return true
    }

    static func evidenceIcon(for level: VPTaskEvidenceLevel) -> String {
        switch level {
        case .hostVerified: "checkmark.shield.fill"
        case .hostVerifyFailed: "xmark.shield.fill"
        case .turnCommands: "terminal"
        default: "shield.slash"
        }
    }
}

/// Horizontal wrapping layout with vertical row centering so compact metadata chips and action
/// buttons wrap cleanly on narrow split panes without truncating labels.
private struct HandoffWrapLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let frames = layoutFrames(maxWidth: maxWidth, subviews: subviews)
        let width = frames.reduce(CGFloat.zero) { max($0, $1.maxX) }
        let height = frames.reduce(CGFloat.zero) { max($0, $1.maxY) }
        return CGSize(width: maxWidth.isFinite ? min(maxWidth, width) : width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = layoutFrames(maxWidth: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY),
                anchor: .leading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func layoutFrames(maxWidth: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var rowStart = 0

        func alignCurrentRow() {
            for index in rowStart..<frames.count {
                frames[index].origin.y = y + (rowHeight - frames[index].height) / 2
            }
        }

        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if maxWidth.isFinite, size.width > maxWidth {
                size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            }
            if x > 0, maxWidth.isFinite, x + size.width > maxWidth {
                alignCurrentRow()
                rowStart = frames.count
                y += rowHeight + verticalSpacing
                x = 0
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        alignCurrentRow()
        return frames
    }
}

/// MA-90 / MA-92 / MA-93: Live task card rendered inline in a team chat timeline for both
/// `task.created` notices and `role.returned` delegation returns bound to a task.
struct ChatTimelineTaskCard: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let taskID: String
    let threadID: String
    let fallbackTitle: String
    var openSplit: ((String) -> Void)? = nil

    @State private var loadedDetail: VPTaskDetail?
    @State private var loadedKey = ""

    private var resolvedTaskID: String {
        if !taskID.isEmpty { return taskID }
        if !threadID.isEmpty {
            if let live = host.shell.task(forThread: threadID) { return live.id }
            if let tid = host.shell.threads[threadID]?.taskID, !tid.isEmpty { return tid }
        }
        return ""
    }

    private var shellSummary: VPTaskSummary? {
        let id = resolvedTaskID
        if !id.isEmpty, let active = host.shell.tasks[id] { return active }
        if !threadID.isEmpty, let byThread = host.shell.task(forThread: threadID) { return byThread }
        return nil
    }

    private var liveSummary: VPTaskSummary? {
        shellSummary ?? loadedDetail?.summary
    }

    private var resolvedThreadID: String {
        if let tid = liveSummary?.threadID, !tid.isEmpty { return tid }
        return threadID
    }

    private var resolvedThread: VPThreadSummary? {
        resolvedThreadID.isEmpty ? nil : host.shell.threads[resolvedThreadID]
    }

    private var resolvedTitle: String {
        let candidates = [liveSummary?.title, fallbackTitle, resolvedThread?.title]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return String(localized: "launch.intent.task")
    }

    private var deliverySummary: String? {
        ChatTaskHandoff.deliverySummary(
            task: liveSummary,
            detail: loadedDetail,
            thread: resolvedThread,
            title: resolvedTitle,
            allowThreadFallback: liveSummary == nil
        )
    }

    private var detailTaskKey: String {
        "\(resolvedTaskID)|\(host.taskRevision)|\(host.isConnected)|\(shellSummary == nil ? "t" : "a")|\(shellSummary?.currentDelivery.id ?? "")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let summary = liveSummary {
                TaskCardView(task: summary, compact: true) {
                    window.presentedTaskID = summary.id
                }
                if let deliverySummary {
                    Button {
                        window.presentedTaskID = summary.id
                    } label: {
                        Text(verbatim: deliverySummary)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.primaryText.opacity(0.84))
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 9)
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1, style: .continuous)
                                    .fill(TaskStageStyle.tint(for: summary.stage).opacity(0.55))
                                    .frame(width: 2)
                                    .padding(.vertical, 2)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                let cardShowsDetailsAction = summary.stage == .awaitingReview
                    || (summary.stage == .todo && (!summary.hasAssignee || summary.substate == .unassigned))
                HandoffWrapLayout(horizontalSpacing: 10, verticalSpacing: 4) {
                    if !cardShowsDetailsAction {
                        Button("task.action.details") { window.presentedTaskID = summary.id }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.link)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if !summary.threadID.isEmpty {
                        Button("launch.open_thread") {
                            if let openSplit, host.shell.threads[summary.threadID] != nil {
                                openSplit(summary.threadID)
                            } else {
                                window.go(.thread(summary.threadID))
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    Button("chat.task.open_board") { window.openBoard() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 4)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checklist")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.top, 2)
                        Text(verbatim: resolvedTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    if let deliverySummary {
                        Text(verbatim: deliverySummary)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.primaryText.opacity(0.84))
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !resolvedTaskID.isEmpty || !resolvedThreadID.isEmpty {
                        HandoffWrapLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                            if !resolvedTaskID.isEmpty {
                                Button("task.action.details") { window.presentedTaskID = resolvedTaskID }
                                    .buttonStyle(SecondaryCapsuleStyle())
                            }
                            if !resolvedThreadID.isEmpty {
                                Button("launch.open_thread") {
                                    if let openSplit, host.shell.threads[resolvedThreadID] != nil {
                                        openSplit(resolvedThreadID)
                                    } else {
                                        window.go(.thread(resolvedThreadID))
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                }
                .padding(10)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
        .frame(maxWidth: 460, alignment: .leading)
        .padding(.leading, ChatLayout.gutter)
        .task(id: detailTaskKey) {
            let id = resolvedTaskID
            guard !id.isEmpty else { return }
            if let live = shellSummary, !live.hasCurrentDelivery {
                loadedDetail = nil
                return
            }
            guard host.isConnected else { return }
            guard ChatTaskHandoff.needsDetailFetch(shellSummary: shellSummary, loadedDetail: loadedDetail) else { return }
            let key = detailTaskKey
            guard loadedKey != key else { return }
            loadedKey = key
            if let detail = try? await host.getTask(id: id) {
                loadedDetail = detail
            }
        }
    }
}

/// MA-91 / MA-93: Compact native task handoff card appended to chat timeline when a chat-sourced
/// task delivers. Triggers zero member turns; shows live stage, delivery summary, file stats,
/// acceptance / pending-decision status when available, and 1-click navigation.
struct ChatTaskDeliveredRow: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let taskID: String
    let threadID: String
    let memberName: String
    let fallbackTitle: String
    let atMs: Int64
    var openSplit: ((String) -> Void)? = nil

    @State private var loadedDetail: VPTaskDetail?
    @State private var loadedKey = ""

    private var resolvedTaskID: String {
        if !taskID.isEmpty { return taskID }
        if !threadID.isEmpty {
            if let live = host.shell.task(forThread: threadID) { return live.id }
            if let tid = host.shell.threads[threadID]?.taskID, !tid.isEmpty { return tid }
        }
        return ""
    }

    private var shellSummary: VPTaskSummary? {
        let id = resolvedTaskID
        if !id.isEmpty, let active = host.shell.tasks[id] { return active }
        if !threadID.isEmpty, let byThread = host.shell.task(forThread: threadID) { return byThread }
        return nil
    }

    private var summary: VPTaskSummary? {
        shellSummary ?? loadedDetail?.summary
    }

    private var targetTaskID: String {
        resolvedTaskID.isEmpty ? taskID : resolvedTaskID
    }

    private var resolvedThreadID: String {
        if let tid = summary?.threadID, !tid.isEmpty { return tid }
        return threadID
    }

    private var resolvedThread: VPThreadSummary? {
        resolvedThreadID.isEmpty ? nil : host.shell.threads[resolvedThreadID]
    }

    private var title: String {
        let candidates = [summary?.title, fallbackTitle, resolvedThread?.title]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return String(localized: "launch.intent.task")
    }

    private var assigneeMember: VPTeamMember? {
        if let summary, let member = TaskStageStyle.assigneeMember(for: summary, host: host) {
            return member
        }
        let trimmed = memberName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return host.team.members.first { $0.name == trimmed }
    }

    private var assigneeName: String {
        if let summary, summary.hasAssignee {
            return TaskStageStyle.assigneeName(for: summary, host: host)
        }
        let trimmed = memberName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let summary { return TaskStageStyle.assigneeName(for: summary, host: host) }
        return ""
    }

    private var deliverySummary: String? {
        ChatTaskHandoff.deliverySummary(
            task: summary,
            detail: loadedDetail,
            thread: resolvedThread,
            title: title,
            allowThreadFallback: true
        )
    }

    private var changeStats: VPChangeStats? {
        ChatTaskHandoff.changeStats(task: summary, detail: loadedDetail)
    }

    private var visibleEvidenceLevel: VPTaskEvidenceLevel? {
        guard let summary, summary.hasCurrentDelivery else { return nil }
        let level = summary.currentDelivery.evidenceLevel
        switch level {
        case .hostVerified, .hostVerifyFailed, .turnCommands:
            return level
        case .none, .selfReport:
            return summary.stage == .awaitingReview ? level : nil
        default:
            return nil
        }
    }

    private var statusChip: (icon: String, text: String, tint: Color)? {
        guard let summary else { return nil }
        switch summary.stage {
        case .needsYou:
            guard let sub = TaskStageStyle.substateLabel(summary.substate) else { return nil }
            return ("exclamationmark.circle.fill", sub, VeilTheme.warning)
        case .done:
            if summary.substate == .accepted
                || (summary.hasLatestReview && !summary.latestReview.reverted && summary.latestReview.verdict == .accepted) {
                return ("checkmark.circle.fill", String(localized: "task.substate.accepted"), VeilTheme.added)
            }
            if summary.substate == .returned, let sub = TaskStageStyle.substateLabel(.returned) {
                return ("arrow.uturn.left", sub, VeilTheme.secondaryText)
            }
            return nil
        case .inProgress:
            if summary.hasLatestReview && !summary.latestReview.reverted && summary.latestReview.verdict == .changesRequested {
                return ("arrow.uturn.left.circle", String(localized: "task.round.outcome.changes_requested"), VeilTheme.warning)
            }
            if summary.substate != .running, let sub = TaskStageStyle.substateLabel(summary.substate) {
                return ("clock", sub, VeilTheme.secondaryText)
            }
            return nil
        case .todo:
            if (summary.substate == .unassigned || summary.substate == .assigneeUnavailable),
               let sub = TaskStageStyle.substateLabel(summary.substate) {
                return ("exclamationmark.circle", sub, VeilTheme.warning)
            }
            return nil
        default:
            return nil
        }
    }

    private var integrationChip: (label: LocalizedStringKey, tint: Color)? {
        guard let summary, summary.stage == .done, summary.substate != .returned,
              summary.integration != .unspecified else { return nil }
        if summary.integration == .unmerged && !summary.hasChanges_p && changeStats == nil {
            return nil
        }
        let tint: Color = switch summary.integration {
        case .merged, .applied: VeilTheme.added
        case .prOpened: VeilTheme.link
        default: VeilTheme.secondaryText
        }
        return (TaskStageStyle.integrationLabel(summary.integration), tint)
    }

    private var fallbackFrom: String? {
        guard let summary, summary.hasAssignee, summary.assignee.usedFallback,
              !summary.assignee.fallbackFrom.isEmpty else { return nil }
        return summary.assignee.fallbackFrom
    }

    private var hasMetadataChips: Bool {
        changeStats != nil
            || visibleEvidenceLevel != nil
            || statusChip != nil
            || integrationChip != nil
            || fallbackFrom != nil
    }

    private var stageTint: Color {
        summary.map { TaskStageStyle.tint(for: $0.stage) } ?? VeilTheme.added
    }

    private var borderTint: Color {
        guard let summary else { return VeilTheme.border }
        switch summary.stage {
        case .needsYou: return VeilTheme.warning.opacity(0.45)
        case .awaitingReview: return VeilTheme.badge.opacity(0.35)
        default: return VeilTheme.border
        }
    }

    private var emphasizeDeliveryAction: Bool {
        guard let summary else { return true }
        return summary.stage == .awaitingReview || summary.stage == .needsYou
    }

    private var detailTaskKey: String {
        "\(resolvedTaskID)|\(host.taskRevision)|\(host.isConnected)|\(shellSummary == nil ? "t" : "a")|\(shellSummary?.currentDelivery.id ?? "")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if !targetTaskID.isEmpty { window.presentedTaskID = targetTaskID }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    headerRow

                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if let deliverySummary {
                        Text(verbatim: deliverySummary)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.primaryText.opacity(0.84))
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 9)
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1, style: .continuous)
                                    .fill(stageTint.opacity(0.5))
                                    .frame(width: 2)
                                    .padding(.vertical, 2)
                            }
                    }

                    if hasMetadataChips {
                        metadataChipsRow
                            .padding(.top, 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Rectangle()
                .fill(VeilTheme.separator.opacity(0.7))
                .frame(height: 1)

            actionsRow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 460, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(borderTint))
        .padding(.leading, ChatLayout.gutter)
        .accessibilityIdentifier("chat.task.delivered.\(taskID)")
        .task(id: detailTaskKey) {
            let id = resolvedTaskID
            guard !id.isEmpty else { return }
            if let live = shellSummary, !live.hasCurrentDelivery {
                loadedDetail = nil
                return
            }
            guard host.isConnected else { return }
            guard ChatTaskHandoff.needsDetailFetch(shellSummary: shellSummary, loadedDetail: loadedDetail) else { return }
            let key = detailTaskKey
            guard loadedKey != key else { return }
            loadedKey = key
            if let detail = try? await host.getTask(id: id) {
                loadedDetail = detail
            }
        }
    }

    private var headerRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 6) {
                memberBadge
                stageBadge
                Spacer(minLength: 4)
                timestampBadge
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    memberBadge
                    Spacer(minLength: 4)
                    timestampBadge
                }
                stageBadge
            }
        }
    }

    @ViewBuilder
    private var memberBadge: some View {
        HStack(spacing: 6) {
            if let assigneeMember {
                MemberAvatarView(assigneeMember.author, size: 17, animate: false)
            } else if let summary, summary.hasAssignee, !summary.assignee.driver.isEmpty {
                AgentLogo(summary.assignee.driver, size: 13)
                    .foregroundStyle(VeilTheme.secondaryText)
            } else if !assigneeName.isEmpty {
                MemberAvatarView(MessageAuthor(name: assigneeName), size: 17, animate: false)
            } else {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(stageTint)
            }
            if !assigneeName.isEmpty {
                Text(verbatim: assigneeName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var stageBadge: some View {
        if let summary {
            TaskStagePill(stage: summary.stage, roundCount: summary.roundCount)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 9.5))
                Text("task.round.outcome.delivered")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(VeilTheme.added)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(VeilTheme.added.opacity(0.12), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var timestampBadge: some View {
        if atMs > 0 {
            ChatStamp(ms: atMs, compact: true)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var metadataChipsRow: some View {
        HandoffWrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            if let stats = changeStats {
                HStack(spacing: 5) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 9.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text("task.changes.files \(Int(stats.files))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(verbatim: "+\(stats.additions)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(VeilTheme.added)
                    Text(verbatim: "−\(stats.deletions)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(VeilTheme.removed)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(VeilTheme.surfaceRaised, in: Capsule())
                .overlay(Capsule().strokeBorder(VeilTheme.border))
                .fixedSize(horizontal: true, vertical: false)
            }

            if let level = visibleEvidenceLevel {
                let tint = TaskStageStyle.evidenceTint(level)
                HStack(spacing: 4) {
                    Image(systemName: ChatTaskHandoff.evidenceIcon(for: level))
                        .font(.system(size: 9.5))
                    Text(TaskStageStyle.evidenceLabel(level))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(tint.opacity(0.12), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
            }

            if let statusChip {
                HStack(spacing: 4) {
                    Image(systemName: statusChip.icon)
                        .font(.system(size: 9.5))
                    Text(verbatim: statusChip.text)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(statusChip.tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(statusChip.tint.opacity(0.12), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
            }

            if let integrationChip {
                Text(integrationChip.label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(integrationChip.tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
            }

            if let fallbackFrom {
                Text("task.fallback_from \(fallbackFrom)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(VeilTheme.warning)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(VeilTheme.warning.opacity(0.12), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var actionsRow: some View {
        HandoffWrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            Button {
                if !targetTaskID.isEmpty { window.presentedTaskID = targetTaskID }
            } label: {
                Text("task.action.view_delivery")
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(emphasizeDeliveryAction ? Color.white : VeilTheme.link)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        emphasizeDeliveryAction ? VeilTheme.accent : VeilTheme.surfaceRaised,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(emphasizeDeliveryAction ? Color.clear : VeilTheme.border)
                    )
            }
            .buttonStyle(.plain)

            if !resolvedThreadID.isEmpty {
                Button {
                    if let openSplit, host.shell.threads[resolvedThreadID] != nil {
                        openSplit(resolvedThreadID)
                    } else {
                        window.go(.thread(resolvedThreadID))
                    }
                } label: {
                    Text("launch.open_thread")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
            }

            Button {
                window.openBoard()
            } label: {
                Text("chat.task.open_board")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
