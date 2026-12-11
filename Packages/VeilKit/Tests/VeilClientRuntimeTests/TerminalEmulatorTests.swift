import Foundation
import Testing
@testable import VeilClientRuntime

@Suite struct TerminalEmulatorTests {
    @Test func packedCellLayoutIs16Bytes() {
        #expect(MemoryLayout<TerminalCell>.size == 16)
        #expect(MemoryLayout<TerminalCell>.stride == 16)
    }

    @Test func asciiFastPathAndDeferredWrap() {
        let emu = TerminalEmulator(rows: 4, cols: 10)
        // Writing exact column width sets deferred wrap without advancing row yet.
        emu.feed("0123456789")
        #expect(emu.cursorRow == 0)
        #expect(emu.cursorCol == 9)
        #expect(emu.activeGrid.line(atScreenRow: 0).renderedText() == "0123456789")
        #expect(!emu.activeGrid.line(atScreenRow: 0).isWrapped)

        // Next printable triggers wrap.
        emu.feed("A")
        #expect(emu.cursorRow == 1)
        #expect(emu.cursorCol == 1)
        #expect(emu.activeGrid.line(atScreenRow: 0).isWrapped)
        #expect(emu.activeGrid.line(atScreenRow: 1).renderedText() == "A")
    }

    @Test func sgrColors16And256AndTrueColorBothSeparators() {
        let emu = TerminalEmulator(rows: 3, cols: 20)
        emu.feed("\u{1B}[1;31mR\u{1B}[38;5;196mI\u{1B}[38;2;12;34;56mT\u{1B}[48:2::77:88:99mC\u{1B}[4:3mU\u{1B}[0mN")

        let row = emu.activeGrid.line(atScreenRow: 0)
        #expect(row.cells[0].codepoint == UInt32(Character("R").asciiValue!))
        #expect(row.cells[0].flagSet.contains(.bold))
        #expect(TerminalColor.unpack(row.cells[0].fg) == .indexed(1))

        #expect(TerminalColor.unpack(row.cells[1].fg) == .indexed(196))
        #expect(TerminalColor.unpack(row.cells[2].fg) == .rgb(12, 34, 56))
        #expect(TerminalColor.unpack(row.cells[3].bg) == .rgb(77, 88, 99))
        #expect(row.cells[4].flagSet.contains(.curlyUnderline))
        #expect(row.cells[5].fg == TerminalColor.defaultFG)
        #expect(row.cells[5].bg == TerminalColor.defaultBG)
        #expect(row.cells[5].flags == 0)
    }

    @Test func cjkWideCharactersCombiningAndSplitUTF8() {
        let emu = TerminalEmulator(rows: 3, cols: 5)
        // "中" is 3 UTF-8 bytes; split across two chunks!
        let bytes = Array("A中文B".utf8)
        emu.feed(Data(bytes.prefix(2)))
        emu.feed(Data(bytes.dropFirst(2)))

        // Col 0: A, Col 1..2: 中 (wide + continuation), Col 3..4: 文 (wide + continuation), then B wraps to row 1.
        let r0 = emu.activeGrid.line(atScreenRow: 0)
        let r1 = emu.activeGrid.line(atScreenRow: 1)
        #expect(r0.renderedText() == "A中文")
        #expect(r0.cells[1].isWide)
        #expect(r0.cells[2].isWideContinuation)
        #expect(r0.cells[3].isWide)
        #expect(r0.cells[4].isWideContinuation)
        #expect(r1.renderedText() == "B")

        // Combining mark + emoji ZWJ grapheme cluster
        emu.feed("e\u{0301}👩\u{200D}💻")
        let r1Text = emu.activeGrid.line(atScreenRow: 1).renderedText()
        #expect(r1Text.contains("e\u{0301}"))
        #expect(r1Text.contains("👩\u{200D}💻"))
    }

    @Test func alternateScreenAndScrollRegionsAndCursorSave() {
        let emu = TerminalEmulator(rows: 5, cols: 20)
        emu.feed("primary-line\r\n")
        emu.feed("\u{1B}[3;10H") // row 2, col 9
        emu.feed("\u{1B}[?1049h")
        #expect(emu.usingAlternateScreen)
        #expect(emu.activeGrid.maxScrollback == 0)
        emu.feed("alt-content")
        #expect(emu.activeGrid.line(atScreenRow: 0).renderedText() == "alt-content")

        emu.feed("\u{1B}[?1049l")
        #expect(!emu.usingAlternateScreen)
        #expect(emu.cursorRow == 2)
        #expect(emu.cursorCol == 9)
        #expect(emu.activeGrid.line(atScreenRow: 0).renderedText() == "primary-line")

        // DECSTBM scroll region (rows 2..4 -> 0-based 1..3)
        emu.feed("\u{1B}[2J\u{1B}[H")
        emu.feed("top\r\nmid1\r\nmid2\r\nmid3\r\nbottom")
        emu.feed("\u{1B}[2;4r\u{1B}[4;1H\n")
        #expect(emu.activeGrid.line(atScreenRow: 0).renderedText() == "top")
        #expect(emu.activeGrid.line(atScreenRow: 1).renderedText() == "mid2")
        #expect(emu.activeGrid.line(atScreenRow: 2).renderedText() == "mid3")
        #expect(emu.activeGrid.line(atScreenRow: 3).renderedText() == "")
        #expect(emu.activeGrid.line(atScreenRow: 4).renderedText() == "bottom")
    }

    @Test func oscMetadataHyperlinksAndDeviceQueries() {
        let emu = TerminalEmulator(rows: 4, cols: 40, palette: .dark)
        var replies: [String] = []
        emu.onResponse = { replies.append(String(decoding: $0, as: UTF8.self)) }

        emu.feed("\u{1B}]0;build-shell\u{07}")
        emu.feed("\u{1B}]7;file://localhost/Users/test/repo\u{1B}\\")
        emu.feed("\u{1B}]133;A\u{07}")
        emu.feed("\u{1B}]8;;https://example.com/docs\u{1B}\\docs\u{1B}]8;;\u{1B}\\")
        emu.feed("\r\nvisit https://veildawn.com/guide now")
        emu.feed("\u{1B}[c\u{1B}[6n\u{1B}]11;?\u{07}")

        #expect(emu.title == "build-shell")
        #expect(emu.currentDirectory == "/Users/test/repo")
        #expect(!emu.promptRows.isEmpty)
        #expect(emu.extractURL(at: TerminalPoint(row: 0, col: 1)) == "https://example.com/docs")
        #expect(emu.extractURL(at: TerminalPoint(row: 1, col: 10)) == "https://veildawn.com/guide")
        #expect(replies.contains("\u{1B}[?62;22c"))
        #expect(replies.contains(where: { $0.hasPrefix("\u{1B}[") && $0.hasSuffix("R") }))
        #expect(replies.contains(where: { $0.hasPrefix("\u{1B}]11;rgb:") }))
    }

    @Test func scrollbackSelectionAndSearch() {
        let emu = TerminalEmulator(rows: 3, cols: 30, maxScrollback: 50)
        for i in 1...10 {
            emu.feed("line-\(i): token_match_\(i)\r\n")
        }
        #expect(emu.activeGrid.scrollbackCount > 0)
        let matches = emu.activeGrid.search("TOKEN_MATCH_")
        #expect(matches.count == 10)
        let specific = emu.activeGrid.search("TOKEN_MATCH_1")
        #expect(specific.count == 2) // 1 and 10
        if let first = specific.first {
            let sel = TerminalSelection(
                anchor: TerminalPoint(row: first.row, col: first.col),
                active: TerminalPoint(row: first.row, col: first.col + first.length - 1)
            )
            #expect(emu.activeGrid.text(in: sel) == "token_match_1")
        }
    }

    @Test func parserThroughputBenchmark16MB() {
        let emu = TerminalEmulator(rows: 40, cols: 120, maxScrollback: 10_000)
        let pattern = Data("\u{1B}[32m[INFO]\u{1B}[0m build step completed in 12ms — module=VeilUI status=ok 中文日志\r\n".utf8)
        let targetBytes = 16 * 1024 * 1024
        var payload = Data()
        payload.reserveCapacity(targetBytes + pattern.count)
        while payload.count < targetBytes {
            payload.append(pattern)
        }

        let start = ContinuousClock.now
        emu.feed(payload)
        let elapsed = start.duration(to: ContinuousClock.now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let mbPerSec = (Double(payload.count) / (1024 * 1024)) / max(seconds, 0.0001)
        print(String(format: "BENCHMARK TerminalEmulator 16MB mixed+CJK parse: %.2f ms (%.1f MB/s)", seconds * 1000.0, mbPerSec))
        #if DEBUG
        #expect(mbPerSec > 5.0)
        #else
        #expect(mbPerSec > 50.0)
        #endif

        // Also benchmark pure ASCII + ANSI throughput.
        let asciiEmu = TerminalEmulator(rows: 40, cols: 120, maxScrollback: 10_000)
        let asciiPattern = Data("\u{1B}[32m[INFO]\u{1B}[0m build step completed in 12ms module=VeilUI status=ok target=arm64\r\n".utf8)
        var asciiPayload = Data()
        asciiPayload.reserveCapacity(targetBytes + asciiPattern.count)
        while asciiPayload.count < targetBytes { asciiPayload.append(asciiPattern) }
        let asciiStart = ContinuousClock.now
        asciiEmu.feed(asciiPayload)
        let asciiElapsed = asciiStart.duration(to: ContinuousClock.now)
        let asciiSecs = Double(asciiElapsed.components.seconds) + Double(asciiElapsed.components.attoseconds) / 1e18
        let asciiMBps = (Double(asciiPayload.count) / (1024 * 1024)) / max(asciiSecs, 0.0001)
        print(String(format: "BENCHMARK TerminalEmulator 16MB ASCII+ANSI parse: %.2f ms (%.1f MB/s)", asciiSecs * 1000.0, asciiMBps))
        #if DEBUG
        #expect(asciiMBps > 5.0)
        #else
        #expect(asciiMBps > 40.0)
        #endif
    }
}
