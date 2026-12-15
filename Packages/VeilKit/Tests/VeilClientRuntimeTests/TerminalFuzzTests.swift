import Foundation
import Testing
@testable import VeilClientRuntime

/// Deterministic fuzz regression for the terminal parser: adversarial byte
/// streams must never crash, trap, or corrupt the grid invariants. Split UTF-8
/// fragments, truncated escapes and random control noise are what agent command
/// output actually looks like when pipes are cut mid-write.
struct TerminalFuzzTests {
    /// Small deterministic PRNG (splitmix64) so failures reproduce exactly.
    struct RandomSource {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func byte() -> UInt8 { UInt8(next() & 0xFF) }
        mutating func int(_ upperBound: Int) -> Int { Int(next() % UInt64(upperBound)) }
    }

    private func assertInvariants(_ emu: TerminalEmulator, _ label: String) {
        #expect(emu.cursorRow >= 0 && emu.cursorRow < emu.rows, "\(label): cursorRow \(emu.cursorRow) out of 0..<\(emu.rows)")
        #expect(emu.cursorCol >= 0 && emu.cursorCol <= emu.cols, "\(label): cursorCol \(emu.cursorCol) out of 0...\(emu.cols)")
        #expect(emu.activeGrid.rows == emu.rows, "\(label): grid rows mutated")
        #expect(emu.activeGrid.cols == emu.cols, "\(label): grid cols mutated")
    }

    @Test func randomBinaryNoiseNeverCorruptsInvariants() {
        var rng = RandomSource(seed: 0xC0FFEE)
        let emu = TerminalEmulator(rows: 24, cols: 80, maxScrollback: 500)
        for iteration in 0..<120 {
            var payload = Data()
            let length = 64 + rng.int(960)
            for _ in 0..<length { payload.append(rng.byte()) }
            emu.feed(payload)
            if iteration % 10 == 0 { assertInvariants(emu, "binary iter \(iteration)") }
        }
        assertInvariants(emu, "binary final")
    }

    @Test func escapeBiasedNoiseNeverCorruptsInvariants() {
        var rng = RandomSource(seed: 0xE5CA9E)
        let emu = TerminalEmulator(rows: 40, cols: 120, maxScrollback: 1000)
        let fragments: [[UInt8]] = [
            [0x1B], [0x1B, 0x5B], [0x1B, 0x5D], [0x1B, 0x50], // ESC, CSI, OSC, DCS opens
            [0x1B, 0x5B, 0x3F], [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x30, 0x30, 0x3B], // huge CSI params
            [0x07], [0x1B, 0x5C], [0x9B], [0x9D], // BEL, ST, 8-bit CSI/OSC
            [0x1B, 0x63], [0x1B, 0x5B, 0x32, 0x4A], [0x1B, 0x5B, 0x48], // RIS, ED, CUP
        ]
        for iteration in 0..<120 {
            var payload = Data()
            let pieces = 4 + rng.int(20)
            for _ in 0..<pieces {
                switch rng.int(3) {
                case 0: payload.append(contentsOf: fragments[rng.int(fragments.count)])
                case 1: payload.append(rng.byte())
                default:
                    let run = 1 + rng.int(24)
                    for _ in 0..<run { payload.append(rng.byte()) }
                }
            }
            emu.feed(payload)
            if iteration % 10 == 0 { assertInvariants(emu, "escape iter \(iteration)") }
        }
        assertInvariants(emu, "escape final")
    }

    @Test func splitUTF8AndTruncatedSequencesNeverCrash() {
        var rng = RandomSource(seed: 0xD7F8A)
        let emu = TerminalEmulator(rows: 24, cols: 80, maxScrollback: 200)
        let multibyte: [String] = ["中", "文", "🙂", "é", "日", "本", "語", "\u{0301}"]
        for iteration in 0..<100 {
            for word in multibyte {
                var bytes = Array(word.utf8)
                // Feed prefixes of each multibyte sequence, sometimes truncated, sometimes split.
                let cut = 1 + rng.int(bytes.count)
                emu.feed(Data(bytes[..<cut]))
                if rng.int(3) == 0, cut < bytes.count {
                    emu.feed(Data(bytes[cut...]))
                }
                bytes = []
            }
            if iteration % 10 == 0 { assertInvariants(emu, "utf8 iter \(iteration)") }
        }
        assertInvariants(emu, "utf8 final")
    }

    @Test func resizeDuringNoiseKeepsInvariants() {
        var rng = RandomSource(seed: 0x9E512E)
        let emu = TerminalEmulator(rows: 24, cols: 80, maxScrollback: 200)
        for _ in 0..<60 {
            var payload = Data()
            for _ in 0..<128 { payload.append(rng.byte()) }
            emu.feed(payload)
            emu.resize(rows: 2 + rng.int(58), cols: 2 + rng.int(158))
            assertInvariants(emu, "resize")
        }
    }
}
