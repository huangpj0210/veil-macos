import Foundation
import Testing

/// Deterministic SplitMix64 generator for reproducible, fast property tests.
struct PropRNG: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        precondition(range.lowerBound <= range.upperBound)
        let span = UInt64(bitPattern: Int64(range.upperBound) &- Int64(range.lowerBound))
        if span == UInt64.max {
            return Int(truncatingIfNeeded: Int64(bitPattern: nextUInt64()))
        }
        let limit = span &+ 1
        let offset = nextUInt64() % limit
        return range.lowerBound + Int(truncatingIfNeeded: Int64(bitPattern: offset))
    }

    mutating func nextBool(trueNumerator: Int = 1, denominator: Int = 2) -> Bool {
        nextInt(in: 0...(denominator - 1)) < trueNumerator
    }

    mutating func pick<C: RandomAccessCollection>(_ items: C) -> C.Element {
        precondition(!items.isEmpty)
        let offset = nextInt(in: 0...(items.count - 1))
        return items[items.index(items.startIndex, offsetBy: offset)]
    }

    mutating func shuffle<T>(_ values: inout [T]) {
        guard values.count > 1 else { return }
        for i in stride(from: values.count - 1, through: 1, by: -1) {
            let j = nextInt(in: 0...i)
            values.swapAt(i, j)
        }
    }

    mutating func nextString(
        lengthRange: ClosedRange<Int> = 0...32,
        alphabet: [Character] = Array("abcdefghijklmnopqrstuvwxyz0123456789_-./ \\\"'`$(){}[]\n")
    ) -> String {
        let len = nextInt(in: lengthRange)
        guard len > 0 else { return "" }
        var out = ""
        out.reserveCapacity(len)
        for _ in 0..<len {
            out.append(pick(alphabet))
        }
        return out
    }
}

enum PropCheck {
    static let defaultBaseSeed: UInt64 = 0x5EED_0001_2026_1212

    static func effectiveSeed(label: String, override: UInt64?) -> UInt64 {
        if let override { return override }
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_SEED"],
           let parsed = UInt64(raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed ^ fnv1a64(label)
        }
        return defaultBaseSeed ^ fnv1a64(label)
    }

    static func effectiveIterations(_ defaultCount: Int) -> Int {
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_ITERS"],
           let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return defaultCount
    }

    static func forAll<T>(
        _ label: String,
        iterations: Int = 100,
        seed overrideSeed: UInt64? = nil,
        maxShrinks: Int = 64,
        generate: (inout PropRNG) -> T,
        shrink: (T) -> [T] = { _ in [] },
        check: (T) throws -> String?
    ) rethrows {
        let seed = effectiveSeed(label: label, override: overrideSeed)
        let count = effectiveIterations(iterations)
        var rng = PropRNG(seed: seed)

        for iteration in 0..<count {
            let initial = generate(&rng)
            if let reason = try runCheck(initial, check: check) {
                var best = initial
                var bestReason = reason
                var shrinksApplied = 0
                outer: while shrinksApplied < maxShrinks {
                    for candidate in shrink(best) {
                        if let nextReason = try runCheck(candidate, check: check) {
                            best = candidate
                            bestReason = nextReason
                            shrinksApplied += 1
                            continue outer
                        }
                    }
                    break
                }
                Issue.record("[\(label)] seed=\(seed) iteration=\(iteration) shrinks=\(shrinksApplied) counterexample=\(String(describing: best)) failure=\(bestReason)")
                return
            }
        }
    }

    private static func runCheck<T>(_ value: T, check: (T) throws -> String?) rethrows -> String? {
        try check(value)
    }

    static func shrinkString(_ s: String) -> [String] {
        guard !s.isEmpty else { return [] }
        var candidates: [String] = [""]
        if s.count > 1 {
            let mid = s.index(s.startIndex, offsetBy: s.count / 2)
            candidates.append(String(s[..<mid]))
            candidates.append(String(s[mid...]))
        }
        if s.count <= 16 {
            for idx in s.indices {
                var copy = s
                copy.remove(at: idx)
                candidates.append(copy)
            }
        }
        return candidates
    }

    static func shrinkArray<T>(_ xs: [T]) -> [[T]] {
        guard !xs.isEmpty else { return [] }
        var candidates: [[T]] = [[]]
        if xs.count > 1 {
            let mid = xs.count / 2
            candidates.append(Array(xs[..<mid]))
            candidates.append(Array(xs[mid...]))
        }
        if xs.count <= 12 {
            for idx in xs.indices {
                var copy = xs
                copy.remove(at: idx)
                candidates.append(copy)
            }
        }
        return candidates
    }

    private static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return hash
    }
}
