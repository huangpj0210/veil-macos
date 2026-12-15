import Foundation
import Testing
@testable import VeilWorkspace

private struct WSPropRNG: Sendable {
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

private enum WSPropCheck {
    static let baseSeed: UInt64 = 0x5EED_0005_2026_1212
    static func forAll<T>(
        _ label: String,
        iterations: Int = 120,
        generate: (inout WSPropRNG) -> T,
        check: (T) throws -> String?
    ) rethrows {
        let seed: UInt64
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_SEED"], let p = UInt64(raw) {
            seed = p ^ fnv(label)
        } else {
            seed = baseSeed ^ fnv(label)
        }
        let count = ProcessInfo.processInfo.environment["VEIL_PROP_ITERS"].flatMap(Int.init) ?? iterations
        var rng = WSPropRNG(seed: seed)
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

@Suite("WorkspacePropertyTests")
struct WorkspacePropertyTests {
    // MARK: - BUG-43 / INV-29: DiffParser termination, non-negative bounds & C-unquote safety

    @Test("BUG-43 / INV-29: DiffParser terminates cleanly without crash/overflow on adversarial patches and honors lineLength")
    func diffParserBoundsAndTermination() {
        let fragments = [
            "diff --git a/src/a.swift b/src/a.swift\n",
            "diff --git \"a/\\344\\270\\255/f.txt\" \"b/\\344\\270\\255/f.txt\"\n",
            "rename from \"a\\t\\n\\377\"\n",
            "Binary files a/x.png and b/x.png differ\n",
            "@@ -1,3 +1,4 @@ func foo()\n",
            "@@ -9223372036854775807,999999 +0,1 @@\n",
            "@@ -0,0 +1,2 @@\n",
            "@@ invalid @@\n",
            "+\(String(repeating: "A", count: 500))\n",
            "-\(String(repeating: "B", count: 300))\n",
            " context line\n",
            "\\ No newline at end of file\n",
            "+++ b/foo\n",
            "--- /dev/null\n",
        ]
        WSPropCheck.forAll("BUG-43.diffParser", iterations: 150) { rng in
            let lineLength = rng.pick([40, 120, 400])
            let count = rng.nextInt(in: 1...20)
            let patch = (0..<count).map { _ in rng.pick(fragments) }.joined()
            return (patch: patch, lineLength: lineLength)
        } check: { sample in
            let chunks = DiffParser.chunks(sample.patch, lineLength: sample.lineLength)
            for chunk in chunks {
                if chunk.path.isEmpty {
                    return "Chunk produced empty path"
                }
                for hunk in chunk.hunks {
                    if hunk.oldStart < 0 || hunk.oldCount < 0 || hunk.newStart < 0 || hunk.newCount < 0 {
                        return "Negative hunk bounds: \(hunk)"
                    }
                    for line in hunk.lines where line.text.count > sample.lineLength + 16 {
                        return "Line exceeded clipped length bound \(sample.lineLength): len=\(line.text.count)"
                    }
                }
            }
            // Also fuzz DiffParser.unquote with malformed escapes / high-byte octals
            _ = DiffParser.unquote(Substring("\"\\377\\x41\\n\\\"trailing"))
            _ = DiffParser.hunkHeader(Substring("@@ -999999999999999999999,1 +1,1 @@"))
            return nil
        }
    }
}
