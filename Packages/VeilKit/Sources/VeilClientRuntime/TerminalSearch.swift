import Foundation

extension TerminalGrid {
    /// Match logical lines without building a String and column map per row.
    /// Keep the most recent hits, ordered oldest to newest for the find bar.
    public func search(_ query: String, maxMatches: Int = 2000) -> [TerminalSearchMatch] {
        guard !query.isEmpty, maxMatches > 0, query.count <= totalLines * cols else { return [] }
        var matcher = TerminalTextMatcher(query)
        var matches: [TerminalSearchMatch] = []
        matches.reserveCapacity(min(64, maxMatches))
        var oldest = 0
        let skipFlags = TerminalCellFlags.wideContinuation.rawValue | TerminalCellFlags.wrapPadding.rawValue
        for row in 0..<totalLines {
            if row.isMultiple(of: 64), Task.isCancelled { return [] }
            let line = line(atAbsoluteRow: row)
            var end = line.cells.count
            if !line.isWrapped {
                while end > 0, line.cells[end - 1].codepoint == 0x20, !line.cells[end - 1].hasGrapheme {
                    end -= 1
                }
            }
            for col in 0..<end {
                let cell = line.cells[col]
                if cell.flags & skipFlags != 0 { continue }
                let offset = row * cols + col
                let start: Int?
                if cell.codepoint < 128, !cell.hasGrapheme {
                    let ascii = UInt8(cell.codepoint)
                    let lower = (65...90).contains(ascii) ? ascii + 32 : ascii
                    if matcher.canSkip(lower) { continue }
                    start = matcher.push(Character(Unicode.Scalar(lower)), at: offset)
                } else {
                    let grapheme = cell.hasGrapheme ? line.graphemes?[UInt32(col)] : nil
                    let glyph = grapheme ?? String(Unicode.Scalar(cell.codepoint) ?? " ")
                    guard let ch = glyph.lowercased().first else { continue }
                    start = matcher.push(ch, at: offset)
                }
                guard let start else { continue }
                let match = TerminalSearchMatch(
                    row: start / cols, col: start % cols, length: offset - start + (cell.isWide ? 2 : 1)
                )
                if matches.count < maxMatches {
                    matches.append(match)
                } else {
                    matches[oldest] = match
                    oldest = (oldest + 1) % maxMatches
                }
            }
            if !line.isWrapped { matcher.breakLine() }
        }
        if oldest == 0 { return matches }
        return Array(matches[oldest...] + matches[..<oldest])
    }
}

/// KMP over graphemes. The small ring maps a hit back to the start cell
/// even when a wide glyph or a soft wrap spans multiple physical columns.
private struct TerminalTextMatcher {
    let needle: [Character]
    let firstASCII: UInt8?
    let prefix: [Int]
    var positions: [Int]
    var next = 0
    var matched = 0

    init(_ text: String) {
        let chars = Array(text.lowercased())
        needle = chars
        firstASCII = chars[0].asciiValue
        positions = Array(repeating: 0, count: chars.count)
        var table = Array(repeating: 0, count: chars.count)
        var n = 0
        for i in 1..<chars.count {
            while n > 0 && chars[n] != chars[i] { n = table[n - 1] }
            if chars[n] == chars[i] { n += 1 }
            table[i] = n
        }
        prefix = table
    }

    func canSkip(_ ascii: UInt8) -> Bool { matched == 0 && firstASCII != ascii }

    mutating func breakLine() { matched = 0 }

    mutating func push(_ ch: Character, at offset: Int) -> Int? {
        while matched > 0 && needle[matched] != ch { matched = prefix[matched - 1] }
        guard needle[matched] == ch else { return nil }
        positions[next] = offset
        next = next + 1 == positions.count ? 0 : next + 1
        matched += 1
        guard matched == needle.count else { return nil }
        matched = 0
        return positions[next]
    }
}
