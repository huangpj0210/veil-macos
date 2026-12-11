import Foundation

/// A single line in the terminal grid. Side tables (`graphemes`, `hyperlinks`)
/// stay `nil` on ordinary text so ASCII lines incur zero auxiliary allocations.
public struct TerminalLine: Sendable {
    public var cells: [TerminalCell]
    public var isWrapped: Bool = false
    public var dirty: Bool = true
    public var generation: UInt64 = 0
    public var graphemes: [UInt32: String]?
    public var hyperlinks: [UInt32: String]?

    public init(cols: Int, blank: TerminalCell = .blank, generation: UInt64 = 0) {
        self.cells = Array(repeating: blank, count: max(1, cols))
        self.generation = generation
    }

    public mutating func reset(cols: Int, blank: TerminalCell = .blank, generation: UInt64) {
        if cells.count != cols {
            cells = Array(repeating: blank, count: max(1, cols))
        } else {
            cells.withUnsafeMutableBufferPointer { buf in
                buf.initialize(repeating: blank)
            }
        }
        isWrapped = false
        dirty = true
        self.generation = generation
        graphemes = nil
        hyperlinks = nil
    }

    public mutating func resize(cols: Int, blank: TerminalCell = .blank, generation: UInt64) {
        let target = max(1, cols)
        if cells.count < target {
            cells.append(contentsOf: repeatElement(blank, count: target - cells.count))
        } else if cells.count > target {
            cells.removeLast(cells.count - target)
            if var g = graphemes {
                g = g.filter { Int($0.key) < target }
                graphemes = g.isEmpty ? nil : g
            }
            if var h = hyperlinks {
                h = h.filter { Int($0.key) < target }
                hyperlinks = h.isEmpty ? nil : h
            }
        }
        dirty = true
        self.generation = generation
    }

    public func renderedText(trimTrailingSpaces: Bool = true) -> String {
        var end = cells.count
        if trimTrailingSpaces {
            while end > 0 {
                let cell = cells[end - 1]
                if cell.codepoint == 0x20 && !cell.hasGrapheme && !cell.isWideContinuation {
                    end -= 1
                } else {
                    break
                }
            }
        }
        guard end > 0 else { return "" }
        var out = String()
        out.reserveCapacity(end)
        for col in 0..<end {
            let cell = cells[col]
            if cell.isWideContinuation { continue }
            if cell.hasGrapheme, let str = graphemes?[UInt32(col)] {
                out.append(str)
            } else if let scalar = Unicode.Scalar(cell.codepoint) {
                out.append(Character(scalar))
            } else {
                out.append(" ")
            }
        }
        return out
    }
}

/// Circular scrollback + active screen buffer with O(1) line scrolling.
public struct TerminalGrid: Sendable {
    public private(set) var rows: Int
    public private(set) var cols: Int
    public let maxScrollback: Int

    private var lines: [TerminalLine]
    private var head: Int = 0
    /// Number of lines currently stored (scrollback + active rows). Always >= rows.
    public private(set) var totalLines: Int
    public private(set) var generation: UInt64 = 1

    public init(rows: Int, cols: Int, maxScrollback: Int = 10_000) {
        let initialRows = max(1, rows)
        let initialCols = max(2, cols)
        self.rows = initialRows
        self.cols = initialCols
        self.maxScrollback = max(0, maxScrollback)
        self.totalLines = initialRows
        let initialCap = initialRows + min(self.maxScrollback, 256)
        self.lines = (0..<initialCap).map { _ in TerminalLine(cols: initialCols, generation: 1) }
    }

    public var scrollbackCount: Int { max(0, totalLines - rows) }

    func storageIndex(forAbsoluteRow absRow: Int) -> Int {
        (head + absRow) % lines.count
    }

    @inlinable public func absoluteRow(forScreenRow screenRow: Int) -> Int {
        scrollbackCount + screenRow
    }

    public func line(atAbsoluteRow absRow: Int) -> TerminalLine {
        lines[storageIndex(forAbsoluteRow: absRow)]
    }

    public func line(atScreenRow screenRow: Int) -> TerminalLine {
        lines[storageIndex(forAbsoluteRow: scrollbackCount + screenRow)]
    }

    public mutating func withMutableScreenLine<T>(_ screenRow: Int, _ body: (inout TerminalLine) -> T) -> T {
        let gen = nextGeneration()
        let idx = storageIndex(forAbsoluteRow: scrollbackCount + screenRow)
        lines[idx].dirty = true
        lines[idx].generation = gen
        return body(&lines[idx])
    }

    @discardableResult
    public mutating func nextGeneration() -> UInt64 {
        generation &+= 1
        return generation
    }

    public mutating func clearAll(blank: TerminalCell = .blank) {
        let gen = nextGeneration()
        head = 0
        totalLines = rows
        for i in 0..<rows {
            lines[i].reset(cols: cols, blank: blank, generation: gen)
        }
    }

    public mutating func clearScrollback() {
        guard scrollbackCount > 0 else { return }
        head = (head + scrollbackCount) % lines.count
        totalLines = rows
        _ = nextGeneration()
    }

    public mutating func scrollUp(top: Int, bottom: Int, count: Int, blank: TerminalCell) {
        let regionRows = bottom - top + 1
        let shift = min(max(1, count), regionRows)
        let gen = nextGeneration()

        if top == 0 && bottom == rows - 1 && maxScrollback > 0 {
            // Fast full-screen scroll: push top lines into scrollback in O(shift).
            for _ in 0..<shift {
                if totalLines < rows + maxScrollback {
                    ensureCapacity(totalLines + 1)
                    let newTail = (head + totalLines) % lines.count
                    lines[newTail].reset(cols: cols, blank: blank, generation: gen)
                    totalLines += 1
                } else {
                    let newBottom = (head + totalLines) % lines.count
                    lines[newBottom].reset(cols: cols, blank: blank, generation: gen)
                    head = (head + 1) % lines.count
                }
            }
            return
        }

        // Scroll within a DECSTBM margin region (does not enter scrollback).
        if top <= bottom - shift {
            for r in top...(bottom - shift) {
                let dst = storageIndex(forAbsoluteRow: scrollbackCount + r)
                let src = storageIndex(forAbsoluteRow: scrollbackCount + r + shift)
                lines[dst] = lines[src]
                lines[dst].dirty = true
                lines[dst].generation = gen
            }
        }
        for r in (bottom - shift + 1)...bottom {
            let dst = storageIndex(forAbsoluteRow: scrollbackCount + r)
            lines[dst].reset(cols: cols, blank: blank, generation: gen)
        }
    }

    public mutating func scrollDown(top: Int, bottom: Int, count: Int, blank: TerminalCell) {
        let regionRows = bottom - top + 1
        let shift = min(max(1, count), regionRows)
        let gen = nextGeneration()
        for r in stride(from: bottom, through: top + shift, by: -1) {
            let dst = storageIndex(forAbsoluteRow: scrollbackCount + r)
            let src = storageIndex(forAbsoluteRow: scrollbackCount + r - shift)
            lines[dst] = lines[src]
            lines[dst].dirty = true
            lines[dst].generation = gen
        }
        for r in top..<(top + shift) {
            let dst = storageIndex(forAbsoluteRow: scrollbackCount + r)
            lines[dst].reset(cols: cols, blank: blank, generation: gen)
        }
    }

    public mutating func resize(newRows: Int, newCols: Int, cursorRow: inout Int, cursorCol: inout Int, blank: TerminalCell) {
        let targetRows = max(1, newRows)
        let targetCols = max(2, newCols)
        let gen = nextGeneration()

        if targetCols != cols {
            for idx in 0..<lines.count {
                lines[idx].resize(cols: targetCols, blank: blank, generation: gen)
            }
            cols = targetCols
        }

        if targetRows > rows {
            let extra = targetRows - rows
            // Pull from scrollback first if available so previous lines stay visible.
            let pull = min(extra, scrollbackCount)
            let append = extra - pull
            ensureCapacity(totalLines + append)
            for _ in 0..<append {
                let tail = (head + totalLines) % lines.count
                lines[tail].reset(cols: cols, blank: blank, generation: gen)
                totalLines += 1
            }
            cursorRow += pull
        } else if targetRows < rows {
            let shrink = rows - targetRows
            // Keep cursor inside viewport by pushing top lines into scrollback if needed.
            let pushToScrollback = max(0, min(shrink, cursorRow - (targetRows - 1)))
            let dropBottom = shrink - pushToScrollback
            totalLines -= dropBottom
            cursorRow -= pushToScrollback
        }

        rows = targetRows
        let maxTotal = rows + maxScrollback
        if totalLines > maxTotal {
            let excess = totalLines - maxTotal
            head = (head + excess) % lines.count
            totalLines = maxTotal
        }
        cursorRow = min(max(0, cursorRow), rows - 1)
        cursorCol = min(max(0, cursorCol), cols - 1)
    }

    public func text(in selection: TerminalSelection) -> String {
        guard !selection.isEmpty, totalLines > 0 else { return "" }
        let start = selection.start
        let end = selection.end
        let minRow = max(0, start.row)
        let maxRow = min(totalLines - 1, end.row)
        guard minRow <= maxRow else { return "" }

        var result = ""
        for absRow in minRow...maxRow {
            let line = line(atAbsoluteRow: absRow)
            let c0 = absRow == minRow ? max(0, min(cols, start.col)) : 0
            let c1 = absRow == maxRow ? max(0, min(cols, end.col + 1)) : cols
            if c0 < c1 {
                var sliceEnd = c1
                if absRow != maxRow || end.col >= cols - 1 {
                    // Trim trailing whitespace on full/end lines unless wrapped.
                    if !line.isWrapped {
                        while sliceEnd > c0 {
                            let cell = line.cells[sliceEnd - 1]
                            if cell.codepoint == 0x20 && !cell.hasGrapheme && !cell.isWideContinuation {
                                sliceEnd -= 1
                            } else {
                                break
                            }
                        }
                    }
                }
                for col in c0..<sliceEnd {
                    let cell = line.cells[col]
                    if cell.isWideContinuation { continue }
                    if cell.hasGrapheme, let g = line.graphemes?[UInt32(col)] {
                        result.append(g)
                    } else if let scalar = Unicode.Scalar(cell.codepoint) {
                        result.append(Character(scalar))
                    } else {
                        result.append(" ")
                    }
                }
            }
            if absRow < maxRow && !line.isWrapped {
                result.append("\n")
            }
        }
        return result
    }

    public func wordRange(at point: TerminalPoint) -> TerminalSelection? {
        guard (0..<totalLines).contains(point.row), (0..<cols).contains(point.col) else { return nil }
        let line = line(atAbsoluteRow: point.row)
        func isWordChar(_ col: Int) -> Bool {
            let c = line.cells[col]
            if c.isWideContinuation { return col > 0 ? isWordChar(col - 1) : false }
            if c.hasGrapheme { return true }
            guard let scalar = Unicode.Scalar(c.codepoint) else { return false }
            if scalar == "_" || scalar == "-" || scalar == "." || scalar == "/" { return true }
            return CharacterSet.alphanumerics.contains(scalar)
        }
        guard isWordChar(point.col) else {
            return TerminalSelection(anchor: point, active: point)
        }
        var left = point.col
        while left > 0 && isWordChar(left - 1) { left -= 1 }
        var right = point.col
        while right + 1 < cols && isWordChar(right + 1) { right += 1 }
        return TerminalSelection(
            anchor: TerminalPoint(row: point.row, col: left),
            active: TerminalPoint(row: point.row, col: right)
        )
    }

    public func search(_ query: String, maxMatches: Int = 2000) -> [TerminalSearchMatch] {
        guard !query.isEmpty, totalLines > 0 else { return [] }
        let needle = query.lowercased()
        var matches: [TerminalSearchMatch] = []
        matches.reserveCapacity(min(64, maxMatches))

        for absRow in 0..<totalLines {
            let line = line(atAbsoluteRow: absRow)
            // Build cell-to-character offset mapping only if line contains text.
            var text = ""
            var charToCol: [Int] = []
            text.reserveCapacity(cols)
            charToCol.reserveCapacity(cols)
            var lastNonSpace = 0
            for col in 0..<cols {
                let cell = line.cells[col]
                if cell.isWideContinuation { continue }
                if cell.codepoint != 0x20 || cell.hasGrapheme {
                    lastNonSpace = col + 1
                }
                if cell.hasGrapheme, let g = line.graphemes?[UInt32(col)] {
                    for ch in g.lowercased() {
                        text.append(ch)
                        charToCol.append(col)
                    }
                } else if let scalar = Unicode.Scalar(cell.codepoint) {
                    let lower = String(scalar).lowercased()
                    for ch in lower {
                        text.append(ch)
                        charToCol.append(col)
                    }
                }
            }
            guard lastNonSpace > 0 else { continue }
            var searchStart = text.startIndex
            while let range = text.range(of: needle, range: searchStart..<text.endIndex) {
                let startCharIdx = text.distance(from: text.startIndex, to: range.lowerBound)
                let endCharIdx = text.distance(from: text.startIndex, to: range.upperBound) - 1
                if startCharIdx < charToCol.count, endCharIdx >= startCharIdx, endCharIdx < charToCol.count {
                    let startCol = charToCol[startCharIdx]
                    let endCol = charToCol[endCharIdx]
                    let endCellWidth = line.cells[endCol].isWide ? 2 : 1
                    matches.append(TerminalSearchMatch(row: absRow, col: startCol, length: max(1, endCol - startCol + endCellWidth)))
                    if matches.count >= maxMatches { return matches }
                }
                searchStart = range.upperBound
            }
        }
        return matches
    }

    private mutating func ensureCapacity(_ needed: Int) {
        guard lines.count < needed else { return }
        let maxPossible = rows + maxScrollback
        var nextCap = max(lines.count * 2, needed)
        if nextCap > maxPossible { nextCap = max(needed, maxPossible) }
        var next = [TerminalLine]()
        next.reserveCapacity(nextCap)
        for offset in 0..<totalLines {
            next.append(lines[(head + offset) % lines.count])
        }
        while next.count < nextCap {
            next.append(TerminalLine(cols: cols, generation: generation))
        }
        lines = next
        head = 0
    }
}
