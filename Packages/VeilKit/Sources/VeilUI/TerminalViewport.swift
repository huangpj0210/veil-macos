import Foundation
import VeilClientRuntime

/// A nil anchor follows live output. Otherwise keep the same top line even
/// when new output fills the ring and evicts old scrollback (WS-06).
struct TerminalViewport {
    private var topRowID: Int?

    func firstRow(in grid: TerminalGrid) -> Int {
        guard let topRowID, topRowID >= grid.historyStartID else { return grid.scrollbackCount }
        return min(grid.scrollbackCount, max(0, topRowID - grid.firstRowID))
    }

    mutating func scroll(by lines: Int, in grid: TerminalGrid) {
        scroll(to: firstRow(in: grid) - lines, in: grid)
    }

    mutating func scroll(to row: Int, in grid: TerminalGrid) {
        topRowID = row < grid.scrollbackCount ? grid.firstRowID + max(0, row) : nil
    }

    mutating func followOutput() { topRowID = nil }
}

extension TerminalSelection {
    func shiftingRows(by delta: Int) -> Self {
        var shifted = self
        shifted.anchor.row += delta
        shifted.active.row += delta
        return shifted
    }
}

/// Copy only visible row headers while holding the session lock. Their cell
/// arrays are copy-on-write. Glyph rasterization and Metal work never hold up
/// the PTY reader and a frame never retains the entire scrollback ring.
struct TerminalFrame {
    let palette: TerminalPalette
    let lines: [TerminalLine]
    let firstRow: Int
    let cols: Int
    let cursorRow: Int
    let cursorCol: Int
    let cursorVisible: Bool
    let cursorStyle: TerminalCursorStyle

    var blinksInViewport: Bool {
        cursorVisible && cursorStyle.isBlinking && lines.indices.contains(cursorRow)
    }

    init(_ emulator: TerminalEmulator, viewport: TerminalViewport) {
        let grid = emulator.activeGrid
        let start = viewport.firstRow(in: grid)
        firstRow = grid.firstRowID + start
        cols = grid.cols
        lines = (start..<(start + grid.rows)).map { grid.line(atAbsoluteRow: $0) }
        palette = emulator.palette
        cursorRow = grid.absoluteRow(forScreenRow: emulator.cursorRow) - start
        cursorCol = emulator.cursorCol
        cursorVisible = emulator.cursorVisible
        cursorStyle = emulator.cursorStyle
    }

    struct Highlight: Equatable {
        let index: Int
        let columns: Range<Int>
    }

    /// Split a single logical hit into visible spans without duplicating its
    /// find-bar index. Hits come in reading order and never overlap.
    func highlights(_ matches: [TerminalSearchMatch]) -> [Int: [Highlight]] {
        var rows: [Int: [Highlight]] = [:]
        let end = firstRow + lines.count
        for (i, match) in matches.enumerated() {
            if match.row >= end { break }
            var row = max(firstRow, match.row)
            while row < end, let range = match.columns(on: row, width: cols) {
                rows[row, default: []].append(Highlight(index: i, columns: range))
                row += 1
            }
        }
        return rows
    }
}
