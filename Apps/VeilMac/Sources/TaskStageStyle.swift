import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Localized presentation metadata for engineering task stages, substates, evidence tiers, and integration states.
enum TaskStageStyle {
    static func title(for stage: VPTaskStage) -> LocalizedStringKey {
        switch stage {
        case .todo: "task.stage.todo"
        case .inProgress: "task.stage.in_progress"
        case .needsYou: "task.stage.needs_you"
        case .awaitingReview: "task.stage.awaiting_review"
        case .done: "task.stage.done"
        case .cancelled: "task.stage.cancelled"
        default: "task.stage.todo"
        }
    }

    static func localizedTitle(for stage: VPTaskStage) -> String {
        switch stage {
        case .todo: String(localized: "task.stage.todo")
        case .inProgress: String(localized: "task.stage.in_progress")
        case .needsYou: String(localized: "task.stage.needs_you")
        case .awaitingReview: String(localized: "task.stage.awaiting_review")
        case .done: String(localized: "task.stage.done")
        case .cancelled: String(localized: "task.stage.cancelled")
        default: String(localized: "task.stage.todo")
        }
    }

    static func tint(for stage: VPTaskStage) -> Color {
        switch stage {
        case .todo: VeilTheme.secondaryText
        case .inProgress: VeilTheme.accent
        case .needsYou: VeilTheme.warning
        case .awaitingReview: VeilTheme.badge
        case .done: VeilTheme.added
        case .cancelled: VeilTheme.tertiaryText
        default: VeilTheme.secondaryText
        }
    }

    static func icon(for stage: VPTaskStage) -> String {
        switch stage {
        case .todo: "circle.dashed"
        case .inProgress: "bolt.circle.fill"
        case .needsYou: "exclamationmark.circle.fill"
        case .awaitingReview: "checkmark.seal"
        case .done: "checkmark.circle.fill"
        case .cancelled: "xmark.circle"
        default: "circle"
        }
    }

    static func statusLabel(for task: VPTaskSummary) -> String {
        if let substate = substateLabel(task.substate),
           substate.contains(where: { !$0.isWhitespace }) {
            return substate
        }
        return localizedTitle(for: task.stage)
    }

    static func substateLabel(_ substate: VPTaskSubstate) -> String? {
        switch substate {
        case .unassigned: String(localized: "task.substate.unassigned")
        case .assigneeUnavailable: String(localized: "task.substate.assignee_unavailable")
        case .running: String(localized: "task.substate.running")
        case .queued: String(localized: "task.substate.queued")
        case .preparing: String(localized: "task.substate.preparing")
        case .paused: String(localized: "task.substate.paused")
        case .waitingChildren: String(localized: "task.substate.waiting_children")
        case .childNeedsYou: String(localized: "task.substate.child_needs_you")
        case .needsApproval: String(localized: "task.substate.needs_approval")
        case .needsAnswer: String(localized: "task.substate.needs_answer")
        case .needsGate: String(localized: "task.substate.needs_gate")
        case .needsHandback: String(localized: "task.substate.needs_handback")
        case .failed: String(localized: "task.substate.failed")
        case .limited: String(localized: "task.substate.limited")
        case .cannotRun: String(localized: "task.substate.cannot_run")
        case .interrupted: String(localized: "task.substate.interrupted")
        case .accepted: String(localized: "task.substate.accepted")
        case .returned: String(localized: "task.substate.returned")
        default: nil
        }
    }

    static func evidenceLabel(_ level: VPTaskEvidenceLevel) -> LocalizedStringKey {
        switch level {
        case .hostVerified: "task.evidence.host_verified"
        case .hostVerifyFailed: "task.evidence.host_verify_failed"
        case .turnCommands: "task.evidence.turn_commands"
        default: "task.evidence.unverified"
        }
    }

    static func evidenceTint(_ level: VPTaskEvidenceLevel) -> Color {
        switch level {
        case .hostVerified: VeilTheme.added
        case .hostVerifyFailed: VeilTheme.danger
        case .turnCommands: VeilTheme.accent
        default: VeilTheme.tertiaryText
        }
    }

    static func integrationLabel(_ state: VPTaskIntegrationState) -> LocalizedStringKey {
        switch state {
        case .applied: "task.integration.applied"
        case .merged: "task.integration.merged"
        case .prOpened: "task.integration.pr_open"
        default: "task.integration.unmerged"
        }
    }

    static func roundOutcomeLabel(_ outcome: VPTaskRoundOutcome) -> String {
        switch outcome {
        case .running: String(localized: "task.round.outcome.running")
        case .delivered: String(localized: "task.round.outcome.delivered")
        case .changesRequested: String(localized: "task.round.outcome.changes_requested")
        case .paused: String(localized: "task.round.outcome.paused")
        case .failed: String(localized: "task.round.outcome.failed")
        case .cancelled: String(localized: "task.round.outcome.cancelled")
        default: ""
        }
    }

    @MainActor
    static func assigneeName(for task: VPTaskSummary, host: HostStore) -> String {
        guard task.hasAssignee else { return String(localized: "task.substate.unassigned") }
        switch task.assignee.kind {
        case .member:
            if !task.assignee.memberName.isEmpty { return task.assignee.memberName }
            return host.team.member(id: task.assignee.memberID)?.name ?? String(localized: "task.substate.unassigned")
        case .agent:
            if let inst = host.shell.providers[task.assignee.selection.instanceID] {
                return VeilLabels.instance(inst)
            }
            return task.assignee.driver.isEmpty ? String(localized: "task.substate.unassigned") : VeilLabels.driver(task.assignee.driver)
        default:
            return String(localized: "task.substate.unassigned")
        }
    }

    @MainActor
    static func assigneeMember(for task: VPTaskSummary, host: HostStore) -> VPTeamMember? {
        guard task.hasAssignee, task.assignee.kind == .member else { return nil }
        return host.team.member(id: task.assignee.memberID)
    }

    static func relativeTime(fromMs ms: Int64, now: Date = Date()) -> String {
        guard ms > 0 else { return "" }
        let seconds = max(0, Int(now.timeIntervalSince1970 - Double(ms) / 1000))
        if seconds < 60 { return String(localized: "task.time.just_now") }
        let minutes = seconds / 60
        if minutes < 60 { return String(localized: "task.time.minutes \(minutes)") }
        let hours = minutes / 60
        if hours < 24 { return String(localized: "task.time.hours \(hours)") }
        let days = hours / 24
        return String(localized: "task.time.days \(days)")
    }

    static func durationText(ms: Int64) -> String {
        let totalSeconds = max(0, Int(ms / 1000))
        if totalSeconds < 60 { return "\(totalSeconds)s" }
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return secs == 0 ? "\(mins)m" : "\(mins)m \(secs)s"
    }

    static func elapsedText(fromMs startMs: Int64, toMs endMs: Int64 = 0, now: Date = Date()) -> String {
        guard startMs > 0 else { return "" }
        let finishMs = endMs > 0 ? endMs : Int64(now.timeIntervalSince1970 * 1000)
        return durationText(ms: max(0, finishMs - startMs))
    }
}

/// Compact stage pill shared across TaskThreadBar, TaskDetailView, HomePage, and Board cards.
struct TaskStagePill: View {
    let stage: VPTaskStage
    var roundCount: UInt32 = 0

    var body: some View {
        let tint = TaskStageStyle.tint(for: stage)
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(TaskStageStyle.title(for: stage))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
            if roundCount > 0 && (stage == .inProgress || stage == .awaitingReview || stage == .needsYou) {
                Text(verbatim: "·")
                    .foregroundStyle(VeilTheme.tertiaryText)
                Text("task.round.short \(Int(roundCount))")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.12), in: Capsule())
    }
}
