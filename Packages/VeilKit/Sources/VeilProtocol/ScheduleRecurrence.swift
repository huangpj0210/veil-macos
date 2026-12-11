import Foundation

/// Pure recurrence parser, validator, and next-occurrence calculator for `VPScheduleRule`.
/// Contains zero user-facing localized text so both `veild` and client UI previews share
/// identical scheduling semantics across timezones and RFC 5545 RRULEs.
public enum ScheduleRecurrence {
    public enum ValidationError: Error, Equatable, Sendable {
        case missingFrequency
        case invalidTime
        case invalidInterval
        case invalidWeekday
        case invalidMonthDay
        case invalidMonth
        case missingOnceTimestamp
        case onceInPast
        case invalidEndCondition
        case malformedRRule
    }

    private static let rruleDayCodes: [(iso: UInt32, code: String)] = [
        (1, "MO"), (2, "TU"), (3, "WE"), (4, "TH"), (5, "FR"), (6, "SA"), (7, "SU"),
    ]

    public static func resolvedTimeZone(_ identifier: String, fallback: TimeZone = .current) -> TimeZone {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let tz = TimeZone(identifier: trimmed) else { return fallback }
        return tz
    }

    public static func calendar(for timeZone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.firstWeekday = 2 // Monday
        cal.minimumDaysInFirstWeek = 4
        return cal
    }

    /// Converts Foundation weekday (1 = Sun … 7 = Sat) to ISO weekday (1 = Mon … 7 = Sun).
    public static func isoWeekday(fromCalendarWeekday weekday: Int) -> UInt32 {
        weekday == 1 ? 7 : UInt32(max(1, min(6, weekday - 1)))
    }

    /// Converts ISO weekday (1 = Mon … 7 = Sun) to Foundation weekday (1 = Sun … 7 = Sat).
    public static func calendarWeekday(fromISO iso: UInt32) -> Int {
        iso == 7 ? 1 : Int(iso) + 1
    }

    /// Parses an RFC 5545 RRULE string (with optional leading `RRULE:`) into a `VPScheduleRule`.
    public static func parseRRule(
        _ raw: String,
        defaultHour: UInt32 = 9,
        defaultMinute: UInt32 = 0,
        startAtMs: Int64 = 0,
        timezone: String = ""
    ) throws -> VPScheduleRule {
        var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.uppercased().hasPrefix("RRULE:") {
            body = String(body.dropFirst("RRULE:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !body.isEmpty else { throw ValidationError.malformedRRule }

        var kv: [String: String] = [:]
        for part in body.split(separator: ";") {
            let pieces = part.split(separator: "=", maxSplits: 1)
            guard pieces.count == 2 else { throw ValidationError.malformedRRule }
            let key = pieces[0].trimmingCharacters(in: .whitespaces).uppercased()
            let val = pieces[1].trimmingCharacters(in: .whitespaces).uppercased()
            guard !key.isEmpty, !val.isEmpty else { throw ValidationError.malformedRRule }
            kv[key] = val
        }

        guard let freq = kv["FREQ"] else { throw ValidationError.malformedRRule }
        let unit: VPScheduleUnit
        switch freq {
        case "DAILY": unit = .day
        case "WEEKLY": unit = .week
        case "MONTHLY": unit = .month
        case "YEARLY", "ANNUALLY": unit = .year
        default: throw ValidationError.malformedRRule
        }

        let interval: UInt32
        if let rawInt = kv["INTERVAL"] {
            guard let parsed = UInt32(rawInt), (1...365).contains(parsed) else {
                throw ValidationError.invalidInterval
            }
            interval = parsed
        } else {
            interval = 1
        }

        let hour: UInt32
        if let rawHour = kv["BYHOUR"] {
            guard let parsed = UInt32(rawHour.split(separator: ",").first ?? ""), parsed <= 23 else {
                throw ValidationError.invalidTime
            }
            hour = parsed
        } else {
            hour = defaultHour
        }

        let minute: UInt32
        if let rawMin = kv["BYMINUTE"] {
            guard let parsed = UInt32(rawMin.split(separator: ",").first ?? ""), parsed <= 59 else {
                throw ValidationError.invalidTime
            }
            minute = parsed
        } else {
            minute = defaultMinute
        }

        var weekdays: [UInt32] = []
        if let byDay = kv["BYDAY"] {
            for token in byDay.split(separator: ",") {
                let code = String(token.suffix(2))
                guard let match = rruleDayCodes.first(where: { $0.code == code }) else {
                    throw ValidationError.invalidWeekday
                }
                if !weekdays.contains(match.iso) { weekdays.append(match.iso) }
            }
            weekdays.sort()
        }

        var monthDay: UInt32 = 0
        if let byMonthDay = kv["BYMONTHDAY"] {
            guard let parsed = UInt32(byMonthDay.split(separator: ",").first ?? ""), (1...31).contains(parsed) else {
                throw ValidationError.invalidMonthDay
            }
            monthDay = parsed
        }

        var month: UInt32 = 0
        if let byMonth = kv["BYMONTH"] {
            guard let parsed = UInt32(byMonth.split(separator: ",").first ?? ""), (1...12).contains(parsed) else {
                throw ValidationError.invalidMonth
            }
            month = parsed
        }

        var endKind: VPScheduleEndKind = .never
        var endAtMs: Int64 = 0
        var maxOccurrences: UInt32 = 0
        if let countStr = kv["COUNT"] {
            guard let parsed = UInt32(countStr), parsed >= 1 else {
                throw ValidationError.invalidEndCondition
            }
            endKind = .afterCount
            maxOccurrences = parsed
        } else if let untilStr = kv["UNTIL"] {
            guard let untilDate = parseUntilDate(untilStr) else {
                throw ValidationError.invalidEndCondition
            }
            endKind = .onDate
            endAtMs = Int64((untilDate.timeIntervalSince1970 * 1000).rounded())
        }

        let isCustom = interval > 1 || endKind != .never
        let frequency: VPScheduleFrequency
        if isCustom {
            frequency = .custom
        } else {
            switch unit {
            case .day: frequency = .daily
            case .week: frequency = .weekly
            case .month: frequency = .monthly
            case .year: frequency = .annually
            default: frequency = .custom
            }
        }

        return VPScheduleRule.with {
            $0.frequency = frequency
            $0.interval = interval
            $0.unit = unit
            $0.hour = hour
            $0.minute = minute
            $0.weekdays = weekdays
            $0.monthDay = monthDay
            $0.month = month
            $0.startAtMs = startAtMs
            $0.timezone = timezone
            $0.endKind = endKind
            $0.endAtMs = endAtMs
            $0.maxOccurrences = maxOccurrences
        }
    }

    /// Normalizes and validates a `VPScheduleRule`, populating canonical `unit`, defaults, and `rrule`.
    public static func normalize(
        _ input: VPScheduleRule,
        now: Date = Date(),
        fallbackTimeZone: TimeZone = .current,
        requireFutureOnce: Bool = false
    ) throws -> VPScheduleRule {
        var rule = input
        let tz = resolvedTimeZone(rule.timezone, fallback: fallbackTimeZone)
        if rule.timezone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rule.timezone = tz.identifier
        }
        let cal = calendar(for: tz)

        if rule.frequency == .unspecified, !rule.rrule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rule = try parseRRule(
                rule.rrule,
                defaultHour: rule.hour,
                defaultMinute: rule.minute,
                startAtMs: rule.startAtMs,
                timezone: rule.timezone
            )
        }

        guard rule.frequency != .unspecified && rule.frequency != .UNRECOGNIZED(-1) else {
            throw ValidationError.missingFrequency
        }
        guard rule.hour <= 23, rule.minute <= 59 else {
            throw ValidationError.invalidTime
        }

        let anchor = rule.startAtMs > 0
            ? Date(timeIntervalSince1970: Double(rule.startAtMs) / 1000.0)
            : now
        let anchorComps = cal.dateComponents([.year, .month, .day, .weekday, .hour, .minute], from: anchor)

        if rule.frequency == .once {
            guard rule.startAtMs > 0 else { throw ValidationError.missingOnceTimestamp }
            if requireFutureOnce {
                let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
                if rule.startAtMs <= nowMs { throw ValidationError.onceInPast }
            }
            rule.interval = 1
            rule.unit = .unspecified
            rule.hour = UInt32(anchorComps.hour ?? Int(rule.hour))
            rule.minute = UInt32(anchorComps.minute ?? Int(rule.minute))
            rule.weekdays = []
            rule.monthDay = 0
            rule.month = 0
            rule.endKind = .never
            rule.endAtMs = 0
            rule.maxOccurrences = 0
            rule.rrule = ""
            return rule
        }

        switch rule.frequency {
        case .daily:
            rule.interval = 1
            rule.unit = .day
            rule.weekdays = []
            rule.monthDay = 0
            rule.month = 0
        case .weekly:
            rule.interval = 1
            rule.unit = .week
            rule.monthDay = 0
            rule.month = 0
        case .monthly:
            rule.interval = 1
            rule.unit = .month
            rule.weekdays = []
            rule.month = 0
        case .annually:
            rule.interval = 1
            rule.unit = .year
            rule.weekdays = []
        case .custom:
            if rule.interval == 0 { rule.interval = 1 }
            guard (1...365).contains(rule.interval) else { throw ValidationError.invalidInterval }
            if rule.unit == .unspecified { rule.unit = .day }
        default:
            throw ValidationError.missingFrequency
        }

        switch rule.unit {
        case .week:
            if rule.weekdays.isEmpty {
                let iso = isoWeekday(fromCalendarWeekday: anchorComps.weekday ?? 2)
                rule.weekdays = [iso]
            } else {
                var unique: Set<UInt32> = []
                for day in rule.weekdays {
                    guard (1...7).contains(day) else { throw ValidationError.invalidWeekday }
                    unique.insert(day)
                }
                rule.weekdays = unique.sorted()
            }
            rule.monthDay = 0
            rule.month = 0
        case .month:
            if rule.monthDay == 0 {
                rule.monthDay = UInt32(anchorComps.day ?? 1)
            }
            guard (1...31).contains(rule.monthDay) else { throw ValidationError.invalidMonthDay }
            rule.weekdays = []
            rule.month = 0
        case .year:
            if rule.month == 0 {
                rule.month = UInt32(anchorComps.month ?? 1)
            }
            if rule.monthDay == 0 {
                rule.monthDay = UInt32(anchorComps.day ?? 1)
            }
            guard (1...12).contains(rule.month) else { throw ValidationError.invalidMonth }
            guard (1...31).contains(rule.monthDay) else { throw ValidationError.invalidMonthDay }
            rule.weekdays = []
        default:
            rule.weekdays = []
            rule.monthDay = 0
            rule.month = 0
        }

        if rule.endKind == .unspecified { rule.endKind = .never }
        switch rule.endKind {
        case .never:
            rule.endAtMs = 0
            rule.maxOccurrences = 0
        case .onDate:
            guard rule.endAtMs > 0 else { throw ValidationError.invalidEndCondition }
            if rule.startAtMs > 0, rule.endAtMs < rule.startAtMs {
                throw ValidationError.invalidEndCondition
            }
            rule.maxOccurrences = 0
        case .afterCount:
            guard rule.maxOccurrences >= 1 else { throw ValidationError.invalidEndCondition }
            rule.endAtMs = 0
        default:
            rule.endKind = .never
        }

        rule.rrule = buildCanonicalRRule(rule)
        return rule
    }

    /// Generates the canonical RFC 5545 RRULE string for a normalized recurring rule.
    public static func buildCanonicalRRule(_ rule: VPScheduleRule) -> String {
        guard rule.frequency != .once else { return "" }
        let freq: String
        switch rule.unit {
        case .week: freq = "WEEKLY"
        case .month: freq = "MONTHLY"
        case .year: freq = "YEARLY"
        default: freq = "DAILY"
        }
        var parts = ["FREQ=\(freq)"]
        if rule.interval > 1 {
            parts.append("INTERVAL=\(rule.interval)")
        }
        if rule.unit == .month || rule.unit == .year {
            if rule.unit == .year, (1...12).contains(rule.month) {
                parts.append("BYMONTH=\(rule.month)")
            }
            if (1...31).contains(rule.monthDay) {
                parts.append("BYMONTHDAY=\(rule.monthDay)")
            }
        } else if rule.unit == .week, !rule.weekdays.isEmpty {
            let codes = rule.weekdays.compactMap { iso in
                rruleDayCodes.first(where: { $0.iso == iso })?.code
            }
            if !codes.isEmpty {
                parts.append("BYDAY=\(codes.joined(separator: ","))")
            }
        }
        parts.append("BYHOUR=\(rule.hour)")
        parts.append("BYMINUTE=\(rule.minute)")

        switch rule.endKind {
        case .afterCount where rule.maxOccurrences > 0:
            parts.append("COUNT=\(rule.maxOccurrences)")
        case .onDate where rule.endAtMs > 0:
            let end = Date(timeIntervalSince1970: Double(rule.endAtMs) / 1000.0)
            parts.append("UNTIL=\(formatUntilUTC(end))")
        default:
            break
        }
        return parts.joined(separator: ";")
    }

    /// Computes the next scheduled execution time strictly after `after`.
    /// Returns `nil` when a one-time task has already run or a recurring task has reached its end condition.
    public static func nextOccurrence(
        for rawRule: VPScheduleRule,
        after: Date,
        runCount: UInt32 = 0,
        fallbackTimeZone: TimeZone = .current
    ) -> Date? {
        guard let rule = try? normalize(rawRule, now: after, fallbackTimeZone: fallbackTimeZone) else {
            return nil
        }

        if rule.frequency == .once {
            guard runCount == 0 else { return nil }
            let target = Date(timeIntervalSince1970: Double(rule.startAtMs) / 1000.0)
            return target > after ? target : nil
        }

        if rule.endKind == .afterCount, rule.maxOccurrences > 0, runCount >= rule.maxOccurrences {
            return nil
        }

        let tz = resolvedTimeZone(rule.timezone, fallback: fallbackTimeZone)
        let cal = calendar(for: tz)
        let anchor = rule.startAtMs > 0
            ? Date(timeIntervalSince1970: Double(rule.startAtMs) / 1000.0)
            : after
        // Respect a future start anchor: if anchor > after, anchor itself is valid (>= anchor).
        let threshold = anchor > after ? anchor.addingTimeInterval(-0.001) : after
        let interval = Int(max(1, rule.interval))

        let candidate: Date?
        switch rule.unit {
        case .day:
            candidate = nextDaily(cal: cal, anchor: anchor, threshold: threshold, interval: interval, hour: Int(rule.hour), minute: Int(rule.minute))
        case .week:
            candidate = nextWeekly(cal: cal, anchor: anchor, threshold: threshold, interval: interval, weekdays: rule.weekdays, hour: Int(rule.hour), minute: Int(rule.minute))
        case .month:
            candidate = nextMonthly(cal: cal, anchor: anchor, threshold: threshold, interval: interval, monthDay: Int(rule.monthDay), hour: Int(rule.hour), minute: Int(rule.minute))
        case .year:
            candidate = nextYearly(cal: cal, anchor: anchor, threshold: threshold, interval: interval, month: Int(rule.month), monthDay: Int(rule.monthDay), hour: Int(rule.hour), minute: Int(rule.minute))
        default:
            candidate = nil
        }

        guard let next = candidate else { return nil }
        if rule.endKind == .onDate, rule.endAtMs > 0 {
            let endLimit = Date(timeIntervalSince1970: Double(rule.endAtMs) / 1000.0)
            if next > endLimit { return nil }
        }
        return next
    }

    // MARK: - Cadence Steppers

    private static func nextDaily(
        cal: Calendar, anchor: Date, threshold: Date, interval: Int, hour: Int, minute: Int
    ) -> Date? {
        let anchorDay = cal.startOfDay(for: anchor)
        let thresholdDay = cal.startOfDay(for: threshold)
        let diffDays = cal.dateComponents([.day], from: anchorDay, to: thresholdDay).day ?? 0
        var step = diffDays > 0 ? (diffDays / interval) * interval : 0
        if step < 0 { step = 0 }

        for _ in 0..<8 {
            guard let dayDate = cal.date(byAdding: .day, value: step, to: anchorDay),
                  let atTime = dateAtTime(cal: cal, day: dayDate, hour: hour, minute: minute) else {
                step += interval
                continue
            }
            if atTime > threshold { return atTime }
            step += interval
        }
        return nil
    }

    private static func nextWeekly(
        cal: Calendar, anchor: Date, threshold: Date, interval: Int, weekdays: [UInt32], hour: Int, minute: Int
    ) -> Date? {
        let sortedDays = weekdays.isEmpty ? [1] : weekdays.sorted()
        let anchorMonday = startOfISOWeek(cal: cal, for: anchor)
        let thresholdMonday = startOfISOWeek(cal: cal, for: threshold)
        let diffDays = cal.dateComponents([.day], from: anchorMonday, to: thresholdMonday).day ?? 0
        let diffWeeks = diffDays >= 0 ? (diffDays / 7) : 0
        var weekOffset = (diffWeeks / interval) * interval

        for _ in 0..<16 {
            if let weekStart = cal.date(byAdding: .day, value: weekOffset * 7, to: anchorMonday) {
                for iso in sortedDays {
                    let dayOffset = Int(iso) - 1
                    if let dayDate = cal.date(byAdding: .day, value: dayOffset, to: weekStart),
                       let atTime = dateAtTime(cal: cal, day: dayDate, hour: hour, minute: minute),
                       atTime > threshold {
                        return atTime
                    }
                }
            }
            weekOffset += interval
        }
        return nil
    }

    private static func nextMonthly(
        cal: Calendar, anchor: Date, threshold: Date, interval: Int, monthDay: Int, hour: Int, minute: Int
    ) -> Date? {
        let aComps = cal.dateComponents([.year, .month], from: anchor)
        let tComps = cal.dateComponents([.year, .month], from: threshold)
        guard let aYear = aComps.year, let aMonth = aComps.month,
              let tYear = tComps.year, let tMonth = tComps.month else { return nil }
        let diffMonths = (tYear - aYear) * 12 + (tMonth - aMonth)
        var monthOffset = diffMonths > 0 ? (diffMonths / interval) * interval : 0

        var anchorFirstComps = DateComponents()
        anchorFirstComps.year = aYear
        anchorFirstComps.month = aMonth
        anchorFirstComps.day = 1
        guard let anchorFirst = cal.date(from: anchorFirstComps) else { return nil }

        for _ in 0..<24 {
            if let monthFirst = cal.date(byAdding: .month, value: monthOffset, to: anchorFirst),
               let atTime = clampedDateInMonth(cal: cal, monthFirst: monthFirst, desiredDay: monthDay, hour: hour, minute: minute),
               atTime > threshold {
                return atTime
            }
            monthOffset += interval
        }
        return nil
    }

    private static func nextYearly(
        cal: Calendar, anchor: Date, threshold: Date, interval: Int, month: Int, monthDay: Int, hour: Int, minute: Int
    ) -> Date? {
        let aYear = cal.component(.year, from: anchor)
        let tYear = cal.component(.year, from: threshold)
        let diffYears = tYear - aYear
        var yearOffset = diffYears > 0 ? (diffYears / interval) * interval : 0

        for _ in 0..<16 {
            let year = aYear + yearOffset
            var firstComps = DateComponents()
            firstComps.year = year
            firstComps.month = max(1, min(12, month))
            firstComps.day = 1
            if let monthFirst = cal.date(from: firstComps),
               let atTime = clampedDateInMonth(cal: cal, monthFirst: monthFirst, desiredDay: monthDay, hour: hour, minute: minute),
               atTime > threshold {
                return atTime
            }
            yearOffset += interval
        }
        return nil
    }

    private static func startOfISOWeek(cal: Calendar, for date: Date) -> Date {
        let dayStart = cal.startOfDay(for: date)
        let weekday = cal.component(.weekday, from: dayStart)
        let iso = Int(isoWeekday(fromCalendarWeekday: weekday)) // 1..7
        return cal.date(byAdding: .day, value: -(iso - 1), to: dayStart) ?? dayStart
    }

    private static func clampedDateInMonth(
        cal: Calendar, monthFirst: Date, desiredDay: Int, hour: Int, minute: Int
    ) -> Date? {
        let maxDay = cal.range(of: .day, in: .month, for: monthFirst)?.count ?? 28
        let clampedDay = max(1, min(desiredDay, maxDay))
        var comps = cal.dateComponents([.year, .month], from: monthFirst)
        comps.day = clampedDay
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return cal.date(from: comps)
    }

    private static func dateAtTime(cal: Calendar, day: Date, hour: Int, minute: Int) -> Date? {
        var comps = cal.dateComponents([.year, .month, .day], from: day)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return cal.date(from: comps)
    }

    private static func formatUntilUTC(_ date: Date) -> String {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = utcCal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02dT%02d%02d%02dZ",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 23, c.minute ?? 59, c.second ?? 59
        )
    }

    private static func parseUntilDate(_ raw: String) -> Date? {
        let digits = raw.filter(\.isNumber)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        if digits.count == 8 {
            guard let y = Int(digits.prefix(4)),
                  let m = Int(digits.dropFirst(4).prefix(2)),
                  let d = Int(digits.dropFirst(6).prefix(2)) else { return nil }
            var comps = DateComponents()
            comps.year = y; comps.month = m; comps.day = d
            comps.hour = 23; comps.minute = 59; comps.second = 59
            return utcCal.date(from: comps)
        } else if digits.count >= 14 {
            guard let y = Int(digits.prefix(4)),
                  let m = Int(digits.dropFirst(4).prefix(2)),
                  let d = Int(digits.dropFirst(6).prefix(2)),
                  let hh = Int(digits.dropFirst(8).prefix(2)),
                  let mm = Int(digits.dropFirst(10).prefix(2)),
                  let ss = Int(digits.dropFirst(12).prefix(2)) else { return nil }
            var comps = DateComponents()
            comps.year = y; comps.month = m; comps.day = d
            comps.hour = hh; comps.minute = mm; comps.second = ss
            return utcCal.date(from: comps)
        }
        return nil
    }
}
