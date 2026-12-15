import Foundation
import Testing
@testable import veil

@Suite struct SanitizationTests {
    @Test func plainTextPassesThroughUnchanged() {
        #expect(terminalSanitized("hello world 你好 مرحبا") == "hello world 你好 مرحبا")
        #expect(terminalSanitized("line1\nline2\ttabbed") == "line1\nline2\ttabbed")
    }

    @Test func escapeSequencesAreStripped() {
        // ESC[2K clears the line in a real terminal; the escape byte must never survive.
        #expect(terminalSanitized("safe\u{1B}[2Ktext") == "safe[2Ktext")
        #expect(terminalSanitized("\u{1B}]8;;https://evil.example\u{7}click\u{1B}]8;;\u{7}") == "]8;;https://evil.exampleclick]8;;")
    }

    @Test func c0AndC1ControlsAreStrippedExceptNewlineAndTab() {
        #expect(terminalSanitized("a\u{0}b") == "ab")
        #expect(terminalSanitized("a\u{7}b") == "ab") // BEL
        #expect(terminalSanitized("a\u{9B}6nb") == "a6nb") // CSI single-byte
        #expect(terminalSanitized("keep\nme\tok") == "keep\nme\tok")
    }

    @Test func bidiOverridesAndIsolatesAreStripped() {
        // RLO/PDF pair can visually invert what the user reads (Trojan Source class).
        #expect(terminalSanitized("rm\u{202E}fnords\u{202C}") == "rmfnords")
        #expect(terminalSanitized("a\u{2066}b\u{2069}c") == "abc")
    }

    @Test func legitimateBidiAndCJKTextPassThrough() {
        // Arabic text with plain directional marks (not overrides) must survive.
        #expect(terminalSanitized("مرحبا بالعالم") == "مرحبا بالعالم")
        #expect(terminalSanitized("日本語テスト") == "日本語テスト")
    }
}
