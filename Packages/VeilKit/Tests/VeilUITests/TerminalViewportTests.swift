import AppKit
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilTransport
@testable import VeilUI

@Suite struct TerminalViewportTests {
    @Test func candidateAndOverlayMeasureGraphemesInCells() {
        let text = "中e\u{301}👩‍💻"
        let mark = TerminalComposition(text, selection: .init(location: 3, length: 0))
        #expect(mark.width == 5)
        #expect(mark.startColumn(cursor: 9, columns: 10) == 5)
        #expect(mark.column(atUTF16: 1) == 2)
        #expect(mark.column(atUTF16: 2) == 2)
        #expect(mark.column(atUTF16: NSNotFound) == 3)
        #expect(mark.column(atUTF16: text.utf16.count) == 5)
    }

    @MainActor @Test func markedTextStaysLocalUntilCommitted() async throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let session = TerminalSession(info: .with { $0.terminalID = "trm_ime"; $0.running = true })
        session.attach(client: client)
        let view = TerminalNSView(session: session)
        defer { view.teardown(); session.detach(); client.close(); peer.close() }
        let replacement = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("zhong", selectedRange: .init(location: 4, length: 1), replacementRange: replacement)
        #expect(view.selectedRange() == NSRange(location: 4, length: 1))
        var actual = replacement
        let marked = view.attributedSubstring(forProposedRange: .init(location: 2, length: 20), actualRange: &actual)
        #expect(marked?.string == "ong")
        #expect(actual == NSRange(location: 2, length: 3))
        view.insertText("中", replacementRange: replacement)
        #expect(!view.hasMarkedText())
        #expect(view.selectedRange().location == NSNotFound)
        session.sendText("done")
        var bytes = Data()
        for try await frame in peer.inbound {
            guard case let .streamItem(item) = frame.kind else { continue }
            let input = try VPTerminalInput(serializedBytes: item.payload)
            if input.data == Data("done".utf8) { break }
            bytes.append(input.data)
        }
        #expect(bytes == Data("中".utf8))
    }

    @Test func scrollAnchorAndSelectionSurviveBufferGrowthAndEviction() {
        let emu = TerminalEmulator(rows: 3, cols: 10, maxScrollback: 4)
        emu.feed("a\r\nb\r\nc\r\nd\r\ne")
        var viewport = TerminalViewport()
        viewport.scroll(by: 1, in: emu.activeGrid)
        let original = TerminalFrame(emu, viewport: viewport)
        #expect(original.firstRow == 1)
        let selection = TerminalSelection(anchor: .init(row: 1, col: 0), active: .init(row: 2, col: 0))
        emu.feed("\r\nf\r\ng\r\nh")
        let rolled = TerminalFrame(emu, viewport: viewport)
        #expect(rolled.firstRow == 1)
        #expect(rolled.lines.map { $0.renderedText() } == ["b", "c", "d"])
        #expect(emu.activeGrid.text(in: selection.shiftingRows(by: -emu.activeGrid.firstRowID)) == "b\nc")
        emu.feed("\r\ni")
        #expect(TerminalFrame(emu, viewport: viewport).firstRow == 2)
        #expect(original.lines.map { $0.renderedText() } == ["b", "c", "d"])
        viewport.followOutput()
        #expect(TerminalFrame(emu, viewport: viewport).lines.last?.renderedText() == "i")
    }

    @Test func blinkRequiresVisibleCursorAndClearResetsScrollAnchor() {
        let emu = TerminalEmulator(rows: 2, cols: 8)
        var viewport = TerminalViewport()
        func frame() -> TerminalFrame { TerminalFrame(emu, viewport: viewport) }
        emu.feed("a\r\nb\r\nc")
        #expect(frame().blinksInViewport)
        emu.feed("\u{1b}[?25l")
        #expect(!frame().blinksInViewport)
        emu.feed("\u{1b}[?25h\u{1b}[2 q")
        #expect(!frame().blinksInViewport)
        emu.feed("\u{1b}[1 q")
        #expect(frame().blinksInViewport)
        viewport.scroll(by: 1, in: emu.activeGrid)
        #expect(!frame().blinksInViewport)
        emu.clearScrollbackAndScreen()
        emu.feed("d\r\ne\r\nf")
        #expect(frame().lines.map { $0.renderedText() } == ["e", "f"])
        #expect(frame().blinksInViewport)
    }

    @Test func splitHighlightUsesSingleIndexEvenWhenFirstRowIsOffscreen() {
        let emu = TerminalEmulator(rows: 2, cols: 4)
        emu.feed("abcDEMOfg")
        let matches = emu.activeGrid.search("cDEMO")
        #expect(matches.count == 1)
        let visible = TerminalFrame(emu, viewport: TerminalViewport()).highlights(matches)
        #expect(visible[0] == nil)
        #expect(visible[1] == [.init(index: 0, columns: 0..<3)])
        var up = TerminalViewport()
        up.scroll(by: 1, in: emu.activeGrid)
        let scrolled = TerminalFrame(emu, viewport: up).highlights(matches)
        #expect(scrolled[0] == [.init(index: 0, columns: 2..<4)])
        #expect(scrolled[1] == visible[1])
    }

    @Test func wheelDetentsAndTrackpadMotionAreDifferentUnits() {
        var wheel = TerminalWheel()
        #expect(wheel.consume(delta: 1, precise: false, lineHeight: 16, mode: .arrows) == 1)
        #expect(wheel.consume(delta: -1, precise: false, lineHeight: 16, mode: .arrows) == -1)
        #expect(wheel.consume(delta: 10, precise: true, lineHeight: 16, mode: .mouse) == 0)
        #expect(wheel.consume(delta: 6, precise: true, lineHeight: 16, mode: .mouse) == 1)
        #expect(wheel.consume(delta: -38, precise: true, lineHeight: 16, mode: .mouse) == -2)
        #expect(wheel.consume(delta: -10, precise: true, lineHeight: 16, mode: .history) == 0)
        #expect(wheel.consume(delta: -10, precise: true, lineHeight: 16, mode: .history, began: true) == 0)
        #expect(wheel.consume(delta: -6, precise: true, lineHeight: 16, mode: .history) == -1)
    }

    @Test func mouseCaptureAndCoalescingSendOnlyRealGestures() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let session = TerminalSession(info: .with { $0.terminalID = "trm_tui"; $0.running = true })
        session.attach(client: client)
        defer { session.detach(); client.close(); peer.close() }
        session.withEmulator { $0.feed("\u{1b}[?1003;1006h") }
        var pointer = TerminalPointer()
        for _ in 0..<30 { pointer.hover(col: 4, row: 2, modifiers: [], session: session) }
        let localSelection = pointer.press(button: 0, col: 4, row: 2, modifiers: .option, session: session)
        #expect(!localSelection)
        pointer.release(button: 0, col: 4, row: 2, modifiers: [], session: session)
        let right = pointer.press(button: 2, col: 4, row: 2, modifiers: [], session: session)
        #expect(right)
        for _ in 0..<30 { _ = pointer.drag(button: 2, col: 7, row: 2, modifiers: [], session: session) }
        pointer.release(button: 2, col: 7, row: 2, modifiers: .option, session: session)
        let middle = pointer.press(button: 1, col: 4, row: 2, modifiers: [], session: session)
        #expect(middle)
        pointer.release(button: 1, col: 4, row: 2, modifiers: [], session: session)
        session.sendMouse(button: 64, col: 4, row: 2, pressed: true, repeatCount: 2)
        session.withEmulator { $0.feed("\u{1b}[?9h") }
        session.sendMouse(button: 0, col: 4, row: 2, pressed: false)
        session.sendText("done")
        var received: [String] = []
        for try await frame in peer.inbound {
            guard case let .streamItem(item) = frame.kind else { continue }
            let input = try VPTerminalInput(serializedBytes: item.payload)
            let value = String(decoding: input.data, as: UTF8.self)
            if value == "done" { break }
            received.append(value)
        }
        #expect(received == [
            "\u{1b}[<35;5;3M", "\u{1b}[<2;5;3M", "\u{1b}[<34;8;3M", "\u{1b}[<10;8;3m",
            "\u{1b}[<1;5;3M", "\u{1b}[<1;5;3m", "\u{1b}[<64;5;3M\u{1b}[<64;5;3M"
        ])
    }

    @MainActor @Test func findCancelsOldQueriesAndPreservesUserAnchor() async throws {
        let session = TerminalSession(info: .with { $0.terminalID = "trm_find"; $0.rows = 3; $0.cols = 8 })
        session.withEmulator { $0.feed("one\r\ntwo\r\none") }
        let find = TerminalFindModel()
        find.update(session: session, query: "two")
        find.update(session: session, query: "one")
        let deadline = ContinuousClock.now + .seconds(2)
        while find.isSearching, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(find.matches.map(\.row) == [0, 2])
        #expect(find.currentIndex == 1)
        find.step(-1)
        #expect(find.currentIndex == 0)
        let token = find.scrollToken
        session.withEmulator { $0.feed("\r\none") }
        find.update(session: session, query: "one")
        while find.matches.count < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(find.matches.count == 3)
        #expect(find.currentIndex == 0)
        #expect(find.scrollToken == token)
        find.update(session: session, query: "two")
        find.reset()
        try await Task.sleep(for: .milliseconds(60))
        #expect(find.matches.isEmpty)
        #expect(find.currentIndex == -1)
    }
}
