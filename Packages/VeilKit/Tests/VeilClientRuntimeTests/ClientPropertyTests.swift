import Foundation
import Testing
@testable import VeilClientRuntime
import VeilProtocol

private struct ClientPropRNG: Sendable {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(nextUInt64() % (span &+ 1))
    }
    mutating func nextBool() -> Bool { nextInt(in: 0...1) == 1 }
    mutating func pick<C: RandomAccessCollection>(_ items: C) -> C.Element {
        items[items.index(items.startIndex, offsetBy: nextInt(in: 0...(items.count - 1)))]
    }
}

private enum ClientPropCheck {
    static let baseSeed: UInt64 = 0x5EED_0006_2026_1212
    static func forAll<T>(
        _ label: String,
        iterations: Int = 100,
        generate: (inout ClientPropRNG) -> T,
        check: (T) throws -> String?
    ) rethrows {
        let seed: UInt64
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_SEED"], let p = UInt64(raw) {
            seed = p ^ fnv(label)
        } else {
            seed = baseSeed ^ fnv(label)
        }
        let count = ProcessInfo.processInfo.environment["VEIL_PROP_ITERS"].flatMap(Int.init) ?? iterations
        var rng = ClientPropRNG(seed: seed)
        for i in 0..<count {
            let sample = generate(&rng)
            if let reason = try check(sample) {
                Issue.record("[\(label)] seed=\(seed) iteration=\(i) failure=\(reason)")
                return
            }
        }
    }
    private static func fnv(_ s: String) -> UInt64 {
        s.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
    }
}

@Suite("ClientPropertyTests")
struct ClientPropertyTests {
    // MARK: - BUG-38 / INV-31: ScheduleRecurrence strict forward progression across DST & timezones

    private struct ScheduleSample {
        var freq: VPScheduleFrequency
        var interval: UInt32
        var hour: UInt32
        var minute: UInt32
        var weekday: UInt32
        var zone: String
        var anchor: TimeInterval
    }

    @Test("BUG-38 / INV-31: ScheduleRecurrence.nextOccurrence is strictly monotonic across DST transitions and leap years")
    func scheduleRecurrenceStrictProgression() {
        let zones = ["America/New_York", "Europe/Berlin", "Asia/Shanghai", "UTC", "Invalid/Zone"]
        let anchors: [TimeInterval] = [
            1_772_950_000, // March 2026 US spring-forward window
            1_793_510_000, // Nov 2026 US fall-back window
            1_709_180_000, // Feb 29 2024 leap day
            1_760_000_000,
        ]
        ClientPropCheck.forAll("BUG-38.scheduleDST", iterations: 120) { rng -> ScheduleSample in
            let freq: VPScheduleFrequency = rng.pick([.daily, .weekly, .monthly, .annually])
            return ScheduleSample(
                freq: freq,
                interval: UInt32(rng.nextInt(in: 1...3)),
                hour: UInt32(rng.nextInt(in: 0...23)),
                minute: UInt32(rng.nextInt(in: 0...59)),
                weekday: UInt32(rng.nextInt(in: 1...7)),
                zone: rng.pick(zones),
                anchor: rng.pick(anchors) + TimeInterval(rng.nextInt(in: 0...7200))
            )
        } check: { sample in
            var rule = VPScheduleRule()
            rule.frequency = sample.freq
            rule.interval = sample.interval
            rule.hour = sample.hour
            rule.minute = sample.minute
            if sample.freq == .weekly {
                rule.weekdays = [sample.weekday]
            } else if sample.freq == .monthly {
                rule.monthDay = 15
            }
            rule.timezone = sample.zone

            var cursor = Date(timeIntervalSince1970: sample.anchor)
            for step in 0..<8 {
                guard let next = ScheduleRecurrence.nextOccurrence(for: rule, after: cursor, fallbackTimeZone: TimeZone(secondsFromGMT: 0)!) else {
                    break
                }
                if next <= cursor {
                    return "Step \(step): nextOccurrence \(next) <= cursor \(cursor) (freq=\(sample.freq) tz=\(sample.zone))"
                }
                cursor = next
            }
            return nil
        }
    }

    // MARK: - BUG-40 / INV-26 & INV-28: TerminalEmulator & TerminalScreen invariants

    @Test("BUG-40 / INV-26 & INV-28: TerminalEmulator maintains cursor, scrollback, and wide-char invariants across random bytes & resizes")
    func terminalEmulatorAndScreenInvariants() {
        let chunks: [Data] = [
            Data("hello world ".utf8),
            Data("你好世界🎉".utf8),
            Data("A\r\nB\tC\n".utf8),
            Data("\u{1B}[999999999999999999H".utf8),
            Data("\u{1B}[2147483647;2147483647f".utf8),
            Data("\u{1B}[2J\u{1B}[H".utf8),
            Data("\u{1B}[10000S\u{1B}[10000T".utf8),
            Data("\u{1B}[?1049hX\u{1B}[?1049l".utf8),
            Data([0xFF, 0xFE, 0x80, 0xE4, 0xB8]),
        ]
        ClientPropCheck.forAll("BUG-40.terminalInvariants", iterations: 60) { rng in
            let initRows = rng.nextInt(in: 2...24)
            let initCols = rng.nextInt(in: 2...80)
            let steps = rng.nextInt(in: 8...24)
            let actions: [(resize: (Int, Int)?, bytes: Data)] = (0..<steps).map { _ in
                if rng.nextInt(in: 0...4) == 0 {
                    return ((rng.nextInt(in: 1...24), rng.nextInt(in: 2...80)), Data())
                }
                return (nil, rng.pick(chunks))
            }
            return (initRows: initRows, initCols: initCols, actions: actions)
        } check: { sample in
            let maxScroll = 200
            let emulator = TerminalEmulator(rows: sample.initRows, cols: sample.initCols, maxScrollback: maxScroll)
            var screen = TerminalScreen(maxLines: 30)

            for act in sample.actions {
                if let (r, c) = act.resize {
                    emulator.resize(rows: r, cols: c)
                } else {
                    emulator.feed(act.bytes)
                    screen.feed(act.bytes)
                }

                let grid = emulator.activeGrid
                if emulator.cursorRow < 0 || emulator.cursorRow >= grid.rows {
                    return "cursorRow \(emulator.cursorRow) out of bounds 0..<\(grid.rows)"
                }
                if emulator.cursorCol < 0 || emulator.cursorCol > grid.cols {
                    return "cursorCol \(emulator.cursorCol) out of bounds 0...\(grid.cols)"
                }
                if grid.totalLines > grid.rows + grid.maxScrollback {
                    return "totalLines \(grid.totalLines) > rows(\(grid.rows)) + maxScrollback(\(grid.maxScrollback))"
                }
                for screenRow in 0..<grid.rows {
                    let line = grid.line(atScreenRow: screenRow)
                    for col in 0..<line.cells.count where line.cells[col].isWideContinuation {
                        if col == 0 || !line.cells[col - 1].isWide {
                            return "Orphan wideContinuation at row=\(screenRow) col=\(col)"
                        }
                    }
                }
                if screen.lines.count > 30 {
                    return "TerminalScreen lines \(screen.lines.count) exceeded maxLines 30"
                }
            }
            return nil
        }
    }

    // MARK: - BUG-42: ShellModel & ThreadModel seq==0 snapshot resets cursor

    @Test("BUG-42: ShellModel and ThreadModel always accept seq==0 snapshot reset even when cursor > 0")
    func clientModelsResetOnSeqZeroSnapshot() {
        ClientPropCheck.forAll("BUG-42.modelSeqZeroReset", iterations: 60) { rng in
            (
                highCursor: UInt64(rng.nextInt(in: 5...500)),
                staleSeq: UInt64(rng.nextInt(in: 1...4))
            )
        } check: { sample in
            var shell = ShellModel()
            shell.hasSnapshot = true
            shell.cursor = sample.highCursor
            shell.projects["stale-proj"] = VPProject.with { $0.id = "stale-proj"; $0.name = "Old" }

            // Lower non-zero seq delta is ignored
            var delta = VPShellUpdate()
            delta.delta = .with {
                $0.projects = [VPProject.with { $0.id = "ignored"; $0.name = "Ignored" }]
            }
            shell.apply(delta, seq: sample.staleSeq)
            if shell.projects["ignored"] != nil {
                return "ShellModel applied stale non-zero seq \(sample.staleSeq) when cursor=\(sample.highCursor)"
            }

            // Fresh snapshot at seq == 0 MUST reset cursor to 0 and replace state
            var freshShell = VPShellUpdate()
            freshShell.snapshot = .with {
                $0.projects = [VPProject.with { $0.id = "fresh"; $0.name = "Fresh" }]
            }
            shell.apply(freshShell, seq: 0)
            if shell.cursor != 0 || shell.projects["stale-proj"] != nil || shell.projects["fresh"] == nil {
                return "ShellModel did not reset on seq==0 snapshot"
            }

            var thread = ThreadModel()
            thread.cursor = sample.highCursor
            var freshThread = VPThreadUpdate()
            freshThread.snapshot = .with {
                $0.thread = VPThreadSummary.with { $0.id = "thr-1"; $0.title = "FreshThread" }
            }
            thread.apply(freshThread, seq: 0)
            if thread.cursor != 0 || thread.thread?.id != "thr-1" {
                return "ThreadModel did not reset on seq==0 snapshot"
            }
            return nil
        }
    }
}
