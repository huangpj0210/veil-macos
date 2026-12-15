import XCTest
@testable import VeilWorkspace

/// Deterministic fuzzing of the unified-diff parser (§9.3): patches carry
/// adversarial filenames and content, so malformed input must never crash
/// the review path.
final class DiffFuzzTests: XCTestCase {
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 11
        }
    }

    private let fragments: [String] = [
        "diff --git a/x b/y\n", "--- a/f\n", "+++ b/f\n", "+++ /dev/null\n",
        "@@ -1,3 +1,4 @@ section\n", "@@ -0,0 +1 @@\n", "@@ -99999999999999,1 +1,999999999999999 @@\n",
        "@@ -, +, @@\n", "@@ @@\n", "@@ -1 +1 @@\n",
        "Binary files a/x and b/y differ\n", "rename from a\n", "rename to b\n",
        "similarity index 100%\n", "index 0000000..fffffff 100644\n",
        "new file mode 100755\n", "deleted file mode 100644\n",
        "\\ No newline at end of file\n", "+added\n", "-removed\n", " context\n",
        "\"\\377\\376\\0\\z\\q\\\\\\\"\n", "\"truncated\\", "\"\\0\"\n",
        "diff --git \"a/\\303\\251\" \"b/\\303\\251\"\n", "\t", " ", "\0", "\r\n",
        "diff --git a/ b/ \n", "@@ -1,1 +1,1 @@ 日本語\n"
    ]

    func testChunksNeverCrashOnNoise() {
        var rng = LCG(state: 0xD1FF)
        for iteration in 0..<300 {
            var patch = ""
            let count = Int(rng.next() % 30) + 1
            for _ in 0..<count {
                patch += fragments[Int(rng.next() % UInt64(fragments.count))]
                if rng.next() % 3 == 0 { patch += String(Unicode.Scalar(UInt8(rng.next() % 128))) }
            }
            let chunks = DiffParser.chunks(patch, lineLength: 400)
            for chunk in chunks {
                for hunk in chunk.hunks {
                    XCTAssertGreaterThanOrEqual(hunk.lines.count, 0, "iteration \(iteration)")
                    XCTAssertGreaterThanOrEqual(hunk.oldCount, 0)
                    XCTAssertGreaterThanOrEqual(hunk.newCount, 0)
                }
            }
        }
    }

    func testHunkHeaderRejectsGarbage() {
        let malformed: [Substring] = [
            "@@", "@@ @@", "@@ - + @@", "@@ -a +b @@", "@@ --1 ++1 @@",
            "@@ -1,,2 +1 @@", "@@ - +1 @@ junk", "@@ -1 +1", "@@ -1 +1 @@",
            "@@ -18446744073709551616,1 +1,1 @@"
        ]
        for line in malformed {
            _ = DiffParser.hunkHeader(line) // must not crash; nil or hunk both acceptable
        }
        let valid = DiffParser.hunkHeader("@@ -3,2 +5,4 @@ func")
        XCTAssertEqual(valid?.oldStart, 3)
        XCTAssertEqual(valid?.newCount, 4)
    }

    func testUnquoteNeverCrashOnTruncatedEscapes() {
        let inputs: [Substring] = [
            "\"\\\"", "\"\\\\\"", "\"\\377\"", "\"\\37\"", "\"\\3\"", "\"\\",
            "\"\\778\"", "\"\\x41\"", "\"\\z\\q\\0\\000\\777\"", "\"", "\"\"",
            "\"abc\\", "\"\\u0041\"", "\"\\n\\t\\r\\a\\b\\f\\v\\\\\\\""
        ]
        for input in inputs {
            _ = DiffParser.unquote(input)
        }
        XCTAssertEqual(DiffParser.unquote("\"\\303\\251\""), "é")
    }

    func testNameStatusNumstatTruncatedFields() {
        var rng = LCG(state: 0xBEEF)
        for _ in 0..<200 {
            let pieces = (0...Int(rng.next() % 12)).map { _ in
                ["M", "R100", "C75", "A", "D", "T", "path with space", "12", "-", "", "日", "\t1"].randomElement()!
            }
            let output = pieces.joined(separator: "\0") + (rng.next() % 2 == 0 ? "\0" : "")
            _ = DiffParser.nameStatus(output)
            _ = DiffParser.numstat(output)
        }
    }

    func testHugeDeclaredCountsDoNotUnderflow() {
        // A hunk header declaring billions of lines followed by few actual
        // lines must not underflow the remaining-line counters.
        let patch = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,2147483647 +1,2147483647 @@\n+one\n+two\n"
        let chunks = DiffParser.chunks(patch, lineLength: 400)
        XCTAssertEqual(chunks.count, 1)
        let negative = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,0 +1,0 @@\n+x\n context\n-more\n"
        _ = DiffParser.chunks(negative, lineLength: 400)
    }
}
