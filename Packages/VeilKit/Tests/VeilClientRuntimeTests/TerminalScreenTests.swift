import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

private func screen(_ chunks: [String]) -> TerminalScreen {
    var screen = TerminalScreen()
    for chunk in chunks { screen.feed(Data(chunk.utf8)) }
    return screen
}

@Suite struct TerminalScreenTests {
    @Test func terminalInputUsesHostFlag() {
        var flow = VPSetupFlow.with { $0.phase = .running; $0.action = .login; $0.step = 1; $0.steps = 1 }
        #expect(!flow.showsTerminalInput)
        flow.acceptsInput = false
        #expect(!flow.showsTerminalInput)
        flow.acceptsInput = true
        #expect(flow.showsTerminalInput)

        flow.action = .install
        flow.steps = 2
        flow.acceptsInput = true
        #expect(flow.showsTerminalInput)
        flow.step = 2
        flow.acceptsInput = false
        #expect(!flow.showsTerminalInput)

        flow.step = 1
        flow.steps = 1
        flow.action = .configure
        flow.acceptsInput = true
        #expect(flow.showsTerminalInput)

        flow.clearAcceptsInput()
        flow.action = .update
        #expect(!flow.showsTerminalInput)
        flow.action = .login
        flow.phase = .verifying
        #expect(!flow.showsTerminalInput)
    }

    @Test func linesAndColorsDropped() {
        #expect(screen(["\u{1B}[1;32mInstalled\u{1B}[0m codex\r\n", "done\r\n"]).lines == ["Installed codex", "done", ""])
    }

    @Test func progressBarsRedrawInPlace() {
        let output = screen(["Downloading  10%", "\rDownloading  55%", "\r\u{1B}[KDownloading 100%\r\n"])
        #expect(output.lines == ["Downloading 100%", ""])
        #expect(screen(["####   \r##\n"]).lines == ["####   ", ""])
    }

    @Test func cursorMovesStayWithinWhatWasPrinted() {
        // Two status lines redrawn by moving up, as package managers do.
        let output = screen(["a: waiting\nb: waiting\n", "\u{1B}[2A\u{1B}[2Ka: done\n\u{1B}[2Kb: done\n"])
        #expect(output.lines == ["a: done", "b: done", ""])
        #expect(screen(["abc\u{1B}[2Dx"]).lines == ["axc"])
        #expect(screen(["abc\u{1B}[1Gz"]).lines == ["zbc"])
    }

    @Test func utf8SplitAcrossChunksAndLinksAreKept() {
        let bytes = Array("登录 https://chatgpt.com/device".utf8)
        var output = TerminalScreen()
        output.feed(Data(bytes[0..<2]))
        output.feed(Data(bytes[2...]))
        #expect(output.text == "登录 https://chatgpt.com/device")
        // OSC 8 hyperlinks keep their visible text.
        #expect(screen(["\u{1B}]8;;https://x.ai\u{1B}\\open x.ai\u{1B}]8;;\u{07} now"]).text == "open x.ai now")
    }

    @Test func privateModesTabsAndBackspaces() {
        #expect(screen(["\u{1B}[?25lab\u{08}c\tz\u{1B}[?25h"]).text == "ac      z")
    }

    @Test func historyIsBounded() {
        var output = TerminalScreen(maxLines: 3)
        output.feed(Data("1\n2\n3\n4\n5".utf8))
        #expect(output.lines == ["3", "4", "5"])
    }

    @Test func adversarialCSIAndZeroMaxLinesStayBounded() {
        var zero = TerminalScreen(maxLines: 0)
        zero.feed(Data("a\nb\nc".utf8))
        #expect(zero.text == "c")

        var jump = TerminalScreen()
        jump.feed(Data("\u{1B}[999999999Cx\u{1B}[9223372036854775807C\u{1B}[1Cy\u{1B}[1K".utf8))
        #expect(jump.lines.count == 1)
        #expect(jump.lines[0].count <= 4096)

        var unterminated = TerminalScreen()
        unterminated.feed(Data(("\u{1B}[" + String(repeating: "1;", count: 200) + "hello").utf8))
        #expect(unterminated.text.contains("hello"))
    }

    @Test func maxIntCSIParametersAcrossCursorCommandsDoNotOverflow() {
        var screen = TerminalScreen()
        let big = String(Int.max)
        for cmd in ["A", "B", "C", "D", "E", "F", "G"] {
            screen.feed(Data("\u{1B}[\(big)\(cmd)z".utf8))
        }
        #expect(!screen.lines.isEmpty)
        #expect(screen.lines.count <= 5000)
        #expect(screen.lines.allSatisfy { $0.count <= 4096 })
    }
}
