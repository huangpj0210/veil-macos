import Foundation
import Testing
import VeilProtocol
import VeilTransport
@testable import VeilClientRuntime

@Suite struct TerminalInteractionTests {
    @Test func findAcrossSoftWrapsButNotNewlines() {
        let emu = TerminalEmulator(rows: 3, cols: 5)
        emu.feed("ab中文cdEF\r\nXY")
        let grid = emu.activeGrid
        #expect(grid.search("文cdef") == [.init(row: 1, col: 0, length: 6)])
        #expect(grid.search("efxy").isEmpty)
        #expect(grid.search("中文c") == [.init(row: 0, col: 2, length: 6)])
        let selection = TerminalSelection(anchor: .init(row: 0, col: 0), active: .init(row: 2, col: 0))
        #expect(grid.text(in: selection) == "ab中文cdEF")
    }

    @Test func newestMatchesSurviveLimitAndRingWrap() {
        let emu = TerminalEmulator(rows: 2, cols: 18, maxScrollback: 3)
        for i in 0..<12 { emu.feed("step \(i) 中文\r\n") }
        let grid = emu.activeGrid
        #expect(grid.search("step", maxMatches: 2).map(\.row) == [2, 3])
        #expect(grid.search("step", maxMatches: 0).isEmpty)
        #expect(grid.search("文").last?.length == 2)
    }

    @Test func repeatedPrefixesAndUnicodeGraphemes() {
        let emu = TerminalEmulator(rows: 3, cols: 6)
        emu.feed("xAaaB中e\u{301}👩‍💻")
        let grid = emu.activeGrid
        #expect(grid.search("aab") == [.init(row: 0, col: 2, length: 3)])
        #expect(grid.search("中É👩‍💻") == [.init(row: 1, col: 0, length: 5)])
        #expect(grid.search("💻").isEmpty)
    }

    @Test func combiningAtRightMarginKeepsDeferredWrapAcrossChunks() {
        for value in ["abce\u{301}", "ab👩‍💻", "ab👍🏽"] {
            for split in 0...value.utf8.count {
                let emu = TerminalEmulator(rows: 1, cols: 4)
                emu.feed(Data(value.utf8.prefix(split)))
                emu.feed(Data(value.utf8.dropFirst(split)))
                #expect(emu.activeGrid.scrollbackCount == 0)
                #expect(emu.activeGrid.line(atScreenRow: 0).renderedText() == value)
                emu.feed("中")
                #expect(emu.activeGrid.line(atAbsoluteRow: 0).renderedText() == value)
                #expect(emu.activeGrid.line(atScreenRow: 0).renderedText() == "中")
            }
        }
    }

    @Test func resizeBatchesKeepOnlyTheFinalChangedSize() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let session = TerminalSession(info: .with {
            $0.terminalID = "trm_test"
            $0.running = true
            $0.rows = 24
            $0.cols = 80
        })
        session.attach(client: client)
        defer { session.detach(); client.close(); peer.close() }
        session.resize(rows: 24, cols: 60)
        session.resize(rows: 24, cols: 80)
        try await Task.sleep(for: .milliseconds(60))
        session.resize(rows: 24, cols: 90)
        session.resize(rows: 24, cols: 100)
        try await Task.sleep(for: .milliseconds(60))
        session.sendText("done")
        var widths: [UInt32] = []
        for try await frame in peer.inbound {
            guard case let .streamItem(item) = frame.kind else { continue }
            let input = try VPTerminalInput(serializedBytes: item.payload)
            if !input.data.isEmpty { break }
            widths.append(input.cols)
        }
        #expect(widths == [100])
    }
}
