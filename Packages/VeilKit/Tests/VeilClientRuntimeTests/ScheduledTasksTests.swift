import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct ScheduledTasksTests {
    private static let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    private static func makeDate(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int,
        tz: TimeZone = shanghai
    ) -> Date {
        let cal = ScheduleRecurrence.calendar(for: tz)
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return cal.date(from: comps)!
    }

    @Test func dailyAndWeeklyRecurrenceComputesExactNextTrigger() throws {
        // 2026-12-11 is a Friday (ISO weekday 5).
        let fridayMorning = Self.makeDate(2026, 12, 11, 8, 30)
        let dailyRule = try ScheduleRecurrence.normalize(
            .with {
                $0.frequency = .daily
                $0.hour = 9
                $0.minute = 0
                $0.timezone = Self.shanghai.identifier
            },
            now: fridayMorning,
            fallbackTimeZone: Self.shanghai
        )
        #expect(dailyRule.rrule == "FREQ=DAILY;BYHOUR=9;BYMINUTE=0")
        let firstDaily = ScheduleRecurrence.nextOccurrence(for: dailyRule, after: fridayMorning, fallbackTimeZone: Self.shanghai)
        #expect(firstDaily == Self.makeDate(2026, 12, 11, 9, 0))

        // After 09:00 on Friday, next daily run is Saturday 09:00.
        let secondDaily = ScheduleRecurrence.nextOccurrence(
            for: dailyRule,
            after: Self.makeDate(2026, 12, 11, 9, 0),
            fallbackTimeZone: Self.shanghai
        )
        #expect(secondDaily == Self.makeDate(2026, 12, 12, 9, 0))

        // Weekly on Mon (1) & Wed (3) at 10:15 from Friday -> Monday 2026-12-14 10:15.
        let weeklyRule = try ScheduleRecurrence.normalize(
            .with {
                $0.frequency = .weekly
                $0.weekdays = [3, 1, 3]
                $0.hour = 10
                $0.minute = 15
                $0.timezone = Self.shanghai.identifier
            },
            now: fridayMorning,
            fallbackTimeZone: Self.shanghai
        )
        #expect(weeklyRule.weekdays == [1, 3])
        #expect(weeklyRule.rrule == "FREQ=WEEKLY;BYDAY=MO,WE;BYHOUR=10;BYMINUTE=15")
        let nextWeekly = ScheduleRecurrence.nextOccurrence(for: weeklyRule, after: fridayMorning, fallbackTimeZone: Self.shanghai)
        #expect(nextWeekly == Self.makeDate(2026, 12, 14, 10, 15))
    }

    @Test func monthlyClampsShortMonthsAndHonorsMaxOccurrences() throws {
        let jan31 = Self.makeDate(2026, 1, 31, 10, 0)
        let rule = try ScheduleRecurrence.normalize(
            .with {
                $0.frequency = .custom
                $0.interval = 1
                $0.unit = .month
                $0.monthDay = 31
                $0.hour = 9
                $0.minute = 0
                $0.endKind = .afterCount
                $0.maxOccurrences = 2
                $0.timezone = Self.shanghai.identifier
            },
            now: jan31,
            fallbackTimeZone: Self.shanghai
        )
        // February 2026 has 28 days -> clamped to 2026-02-28 09:00.
        let feb = ScheduleRecurrence.nextOccurrence(for: rule, after: jan31, runCount: 0, fallbackTimeZone: Self.shanghai)
        #expect(feb == Self.makeDate(2026, 2, 28, 9, 0))

        // Run count 1 -> March 31.
        let mar = ScheduleRecurrence.nextOccurrence(for: rule, after: feb!, runCount: 1, fallbackTimeZone: Self.shanghai)
        #expect(mar == Self.makeDate(2026, 3, 31, 9, 0))

        // Run count 2 hits maxOccurrences=2 -> nil (completed).
        let exhausted = ScheduleRecurrence.nextOccurrence(for: rule, after: mar!, runCount: 2, fallbackTimeZone: Self.shanghai)
        #expect(exhausted == nil)
    }

    @Test func rruleParsingAndOneTimeCompletionSemantics() throws {
        let now = Self.makeDate(2026, 12, 11, 10, 0)
        let parsed = try ScheduleRecurrence.parseRRule(
            "RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR;BYHOUR=8;BYMINUTE=45;COUNT=4",
            timezone: Self.shanghai.identifier
        )
        #expect(parsed.frequency == .custom)
        #expect(parsed.interval == 2)
        #expect(parsed.unit == .week)
        #expect(parsed.weekdays == [1, 5])
        #expect(parsed.hour == 8 && parsed.minute == 45)
        #expect(parsed.endKind == .afterCount && parsed.maxOccurrences == 4)

        let futureOnce = Self.makeDate(2026, 12, 12, 15, 0)
        let onceRule = try ScheduleRecurrence.normalize(
            .with {
                $0.frequency = .once
                $0.startAtMs = Int64((futureOnce.timeIntervalSince1970 * 1000).rounded())
                $0.timezone = Self.shanghai.identifier
            },
            now: now,
            fallbackTimeZone: Self.shanghai,
            requireFutureOnce: true
        )
        #expect(ScheduleRecurrence.nextOccurrence(for: onceRule, after: now, runCount: 0, fallbackTimeZone: Self.shanghai) == futureOnce)
        #expect(ScheduleRecurrence.nextOccurrence(for: onceRule, after: now, runCount: 1, fallbackTimeZone: Self.shanghai) == nil)
    }

    @Test func modelGroupsActivePausedCompletedAndExtractsInlineToolCards() {
        var model = ScheduledTasksModel()
        let t1 = VPScheduledTask.with {
            $0.id = "sch_1"; $0.name = "Later"; $0.status = .active; $0.nextRunAtMs = 2000; $0.threadID = "thr_a"
        }
        let t2 = VPScheduledTask.with {
            $0.id = "sch_2"; $0.name = "Sooner"; $0.status = .active; $0.nextRunAtMs = 1000; $0.threadID = "thr_a"
        }
        let t3 = VPScheduledTask.with {
            $0.id = "sch_3"; $0.name = "Paused"; $0.status = .paused; $0.updatedAtMs = 3000; $0.threadID = "thr_b"
        }
        let t4 = VPScheduledTask.with {
            $0.id = "sch_4"; $0.name = "Done"; $0.status = .completed; $0.lastRunAtMs = 4000
        }

        model.apply(.with { $0.snapshot = .with { $0.tasks = [t1, t2, t3, t4] } })
        #expect(model.hasSnapshot)
        #expect(model.activeTasks.map(\.id) == ["sch_2", "sch_1"])
        #expect(model.pausedTasks.map(\.id) == ["sch_3"])
        #expect(model.completedTasks.map(\.id) == ["sch_4"])
        #expect(model.tasks(forThread: "thr_a").map(\.id) == ["sch_2", "sch_1"])

        model.apply(.with { $0.delta = .with { $0.removedTaskIds = ["sch_2"] } })
        #expect(model.activeTasks.map(\.id) == ["sch_1"])

        let createItem = VPItem.with {
            $0.id = "itm_1"
            $0.kind = .toolCall
            $0.status = .completed
            $0.toolCall = .with {
                $0.server = "veil"
                $0.tool = "veil_schedule_create"
                $0.resultSummary = #"{"ok":true,"task":{"id":"sch_9","name":"Morning Check","instructions":"Run tests","status":"active","frequency":"daily","hour":9,"minute":30,"next_run_at_ms":1797000000000}}"#
            }
        }
        let updateItem = VPItem.with {
            $0.id = "itm_2"
            $0.kind = .toolCall
            $0.status = .completed
            $0.toolCall = .with {
                $0.server = "veil"
                $0.tool = "veil_schedule_update"
                $0.resultSummary = #"{"ok":true,"task":{"id":"sch_9","name":"Morning Check Updated","instructions":"Run tests","status":"paused","frequency":"daily","hour":8,"minute":0}}"#
            }
        }
        let cards = ScheduledTaskPayloadParser.extractEntries(from: [createItem, updateItem])
        #expect(cards.count == 1)
        #expect(cards[0].snapshot.id == "sch_9")
        #expect(cards[0].snapshot.name == "Morning Check Updated")
        #expect(cards[0].snapshot.status == .paused)
    }
}
