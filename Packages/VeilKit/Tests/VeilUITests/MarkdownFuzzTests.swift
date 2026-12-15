import Testing
@testable import VeilUI

/// Deterministic fuzz regressions for the Markdown parser: it consumes
/// adversarial agent output on every assistant message, so malformed input
/// must never crash or wedge the renderer (mirrors TerminalFuzz / DiffFuzz).
@Suite struct MarkdownFuzzTests {
    @Test func noiseNeverCrashes() {
        // A fixed pseudo-random stream of markdown metacharacters.
        var state: UInt64 = 0x9E3779B97F4A7C15
        func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
        let alphabet: [String] = ["```", "#", ">", "-", "1.", "|", "---", "[ ]", "[x]", "``", "~", "===", "\\", " ", "\t", "a", "*", "_"]
        for round in 0..<60 {
            var source = ""
            let lineCount = Int(next() % 40) + 1
            for _ in 0..<lineCount {
                let parts = Int(next() % 5) + 1
                var line = ""
                for _ in 0..<parts {
                    line += alphabet[Int(next() % UInt64(alphabet.count))]
                }
                source += line + "\n"
            }
            let blocks = MarkdownParser.blocks(source)
            // Parsing terminates and yields a finite block tree; walk quotes.
            var stack = blocks
            var visited = 0
            while let block = stack.popLast() {
                visited += 1
                if case let .quote(inner) = block { stack.append(contentsOf: inner) }
                #expect(visited < 100_000)
            }
        }
    }

    @Test func deepQuotesStopAtDepthCap() {
        // 200 nested quote levels must not recurse unboundedly.
        var source = ""
        for depth in 0..<200 {
            source += String(repeating: ">", count: depth + 1) + " level \(depth)\n"
        }
        let blocks = MarkdownParser.blocks(source)
        var depth = 0
        var current: [MarkdownBlock] = blocks
        while case let .quote(inner)? = current.first {
            depth += 1
            current = inner
        }
        #expect(depth <= 33)
    }

    @Test func hugeTableStaysBounded() {
        var source = "|" + String(repeating: "h|", count: 500) + "\n"
        source += "|" + String(repeating: "---|", count: 500) + "\n"
        for _ in 0..<100 {
            source += "|" + String(repeating: "x|", count: 600) + "\n"
        }
        let blocks = MarkdownParser.blocks(source)
        guard case let .table(header, rows) = blocks.first else {
            Issue.record("expected a table")
            return
        }
        #expect(rows.allSatisfy { $0.count == header.count })
    }

    @Test func truncatedAndOverlappingFences() {
        // Fences that open and never close, mismatched markers, short closers.
        #expect(!MarkdownParser.blocks("```\n``\n").isEmpty)
        #expect(!MarkdownParser.blocks("~~~\n```\n").isEmpty)
        #expect(!MarkdownParser.blocks("````\n```\nstill open").isEmpty)
        let mismatched = MarkdownParser.blocks("~~~\n```\nbody")
        guard case let .code(_, code) = mismatched.first else {
            Issue.record("expected a code block")
            return
        }
        #expect(code.contains("```"))
    }

    @Test func invalidUTF8AndControlBytes() {
        var bytes: [UInt8] = []
        for index in 0..<512 {
            bytes.append(UInt8(truncatingIfNeeded: index &* 31 &+ 7))
        }
        bytes.append(contentsOf: Array("```\n".utf8))
        bytes.append(contentsOf: [0xFF, 0xFE, 0x00, 0x01])
        let source = String(decoding: bytes, as: UTF8.self)
        _ = MarkdownParser.blocks(source)
    }

    @Test func emptyAndWhitespaceOnlyInputs() {
        #expect(MarkdownParser.blocks("").isEmpty || MarkdownParser.blocks("") == [.paragraph("")])
        _ = MarkdownParser.blocks("\n\n\n")
        _ = MarkdownParser.blocks("   \t  \n  \t ")
        _ = MarkdownParser.blocks(String(repeating: ">", count: 10_000))
        _ = MarkdownParser.blocks(String(repeating: "#", count: 10_000))
    }
}
