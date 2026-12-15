import Foundation
import SwiftUI
import VeilClientRuntime
import VeilProtocol

/// Localized schedule descriptions, relative timestamps, and status labels for scheduled tasks.
public enum ScheduleFormatter {
    private static var locale: Locale {
        Locale(identifier: Bundle.module.preferredLocalizations.first ?? "en")
    }

    private static func format(_ date: Date, style base: Date.FormatStyle, timeZone: TimeZone) -> String {
        var s = base
        s.locale = locale
        s.timeZone = timeZone
        return date.formatted(s)
    }

    public static func timeString(hour: UInt32, minute: UInt32, timeZone: TimeZone = .current) -> String {
        var cal = ScheduleRecurrence.calendar(for: timeZone)
        cal.locale = locale
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = Int(hour)
        comps.minute = Int(minute)
        comps.second = 0
        let date = cal.date(from: comps) ?? Date()
        return format(date, style: Date.FormatStyle(date: .omitted, time: .shortened), timeZone: timeZone)
    }

    public static func weekdayShortLabel(_ isoWeekday: UInt32) -> String {
        switch isoWeekday {
        case 1: VeilLabels.string("schedule.weekday.short.mon")
        case 2: VeilLabels.string("schedule.weekday.short.tue")
        case 3: VeilLabels.string("schedule.weekday.short.wed")
        case 4: VeilLabels.string("schedule.weekday.short.thu")
        case 5: VeilLabels.string("schedule.weekday.short.fri")
        case 6: VeilLabels.string("schedule.weekday.short.sat")
        case 7: VeilLabels.string("schedule.weekday.short.sun")
        default: VeilLabels.string("schedule.weekday.short.mon")
        }
    }

    public static func weekdayNarrowLabel(_ isoWeekday: UInt32) -> String {
        switch isoWeekday {
        case 1: VeilLabels.string("schedule.weekday.narrow.mon")
        case 2: VeilLabels.string("schedule.weekday.narrow.tue")
        case 3: VeilLabels.string("schedule.weekday.narrow.wed")
        case 4: VeilLabels.string("schedule.weekday.narrow.thu")
        case 5: VeilLabels.string("schedule.weekday.narrow.fri")
        case 6: VeilLabels.string("schedule.weekday.narrow.sat")
        case 7: VeilLabels.string("schedule.weekday.narrow.sun")
        default: VeilLabels.string("schedule.weekday.narrow.mon")
        }
    }

    public static func cadenceSummary(_ rule: VPScheduleRule) -> String {
        let tz = ScheduleRecurrence.resolvedTimeZone(rule.timezone)
        let time = timeString(hour: rule.hour, minute: rule.minute, timeZone: tz)

        switch rule.frequency {
        case .once:
            if rule.startAtMs > 0 {
                let date = Date(timeIntervalSince1970: Double(rule.startAtMs) / 1000.0)
                let dateText = format(date, style: Date.FormatStyle(date: .abbreviated, time: .shortened), timeZone: tz)
                return VeilLabels.string("schedule.summary.once \(dateText)")
            }
            return VeilLabels.string("schedule.freq.once")

        case .daily:
            return VeilLabels.string("schedule.summary.daily \(time)")

        case .weekly:
            let days = rule.weekdays.sorted()
            if days == [1, 2, 3, 4, 5] {
                return VeilLabels.string("schedule.summary.weekdays \(time)")
            }
            if days == [6, 7] {
                return VeilLabels.string("schedule.summary.weekends \(time)")
            }
            if days == [1, 2, 3, 4, 5, 6, 7] {
                return VeilLabels.string("schedule.summary.daily \(time)")
            }
            let dayList = VeilLabels.list((days.isEmpty ? [1] : days).map(weekdayShortLabel))
            return VeilLabels.string("schedule.summary.weekly \(dayList) \(time)")

        case .monthly:
            let day = Int(max(1, rule.monthDay))
            return VeilLabels.string("schedule.summary.monthly \(day) \(time)")

        case .annually:
            let m = Int(max(1, min(12, rule.month == 0 ? 1 : rule.month)))
            let d = Int(max(1, min(31, rule.monthDay == 0 ? 1 : rule.monthDay)))
            var comps = DateComponents()
            comps.year = 2026
            comps.month = m
            comps.day = d
            let cal = ScheduleRecurrence.calendar(for: tz)
            let mdText = format(cal.date(from: comps) ?? Date(), style: Date.FormatStyle().month(.abbreviated).day(), timeZone: tz)
            return VeilLabels.string("schedule.summary.annually \(mdText) \(time)")

        case .custom:
            let base = customBaseSummary(rule, time: time, timeZone: tz)
            switch rule.endKind {
            case .onDate where rule.endAtMs > 0:
                let endDate = Date(timeIntervalSince1970: Double(rule.endAtMs) / 1000.0)
                let endText = format(endDate, style: Date.FormatStyle(date: .abbreviated, time: .omitted), timeZone: tz)
                return VeilLabels.string("schedule.summary.until \(base) \(endText)")
            case .afterCount where rule.maxOccurrences > 0:
                return VeilLabels.string("schedule.summary.count \(base) \(Int(rule.maxOccurrences))")
            default:
                return base
            }

        default:
            return VeilLabels.string("schedule.summary.daily \(time)")
        }
    }

    private static func customBaseSummary(_ rule: VPScheduleRule, time: String, timeZone: TimeZone) -> String {
        let interval = Int(max(1, rule.interval))
        switch rule.unit {
        case .week:
            let days = rule.weekdays.sorted()
            let dayList = VeilLabels.list((days.isEmpty ? [1] : days).map(weekdayShortLabel))
            if interval == 1 {
                return VeilLabels.string("schedule.summary.weekly \(dayList) \(time)")
            }
            return VeilLabels.string("schedule.summary.custom.weeks \(interval) \(dayList) \(time)")
        case .month:
            let day = Int(max(1, rule.monthDay == 0 ? 1 : rule.monthDay))
            if interval == 1 {
                return VeilLabels.string("schedule.summary.monthly \(day) \(time)")
            }
            return VeilLabels.string("schedule.summary.custom.months \(interval) \(day) \(time)")
        case .year:
            let m = Int(max(1, min(12, rule.month == 0 ? 1 : rule.month)))
            let d = Int(max(1, min(31, rule.monthDay == 0 ? 1 : rule.monthDay)))
            var comps = DateComponents()
            comps.year = 2026; comps.month = m; comps.day = d
            let cal = ScheduleRecurrence.calendar(for: timeZone)
            let mdText = format(cal.date(from: comps) ?? Date(), style: Date.FormatStyle().month(.abbreviated).day(), timeZone: timeZone)
            if interval == 1 {
                return VeilLabels.string("schedule.summary.annually \(mdText) \(time)")
            }
            return VeilLabels.string("schedule.summary.custom.years \(interval) \(mdText) \(time)")
        default:
            if interval == 1 {
                return VeilLabels.string("schedule.summary.daily \(time)")
            }
            return VeilLabels.string("schedule.summary.custom.days \(interval) \(time)")
        }
    }

    public static func timestampText(millis: Int64, now: Date = Date()) -> String? {
        guard millis > 0 else { return nil }
        let date = Date(timeIntervalSince1970: Double(millis) / 1000.0)
        let cal = Calendar.current
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        if cal.isDateInToday(date) {
            return VeilLabels.string("schedule.time.today \(time)")
        }
        if cal.isDateInTomorrow(date) {
            return VeilLabels.string("schedule.time.tomorrow \(time)")
        }
        if cal.isDateInYesterday(date) {
            return VeilLabels.string("schedule.time.yesterday \(time)")
        }
        let sameYear = cal.component(.year, from: date) == cal.component(.year, from: now)
        if sameYear {
            let md = date.formatted(Date.FormatStyle().month(.abbreviated).day().locale(locale))
            return "\(md) \(time)"
        }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
    }

    public static func nextRunLine(_ task: VPScheduledTask, now: Date = Date()) -> String? {
        guard task.status == .active, let formatted = timestampText(millis: task.nextRunAtMs, now: now) else {
            return nil
        }
        return VeilLabels.string("schedule.next_run \(formatted)")
    }

    public static func lastRunLine(_ task: VPScheduledTask, now: Date = Date()) -> String? {
        guard let formatted = timestampText(millis: task.lastRunAtMs, now: now) else { return nil }
        return VeilLabels.string("schedule.last_run \(formatted)")
    }

    public static func statusLabel(_ status: VPScheduledTaskStatus) -> String {
        switch status {
        case .active: VeilLabels.string("schedule.status.active")
        case .paused: VeilLabels.string("schedule.status.paused")
        case .completed: VeilLabels.string("schedule.status.completed")
        default: VeilLabels.string("schedule.status.active")
        }
    }

    public static func pauseReasonLabel(_ reason: VPSchedulePauseReason) -> String {
        switch reason {
        case .threadArchived: VeilLabels.string("schedule.pause_reason.thread_archived")
        case .awaitingUserAction: VeilLabels.string("schedule.pause_reason.awaiting_user")
        case .agentUnavailable: VeilLabels.string("schedule.pause_reason.agent_unavailable")
        case .unattended: VeilLabels.string("schedule.pause_reason.unattended")
        default: VeilLabels.string("schedule.status.paused")
        }
    }
}

/// ChatGPT-style inline scheduled-task confirmation & management card rendered inside a conversation.
public struct ScheduledTaskInlineCard: View {
    public let task: VPScheduledTask
    public let isDeleted: Bool
    public let onEdit: () -> Void
    public let onTogglePause: () -> Void
    public let onRunNow: () -> Void
    public let onOpenHub: () -> Void
    public let onDelete: () -> Void

    @State private var hovering = false

    public init(
        task: VPScheduledTask,
        isDeleted: Bool = false,
        onEdit: @escaping () -> Void,
        onTogglePause: @escaping () -> Void,
        onRunNow: @escaping () -> Void,
        onOpenHub: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.task = task
        self.isDeleted = isDeleted
        self.onEdit = onEdit
        self.onTogglePause = onTogglePause
        self.onRunNow = onRunNow
        self.onOpenHub = onOpenHub
        self.onDelete = onDelete
    }

    private var iconName: String {
        if isDeleted { return "trash" }
        switch task.status {
        case .paused: return "pause.circle.fill"
        case .completed: return "checkmark.circle.fill"
        default: return "calendar.badge.clock"
        }
    }

    private var iconTint: Color {
        if isDeleted { return VeilTheme.tertiaryText }
        switch task.status {
        case .paused: return VeilTheme.warning
        case .completed: return VeilTheme.added
        default: return VeilTheme.accent
        }
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(iconTint.opacity(0.12))
                    .frame(width: 38, height: 38)
                if !isDeleted && task.lastRunOutcome == .running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(iconTint)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(verbatim: task.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(isDeleted ? VeilTheme.secondaryText : VeilTheme.primaryText)
                        .strikethrough(isDeleted)
                        .lineLimit(1)

                    statusPill
                }

                HStack(spacing: 6) {
                    Text(verbatim: ScheduleFormatter.cadenceSummary(task.rule))
                    if !isDeleted, let nextLine = ScheduleFormatter.nextRunLine(task) {
                        Text(verbatim: "·")
                        Text(verbatim: nextLine)
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)

                if !task.instructions.isEmpty {
                    Text(verbatim: task.instructions)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if !isDeleted {
                HStack(spacing: 4) {
                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 28, height: 28)
                            .foregroundStyle(VeilTheme.secondaryText)
                            .background(VeilTheme.background.opacity(hovering ? 0.9 : 0), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text("schedule.action.edit", bundle: .module))
                    .accessibilityLabel(Text("schedule.action.edit", bundle: .module))

                    Menu {
                        Button(action: onEdit) {
                            Label {
                                Text("schedule.action.edit", bundle: .module)
                            } icon: {
                                Image(systemName: "pencil")
                            }
                        }
                        if task.status != .completed {
                            Button(action: onTogglePause) {
                                Label {
                                    Text(task.status == .paused ? "schedule.action.resume" : "schedule.action.pause", bundle: .module)
                                } icon: {
                                    Image(systemName: task.status == .paused ? "play" : "pause")
                                }
                            }
                        }
                        Button(action: onRunNow) {
                            Label {
                                Text("schedule.action.run_now", bundle: .module)
                            } icon: {
                                Image(systemName: "bolt.fill")
                            }
                        }
                        Button(action: onOpenHub) {
                            Label {
                                Text("schedule.action.view_all", bundle: .module)
                            } icon: {
                                Image(systemName: "calendar.badge.clock")
                            }
                        }
                        Divider()
                        Button(role: .destructive, action: onDelete) {
                            Label {
                                Text("schedule.action.delete", bundle: .module)
                            } icon: {
                                Image(systemName: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 28, height: 28)
                            .foregroundStyle(VeilTheme.secondaryText)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(hovering && !isDeleted ? VeilTheme.secondaryText.opacity(0.45) : VeilTheme.border)
        )
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var statusPill: some View {
        if isDeleted {
            pill(text: VeilLabels.string("schedule.status.deleted"), tint: VeilTheme.tertiaryText)
        } else if task.lastRunOutcome == .running {
            pill(text: VeilLabels.string("schedule.status.running"), tint: VeilTheme.badge)
        } else {
            switch task.status {
            case .paused:
                pill(text: ScheduleFormatter.pauseReasonLabel(task.pauseReason), tint: VeilTheme.warning)
            case .completed:
                pill(text: ScheduleFormatter.statusLabel(.completed), tint: VeilTheme.added)
            default:
                pill(text: ScheduleFormatter.statusLabel(.active), tint: VeilTheme.accent)
            }
        }
    }

    private func pill(text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}
