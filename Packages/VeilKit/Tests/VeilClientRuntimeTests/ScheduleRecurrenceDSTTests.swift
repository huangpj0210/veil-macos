import Foundation
import Testing
@testable import VeilProtocol

/// DST transition behavior for recurrence calculation: wall-clock times must
/// hold across transitions, nonexistent spring-forward times shift forward,
/// and ambiguous fall-back times fire exactly once.
@Suite struct ScheduleRecurrenceDSTTests {
    let ny = TimeZone(identifier: "America/New_York")!

    func daily(_ hour: UInt32, _ minute: UInt32) -> VPScheduleRule {
        VPScheduleRule.with {
            $0.frequency = .daily
            $0.interval = 1
            $0.unit = .day
            $0.hour = hour
            $0.minute = minute
            $0.timezone = "America/New_York"
        }
    }

    func wallClock(_ date: Date) -> (hour: Int, minute: Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ny
        let comps = cal.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? -1, comps.minute ?? -1)
    }

    @Test func dailyTimeHoldsWallClockAcrossSpringForward() {
        // 2025-03-07 12:00 EST; spring forward happens 2025-03-09 02:00, so the
        // Mar 8 → Mar 9 pair straddles the transition.
        let anchor = Date(timeIntervalSince1970: 1741366800)
        guard let first = ScheduleRecurrence.nextOccurrence(for: daily(9, 0), after: anchor, fallbackTimeZone: ny) else {
            Issue.record("expected a next occurrence")
            return
        }
        #expect(wallClock(first) == (9, 0))
        guard let second = ScheduleRecurrence.nextOccurrence(for: daily(9, 0), after: first, fallbackTimeZone: ny) else {
            Issue.record("expected a second occurrence")
            return
        }
        // Wall clock must hold even though UTC offset changed across the transition.
        #expect(wallClock(second) == (9, 0))
        #expect(second.timeIntervalSince(first) == 24 * 3600 - 3600) // 23 hours: the missing hour
    }

    @Test func springForwardNonexistentTimeShiftsForward() {
        // 2:30am does not exist on 2025-03-09 in New York; the occurrence shifts forward.
        let anchor = Date(timeIntervalSince1970: 1741453200)
        guard let next = ScheduleRecurrence.nextOccurrence(for: daily(2, 30), after: anchor, fallbackTimeZone: ny) else {
            Issue.record("expected a next occurrence")
            return
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ny
        #expect(cal.component(.day, from: next) == 9)
        // Shifted out of the gap rather than skipped or misfired at midnight.
        #expect((cal.component(.hour, from: next)) >= 3)
    }

    @Test func fallBackAmbiguousTimeFiresOnce() {
        // 2025-11-01 12:00 EDT; 1:30am happens twice on 2025-11-02. Fire on the
        // first instance only, then resume the normal daily cadence.
        let anchor = Date(timeIntervalSince1970: 1762017600)
        guard let first = ScheduleRecurrence.nextOccurrence(for: daily(1, 30), after: anchor, fallbackTimeZone: ny) else {
            Issue.record("expected a first occurrence")
            return
        }
        #expect(wallClock(first) == (1, 30))
        guard let second = ScheduleRecurrence.nextOccurrence(for: daily(1, 30), after: first, fallbackTimeZone: ny) else {
            Issue.record("expected a second occurrence")
            return
        }
        // The next fire is the following day, not the repeated hour 30 minutes later.
        #expect(second.timeIntervalSince(first) > 20 * 3600)
        #expect(wallClock(second) == (1, 30))
    }

    @Test func dailyTimeHoldsWallClockAcrossFallBack() {
        // 2025-10-31 12:00 EDT; the Nov 1 → Nov 2 pair straddles the fall-back.
        let anchor = Date(timeIntervalSince1970: 1761926400)
        guard let first = ScheduleRecurrence.nextOccurrence(for: daily(9, 0), after: anchor, fallbackTimeZone: ny),
              let second = ScheduleRecurrence.nextOccurrence(for: daily(9, 0), after: first, fallbackTimeZone: ny) else {
            Issue.record("expected occurrences")
            return
        }
        #expect(wallClock(first) == (9, 0))
        #expect(wallClock(second) == (9, 0))
        #expect(second.timeIntervalSince(first) == 24 * 3600 + 3600) // 25 hours: the repeated hour
    }
}
