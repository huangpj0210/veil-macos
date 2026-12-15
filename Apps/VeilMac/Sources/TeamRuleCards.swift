import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// What the app says about an event rule.
enum RuleText {
    /// "When a pull request merges · only main", or "· any branch".
    static func when(_ kind: VPEventKind, branch: String) -> String {
        let happening: String = switch kind {
        case .ciFailed: String(localized: "team.rules.when_ci_failed")
        default: String(localized: "team.rules.when_pr_merged")
        }
        let scope = branch.isEmpty ? String(localized: "team.rules.any_branch") : String(localized: "team.rules.only_branch \(branch)")
        return String(localized: "team.rules.on_branch \(happening) \(scope)")
    }

    /// How an event rule stands: watching, or why it is paused.
    static func eventState(_ reason: VPEventRulePauseReason) -> String {
        switch reason {
        case .unspecified: return String(localized: "team.rules.watching")
        case .toolMissing: return String(localized: "team.rules.reason_gh_missing")
        case .notLoggedIn: return String(localized: "team.rules.reason_gh_signed_out")
        // These three are the schedule's own words, from the shared catalog.
        case .agentUnavailable: return VeilLabels.string("schedule.pause_reason.agent_unavailable")
        case .unattended: return VeilLabels.string("schedule.pause_reason.unattended")
        case .user, .UNRECOGNIZED: return VeilLabels.string("schedule.status.paused")
        }
    }
}

/// A rule a member proposed in the conversation (MA-56, MA-57): what it does,
/// when, and as whom. It starts only when the user confirms it here; after
/// that the card says what became of it.
struct RuleProposalCard: View {
    @Environment(HostStore.self) private var host
    let chatID: String
    let task: ReturnedTask
    @State private var failing = false

    private var fields: [String: String] { task.fields }
    private var member: VPTeamMember? { host.team.member(id: fields["member"] ?? "") }
    /// What the rule waits for: a schedule, or an event in the repository.
    private var trigger: String {
        if let kind = TeamPlan.eventKind(fromProposal: fields["every"] ?? "") {
            return RuleText.when(kind, branch: fields["branch"] ?? "")
        }
        return TeamPlan.rule(fromProposal: fields).map(ScheduleFormatter.cadenceSummary) ?? ""
    }
    /// The rule this card made, while it exists.
    private var madeTimed: VPScheduledTask? {
        guard fields["status"] == "confirmed", let id = fields["rule"], !id.hasPrefix(TeamPlan.eventSource) else { return nil }
        return host.schedules.tasksByID[id]
    }
    private var madeEvent: VPEventRule? {
        guard fields["status"] == "confirmed", let id = fields["rule"], id.hasPrefix(TeamPlan.eventSource) else { return nil }
        return host.team.eventRule(id: String(id.dropFirst(TeamPlan.eventSource.count)))
    }
    private var outcome: String? {
        switch fields["status"] {
        case "confirmed":
            if let madeTimed {
                return madeTimed.status == .paused ? ScheduleFormatter.statusLabel(.paused)
                    : (ScheduleFormatter.nextRunLine(madeTimed) ?? "")
            }
            if let madeEvent { return RuleText.eventState(madeEvent.pauseReason) }
            return nil
        case "dismissed":
            return ""
        default:
            return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11, weight: .medium))
                Text("team.rule.proposed_by \(task.member)")
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.secondaryText)
            Text(verbatim: fields["name"] ?? "")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text(verbatim: fields["instructions"] ?? "")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                MemberAvatarView(MessageAuthor(name: member?.name ?? fields["member_name"] ?? "", glyph: member?.avatar ?? "",
                                                color: member?.color ?? ""), size: 16)
                Text(verbatim: fields["member_name"] ?? "")
                Text(verbatim: "·")
                Text(verbatim: trigger)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.secondaryText)
            .lineLimit(1)
            HStack(spacing: 8) {
                switch fields["status"] {
                case "confirmed":
                    if let outcome, !outcome.isEmpty {
                        Text("team.rule.confirmed_as \(outcome)")
                    } else {
                        Text("team.rule.confirmed_gone")
                    }
                case "dismissed":
                    Text("team.rule.dismissed")
                default:
                    if failing {
                        Text("team.rule.failed")
                            .foregroundStyle(VeilTheme.danger)
                    }
                    Spacer(minLength: 0)
                    Button("team.rule.dismiss") { answer(false) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(host.connection != .connected)
                    Button("team.rule.confirm") { answer(true) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(host.connection != .connected)
                        .accessibilityIdentifier("team.rule.confirm")
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.secondaryText)
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("team.rule.proposal.\(task.itemID)")
    }

    private func answer(_ accept: Bool) {
        Task {
            do {
                _ = try await host.answerProposal(chatID: chatID, itemID: task.itemID, accept: accept)
                failing = false
            } catch {
                failing = true
            }
        }
    }
}

/// "The rules were paused: nobody was reading", with the way back. Once the
/// rules are on again the line only tells what happened.
struct RulesPausedRow: View {
    @Environment(HostStore.self) private var host
    let chatID: String
    let count: Int
    @State private var failing = false

    /// The rules, of either kind, still paused for that reason.
    private var paused: Int {
        host.schedules.tasks(forThread: chatID).filter { $0.status == .paused && $0.pauseReason == .unattended }.count
            + host.team.eventRules(in: chatID).filter { $0.pauseReason == .unattended }.count
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "pause.circle")
                .font(.system(size: 11, weight: .medium))
            if paused == 0 {
                Text("team.rules.resumed_line")
            } else {
                Text("team.rules.paused_line \(count)")
                Spacer(minLength: 8)
                if failing {
                    Text("team.rule.failed")
                }
                Button("team.rules.resume_all") {
                    Task { failing = await host.resumeRules(in: chatID) == false }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(host.connection != .connected)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(VeilTheme.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("team.rules.paused_line")
    }
}
