import Foundation
import Testing
@testable import VeilUI

private struct UIPropRNG: Sendable {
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
    mutating func pick<C: RandomAccessCollection>(_ items: C) -> C.Element {
        items[items.index(items.startIndex, offsetBy: nextInt(in: 0...(items.count - 1)))]
    }
}

private enum UIPropCheck {
    static let baseSeed: UInt64 = 0x5EED_0007_2026_1212
    static func forAll<T>(
        _ label: String,
        iterations: Int = 80,
        generate: (inout UIPropRNG) -> T,
        check: (T) throws -> String?
    ) rethrows {
        let seed: UInt64
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_SEED"], let p = UInt64(raw) {
            seed = p ^ fnv(label)
        } else {
            seed = baseSeed ^ fnv(label)
        }
        let count = ProcessInfo.processInfo.environment["VEIL_PROP_ITERS"].flatMap(Int.init) ?? iterations
        var rng = UIPropRNG(seed: seed)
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

@Suite("UIPropertyTests")
struct UIPropertyTests {
    // MARK: - BUG-43 / INV-30: MarkdownParser bounded recursion depth & fuzz termination

    @Test("BUG-43 / INV-30: MarkdownParser bounds quote recursion depth and terminates on adversarial syntax")
    func markdownParserBoundedDepth() {
        let tokens = [
            "# Heading\n", "## Sub\n", "> ", "```swift\nlet x = 1\n```\n",
            "- item\n", "1. num\n", "| a | b |\n| --- | --- |\n| 1 | 2 |\n",
            "**bold** `code` [link](url) ", "---\n", "\n\n",
        ]

        func quoteDepth(_ blocks: [MarkdownBlock]) -> Int {
            var worst = 0
            for b in blocks {
                if case let .quote(inner) = b {
                    worst = max(worst, 1 + quoteDepth(inner))
                }
            }
            return worst
        }

        UIPropCheck.forAll("BUG-43.markdownDepth", iterations: 120) { rng -> String in
            let nestedQuotes = String(repeating: "> ", count: rng.nextInt(in: 35...90)) + "deep\n"
            let mix = (0..<rng.nextInt(in: 2...12)).map { _ in rng.pick(tokens) }.joined()
            return nestedQuotes + "\n" + mix
        } check: { src in
            let parsed = MarkdownParser.blocks(src)
            let depth = quoteDepth(parsed)
            if depth > 33 {
                return "Quote depth \(depth) exceeded bound 33"
            }
            return nil
        }
    }

    // MARK: - INV-30 / Suspect-4: MarkdownRenderingCache streaming equivalence vs fresh parse

    @Test("INV-30 / Suspect-4: MarkdownRenderingCache streaming matches fresh MarkdownParser.blocks across random splits")
    @MainActor
    func markdownCacheMatchesFreshParse() {
        let snippets = [
            "# Section A\n\nParagraph text with `inline`.\n\n",
            "First line\n---\n\n",
            "- alpha\n  - nested\n- beta\n\n",
            "```swift\nfunc f() {\n    print(1)\n}\n```\n\n",
            "> quote one\n> quote two\n\n",
            "| H1 | H2 |\n| :--- | ---: |\n| c1 | c2 |\n| c3 | c4 |\n\n",
            "Plain trailing paragraph\nwith soft wrap\n",
        ]

        UIPropCheck.forAll("INV-30.markdownCacheEquivalence", iterations: 60) { rng in
            let count = rng.nextInt(in: 2...6)
            let doc = (0..<count).map { _ in rng.pick(snippets) }.joined()
            let scalars = Array(doc.unicodeScalars)
            var offsets: [Int] = []
            var pos = 0
            while pos < scalars.count {
                pos = min(scalars.count, pos + rng.nextInt(in: 3...29))
                offsets.append(pos)
            }
            if offsets.last != scalars.count { offsets.append(scalars.count) }
            return (doc: doc, offsets: offsets)
        } check: { sample in
            let cache = MarkdownRenderingCache()
            let scalars = Array(sample.doc.unicodeScalars)
            for offset in sample.offsets {
                var sub = String.UnicodeScalarView()
                sub.append(contentsOf: scalars.prefix(offset))
                let prefix = String(sub)
                let cached = cache.blocks(for: prefix)
                let fresh = MarkdownParser.blocks(prefix)
                if cached != fresh {
                    return "Cache diverged from fresh MarkdownParser at offset \(offset)/\(scalars.count); prefix=\(prefix.debugDescription)"
                }
            }
            return nil
        }
    }
}
