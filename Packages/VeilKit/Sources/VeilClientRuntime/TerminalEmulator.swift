import Foundation

/// High-speed VT500 / xterm-256color / TrueColor terminal emulator.
/// Supports deferred wrap, alternate screen, DECSTBM scroll regions,
/// streaming UTF-8, CJK wide glyphs, combining/ZWJ graphemes (I18N-07),
/// SGR (`;` and `:`), mouse reporting, bracketed paste, and OSC 0/2/7/8/10/11/133.
public final class TerminalEmulator {
    private enum ParserState {
        case ground
        case escape
        case escapeIntermediate
        case csiEntry
        case csiParam
        case csiIntermediate
        case csiIgnore
        case oscString
        case oscEscape
        case dcsIgnore
        case dcsEscape
    }

    struct SavedCursor {
        var row: Int = 0
        var col: Int = 0
        var fg: UInt32 = TerminalColor.defaultFG
        var bg: UInt32 = TerminalColor.defaultBG
        var flags: UInt32 = 0
        var originMode: Bool = false
        var autoWrap: Bool = true
    }

    public private(set) var rows: Int
    public private(set) var cols: Int

    public var primaryGrid: TerminalGrid
    public var alternateGrid: TerminalGrid
    public var usingAlternateScreen = false

    public var activeGrid: TerminalGrid {
        usingAlternateScreen ? alternateGrid : primaryGrid
    }

    // Cursor & margins
    public internal(set) var cursorRow: Int = 0
    public internal(set) var cursorCol: Int = 0
    public internal(set) var cursorVisible: Bool = true
    public internal(set) var cursorStyle: TerminalCursorStyle = .blockBlinking
    var pendingWrap: Bool = false
    var scrollTop: Int = 0
    var scrollBottom: Int

    // Active SGR attributes & hyperlink
    var currentFG: UInt32 = TerminalColor.defaultFG
    var currentBG: UInt32 = TerminalColor.defaultBG
    var currentFlags: UInt32 = 0
    var currentHyperlink: String?

    // Modes
    public internal(set) var applicationCursorKeys = false // DECCKM (?1)
    public internal(set) var applicationKeypad = false     // DECNKM (= / >)
    public internal(set) var autoWrap = true               // DECAWM (?7)
    public internal(set) var originMode = false            // DECOM (?6)
    public internal(set) var bracketedPaste = false        // ?2004
    public internal(set) var focusReporting = false        // ?1004
    public internal(set) var mouseMode: TerminalMouseMode = .none
    public internal(set) var sgrMouseMode = false          // ?1006
    public internal(set) var synchronizedOutput = false    // ?2026
    public internal(set) var synchronizedSince: ContinuousClock.Instant?

    // Metadata & callbacks
    public internal(set) var title: String = ""
    public internal(set) var currentDirectory: String = ""
    public internal(set) var bellCount: UInt64 = 0
    public internal(set) var promptRows: [Int] = []
    public var palette: TerminalPalette
    public var onResponse: ((Data) -> Void)?

    // Parser scratch buffers (reused across feeds; zero per-byte allocation)
    private var parserState: ParserState = .ground
    var intermediates: [UInt8] = []
    var csiRaw: [UInt8] = []
    var csiParams: [Int] = []
    var oscBuffer: [UInt8] = []
    var tabStops: [Bool]
    var primarySaved = SavedCursor()
    var alternateSaved = SavedCursor()

    // Streaming UTF-8 & grapheme cluster state
    private var utf8b0: UInt8 = 0
    private var utf8b1: UInt8 = 0
    private var utf8b2: UInt8 = 0
    private var utf8Len: Int = 0
    private var utf8Expected: Int = 0
    var lastScalar: Unicode.Scalar = Unicode.Scalar(0x20)!
    private var lastWriteRow: Int = -1
    private var lastWriteCol: Int = -1
    private var zwjPending: Bool = false

    public init(rows: Int = 30, cols: Int = 100, maxScrollback: Int = 10_000, palette: TerminalPalette = .dark) {
        let r = max(1, rows)
        let c = max(2, cols)
        self.rows = r
        self.cols = c
        self.scrollBottom = r - 1
        self.palette = palette
        self.primaryGrid = TerminalGrid(rows: r, cols: c, maxScrollback: maxScrollback)
        self.alternateGrid = TerminalGrid(rows: r, cols: c, maxScrollback: 0)
        self.tabStops = (0..<c).map { $0 > 0 && $0 % 8 == 0 }
        self.intermediates.reserveCapacity(8)
        self.csiRaw.reserveCapacity(64)
        self.csiParams.reserveCapacity(16)
        self.oscBuffer.reserveCapacity(256)
    }

    public func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            feedBytes(UnsafeBufferPointer(start: ptr, count: raw.count))
        }
    }

    public func feed(_ string: String) {
        feed(Data(string.utf8))
    }

    public func feedBytes(_ buffer: UnsafeBufferPointer<UInt8>) {
        let count = buffer.count
        var i = 0
        while i < count {
            if parserState == .ground && utf8Expected == 0 && !zwjPending {
                let b = buffer[i]
                if (b >= 0x20 && b <= 0x7E) || (b >= 0xC2 && b <= 0xF4) {
                    let next = processPrintableFastPath(buffer, start: i)
                    if next > i {
                        i = next
                        continue
                    }
                }
            }
            consumeByte(buffer[i])
            i += 1
        }
    }

    public func resize(rows newRows: Int, cols newCols: Int) {
        let r = max(1, newRows)
        let c = max(2, newCols)
        guard r != rows || c != cols else { return }

        var pRow = usingAlternateScreen ? primarySaved.row : cursorRow
        var pCol = usingAlternateScreen ? primarySaved.col : cursorCol
        primaryGrid.resize(newRows: r, newCols: c, cursorRow: &pRow, cursorCol: &pCol, blank: blankCell())

        var aRow = usingAlternateScreen ? cursorRow : alternateSaved.row
        var aCol = usingAlternateScreen ? cursorCol : alternateSaved.col
        alternateGrid.resize(newRows: r, newCols: c, cursorRow: &aRow, cursorCol: &aCol, blank: blankCell())

        rows = r
        cols = c
        scrollTop = 0
        scrollBottom = r - 1
        pendingWrap = false
        tabStops = (0..<c).map { $0 > 0 && $0 % 8 == 0 }

        if usingAlternateScreen {
            cursorRow = aRow
            cursorCol = aCol
            primarySaved.row = pRow
            primarySaved.col = pCol
        } else {
            cursorRow = pRow
            cursorCol = pCol
            alternateSaved.row = aRow
            alternateSaved.col = aCol
        }
    }

    public func clearScrollbackAndScreen() {
        if usingAlternateScreen {
            alternateGrid.clearAll(blank: blankCell())
        } else {
            primaryGrid.clearAll(blank: blankCell())
            promptRows.removeAll(keepingCapacity: true)
        }
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
    }

    /// Returns an OSC 8 hyperlink or plain URL overlapping `point` (for Cmd+Click).
    public func extractURL(at point: TerminalPoint) -> String? {
        let grid = activeGrid
        guard (0..<grid.totalLines).contains(point.row), (0..<cols).contains(point.col) else { return nil }
        let line = grid.line(atAbsoluteRow: point.row)
        if line.cells[point.col].hasHyperlink, let link = line.hyperlinks?[UInt32(point.col)] {
            return link
        }
        let text = line.renderedText(trimTrailingSpaces: true)
        guard !text.isEmpty else { return nil }
        // Map cell col to character index in renderedText.
        var cellIdx = 0
        var targetCharOffset = -1
        for (charOffset, _) in text.enumerated() {
            while cellIdx < cols && line.cells[cellIdx].isWideContinuation { cellIdx += 1 }
            if cellIdx == point.col || (cellIdx < cols && line.cells[cellIdx].isWide && cellIdx + 1 == point.col) {
                targetCharOffset = charOffset
                break
            }
            cellIdx += (cellIdx < cols && line.cells[cellIdx].isWide) ? 2 : 1
        }
        guard targetCharOffset >= 0 else { return nil }

        for scheme in ["https://", "http://", "file://"] {
            var searchStart = text.startIndex
            while let range = text.range(of: scheme, range: searchStart..<text.endIndex) {
                var end = range.upperBound
                while end < text.endIndex {
                    let ch = text[end]
                    if ch.isWhitespace || ch == "\"" || ch == "'" || ch == "`" || ch == "<" || ch == ">" {
                        break
                    }
                    end = text.index(after: end)
                }
                while end > range.upperBound && ".,;:!?)".contains(text[text.index(before: end)]) {
                    end = text.index(before: end)
                }
                let startOff = text.distance(from: text.startIndex, to: range.lowerBound)
                let endOff = text.distance(from: text.startIndex, to: end)
                if targetCharOffset >= startOff && targetCharOffset < endOff {
                    return String(text[range.lowerBound..<end])
                }
                searchStart = end
            }
        }
        return nil
    }

    // MARK: Printable ASCII & UTF-8 Fast Path

    private func processPrintableFastPath(_ buffer: UnsafeBufferPointer<UInt8>, start: Int) -> Int {
        var i = start
        let count = buffer.count
        let fg = currentFG
        let bg = currentBG
        let flags = currentFlags
        let link = currentHyperlink
        let cols = self.cols

        while i < count {
            let b = buffer[i]
            if b < 0x20 || b == 0x7F || (b >= 0x80 && (b < 0xC2 || b > 0xF4)) { break }
            if pendingWrap {
                // A multi-byte scalar may extend the last grapheme. Decode it
                // (including across feeds) before deciding whether to wrap.
                if b >= 0x80 { break }
                if autoWrap {
                    wrapCurrentLine()
                } else {
                    cursorCol = cols - 1
                    pendingWrap = false
                }
            }
            let row = cursorRow
            let colStart = cursorCol
            var abortedBeforeWrite = false
            let consumed = mutateActiveLine(row) { line -> Int in
                var c = colStart
                var idx = i
                var lastCodepoint: UInt32 = 0x20
                var lastCol = colStart
                let hasGraphemes = line.graphemes != nil
                let hasHyperlinks = line.hyperlinks != nil || link != nil
                line.cells.withUnsafeMutableBufferPointer { cells in
                    while idx < count {
                        let byte = buffer[idx]
                        if byte >= 0x20 && byte <= 0x7E {
                            let existingFlags = cells[c].flags
                            if existingFlags != 0 {
                                if (existingFlags & TerminalCellFlags.wide.rawValue) != 0 && c + 1 < cols {
                                    cells[c + 1] = TerminalCell.blank
                                } else if (existingFlags & TerminalCellFlags.wideContinuation.rawValue) != 0 && c > 0 {
                                    cells[c - 1].codepoint = 0x20
                                    cells[c - 1].flags &= ~(TerminalCellFlags.wide.rawValue | TerminalCellFlags.hasGrapheme.rawValue)
                                }
                                if hasGraphemes && (existingFlags & TerminalCellFlags.hasGrapheme.rawValue) != 0 {
                                    line.graphemes?[UInt32(c)] = nil
                                }
                            }
                            var cellFlags = flags
                            if hasHyperlinks {
                                if let link {
                                    cellFlags |= TerminalCellFlags.hasHyperlink.rawValue
                                    if line.hyperlinks == nil { line.hyperlinks = [:] }
                                    line.hyperlinks?[UInt32(c)] = link
                                } else if (existingFlags & TerminalCellFlags.hasHyperlink.rawValue) != 0 {
                                    line.hyperlinks?[UInt32(c)] = nil
                                }
                            }
                            cells[c] = TerminalCell(codepoint: UInt32(byte), fg: fg, bg: bg, flags: cellFlags)
                            lastCodepoint = UInt32(byte)
                            lastCol = c
                            idx += 1
                            if c + 1 < cols {
                                c += 1
                            } else {
                                pendingWrap = true
                                break
                            }
                        } else if byte >= 0xC2 && byte <= 0xF4 {
                            // Decode complete valid UTF-8 sequence in-place; bail to state machine on split/invalid/combining.
                            let seqLen: Int
                            let cp: UInt32
                            if byte <= 0xDF {
                                guard idx + 1 < count else { break }
                                let b1 = buffer[idx + 1]
                                guard (b1 & 0xC0) == 0x80 else { break }
                                seqLen = 2
                                cp = (UInt32(byte & 0x1F) << 6) | UInt32(b1 & 0x3F)
                            } else if byte <= 0xEF {
                                guard idx + 2 < count else { break }
                                let b1 = buffer[idx + 1]
                                let b2 = buffer[idx + 2]
                                guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 else { break }
                                seqLen = 3
                                cp = (UInt32(byte & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
                            } else {
                                guard idx + 3 < count else { break }
                                let b1 = buffer[idx + 1]
                                let b2 = buffer[idx + 2]
                                let b3 = buffer[idx + 3]
                                guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 else { break }
                                seqLen = 4
                                cp = (UInt32(byte & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12) | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)
                            }
                            guard let scalar = Unicode.Scalar(cp) else { break }
                            let width = UnicodeWidth.cellWidth(of: scalar)
                            // Defer combining/ZWJ scalars or column-end wide wrap to putScalar.
                            if width == 0 || (width == 2 && c == cols - 1) { break }

                            let existingFlags = cells[c].flags
                            if existingFlags != 0 {
                                if (existingFlags & TerminalCellFlags.wide.rawValue) != 0 && c + 1 < cols {
                                    cells[c + 1] = TerminalCell.blank
                                } else if (existingFlags & TerminalCellFlags.wideContinuation.rawValue) != 0 && c > 0 {
                                    cells[c - 1].codepoint = 0x20
                                    cells[c - 1].flags &= ~(TerminalCellFlags.wide.rawValue | TerminalCellFlags.hasGrapheme.rawValue)
                                }
                                if hasGraphemes && (existingFlags & TerminalCellFlags.hasGrapheme.rawValue) != 0 {
                                    line.graphemes?[UInt32(c)] = nil
                                }
                            }
                            var cellFlags = flags
                            if width == 2 && c + 1 < cols {
                                cellFlags |= TerminalCellFlags.wide.rawValue
                            }
                            if hasHyperlinks {
                                if let link {
                                    cellFlags |= TerminalCellFlags.hasHyperlink.rawValue
                                    if line.hyperlinks == nil { line.hyperlinks = [:] }
                                    line.hyperlinks?[UInt32(c)] = link
                                } else if (existingFlags & TerminalCellFlags.hasHyperlink.rawValue) != 0 {
                                    line.hyperlinks?[UInt32(c)] = nil
                                }
                            }
                            cells[c] = TerminalCell(codepoint: cp, fg: fg, bg: bg, flags: cellFlags)

                            if width == 2 && c + 1 < cols {
                                var contFlags = flags | TerminalCellFlags.wideContinuation.rawValue
                                if hasHyperlinks {
                                    if let link {
                                        contFlags |= TerminalCellFlags.hasHyperlink.rawValue
                                        line.hyperlinks?[UInt32(c + 1)] = link
                                    } else {
                                        line.hyperlinks?[UInt32(c + 1)] = nil
                                    }
                                }
                                if hasGraphemes {
                                    line.graphemes?[UInt32(c + 1)] = nil
                                }
                                cells[c + 1] = TerminalCell(codepoint: 0, fg: fg, bg: bg, flags: contFlags)
                            }
                            lastCodepoint = cp
                            lastCol = c
                            idx += seqLen
                            let step = (width == 2 && c + 1 < cols) ? 2 : 1
                            if c + step < cols {
                                c += step
                            } else {
                                pendingWrap = true
                                break
                            }
                        } else {
                            break
                        }
                    }
                }
                let wrote = idx - i
                if wrote > 0 {
                    cursorCol = pendingWrap ? (cols - 1) : c
                    lastWriteRow = row
                    lastWriteCol = lastCol
                    if let s = Unicode.Scalar(lastCodepoint) { lastScalar = s }
                } else {
                    abortedBeforeWrite = true
                }
                return wrote
            }
            if abortedBeforeWrite || consumed == 0 {
                break
            }
            i += consumed
            if i < count && pendingWrap {
                let nb = buffer[i]
                if (nb >= 0x20 && nb <= 0x7E) || (nb >= 0xC2 && nb <= 0xF4) {
                    continue
                }
            }
        }
        return i
    }

    // MARK: Byte State Machine

    private func consumeByte(_ byte: UInt8) {
        // C0 controls execute immediately in most states (except OSC/DCS string bodies).
        if parserState != .oscString && parserState != .oscEscape && parserState != .dcsIgnore && parserState != .dcsEscape {
            if byte == 0x1B {
                utf8Expected = 0
                utf8Len = 0
                intermediates.removeAll(keepingCapacity: true)
                parserState = .escape
                return
            }
            if byte == 0x18 || byte == 0x1A { // CAN / SUB
                utf8Expected = 0
                utf8Len = 0
                parserState = .ground
                return
            }
        }

        switch parserState {
        case .ground:
            if utf8Expected > 0 || byte >= 0x80 {
                consumeUTF8(byte)
                return
            }
            if byte < 0x20 {
                executeC0(byte)
            } else if byte == 0x7F {
                break // DEL ignored
            } else {
                putScalar(Unicode.Scalar(byte))
            }

        case .escape:
            if byte < 0x20 {
                executeC0(byte)
            } else if byte == UInt8(ascii: "[") {
                csiRaw.removeAll(keepingCapacity: true)
                intermediates.removeAll(keepingCapacity: true)
                parserState = .csiEntry
            } else if byte == UInt8(ascii: "]") {
                oscBuffer.removeAll(keepingCapacity: true)
                parserState = .oscString
            } else if byte == UInt8(ascii: "P") || byte == UInt8(ascii: "X") || byte == UInt8(ascii: "^") || byte == UInt8(ascii: "_") {
                parserState = .dcsIgnore
            } else if (0x20...0x2F).contains(byte) {
                if intermediates.count < 4 { intermediates.append(byte) }
                parserState = .escapeIntermediate
            } else if (0x30...0x7E).contains(byte) {
                dispatchEscape(byte)
                parserState = .ground
            } else {
                parserState = .ground
            }

        case .escapeIntermediate:
            if byte < 0x20 {
                executeC0(byte)
            } else if (0x20...0x2F).contains(byte) {
                if intermediates.count < 4 { intermediates.append(byte) }
            } else if (0x30...0x7E).contains(byte) {
                dispatchEscape(byte)
                parserState = .ground
            } else {
                parserState = .ground
            }

        case .csiEntry, .csiParam:
            if byte < 0x20 {
                executeC0(byte)
            } else if (0x30...0x3F).contains(byte) {
                if csiRaw.count < 256 {
                    csiRaw.append(byte)
                    parserState = .csiParam
                } else {
                    parserState = .csiIgnore
                }
            } else if (0x20...0x2F).contains(byte) {
                if intermediates.count < 4 { intermediates.append(byte) }
                parserState = .csiIntermediate
            } else if (0x40...0x7E).contains(byte) {
                dispatchCSI(final: byte)
                parserState = .ground
            }

        case .csiIntermediate:
            if byte < 0x20 {
                executeC0(byte)
            } else if (0x20...0x2F).contains(byte) {
                if intermediates.count < 4 { intermediates.append(byte) }
            } else if (0x40...0x7E).contains(byte) {
                dispatchCSI(final: byte)
                parserState = .ground
            } else {
                parserState = .csiIgnore
            }

        case .csiIgnore:
            if byte < 0x20 {
                executeC0(byte)
            } else if (0x40...0x7E).contains(byte) {
                parserState = .ground
            }

        case .oscString:
            if byte == 0x07 {
                dispatchOSC()
                parserState = .ground
            } else if byte == 0x1B {
                parserState = .oscEscape
            } else if oscBuffer.count < 16_384 {
                oscBuffer.append(byte)
            }

        case .oscEscape:
            if byte == UInt8(ascii: "\\") {
                dispatchOSC()
                parserState = .ground
            } else if byte == 0x07 {
                dispatchOSC()
                parserState = .ground
            } else {
                parserState = .ground
                consumeByte(byte)
            }

        case .dcsIgnore:
            if byte == 0x1B { parserState = .dcsEscape }
            else if byte == 0x9C { parserState = .ground }

        case .dcsEscape:
            if byte == UInt8(ascii: "\\") { parserState = .ground }
            else { parserState = .dcsIgnore }
        }
    }

    private func consumeUTF8(_ byte: UInt8) {
        if utf8Expected == 0 {
            if byte < 0x80 {
                putScalar(Unicode.Scalar(byte))
                return
            } else if byte >= 0xC2 && byte <= 0xDF {
                utf8Expected = 2
                utf8b0 = byte
                utf8Len = 1
            } else if byte >= 0xE0 && byte <= 0xEF {
                utf8Expected = 3
                utf8b0 = byte
                utf8Len = 1
            } else if byte >= 0xF0 && byte <= 0xF4 {
                utf8Expected = 4
                utf8b0 = byte
                utf8Len = 1
            } else {
                putScalar(Unicode.Scalar(0xFFFD)!)
            }
            return
        }

        if (byte & 0xC0) != 0x80 {
            utf8Expected = 0
            utf8Len = 0
            putScalar(Unicode.Scalar(0xFFFD)!)
            consumeByte(byte)
            return
        }

        if utf8Len == 1 {
            utf8b1 = byte
        } else if utf8Len == 2 {
            utf8b2 = byte
        }
        utf8Len += 1
        if utf8Len == utf8Expected {
            let codepoint: UInt32
            switch utf8Expected {
            case 2:
                codepoint = (UInt32(utf8b0 & 0x1F) << 6) | UInt32(utf8b1 & 0x3F)
            case 3:
                codepoint = (UInt32(utf8b0 & 0x0F) << 12)
                    | (UInt32(utf8b1 & 0x3F) << 6)
                    | UInt32(byte & 0x3F)
            default:
                codepoint = (UInt32(utf8b0 & 0x07) << 18)
                    | (UInt32(utf8b1 & 0x3F) << 12)
                    | (UInt32(utf8b2 & 0x3F) << 6)
                    | UInt32(byte & 0x3F)
            }
            utf8Expected = 0
            utf8Len = 0
            if let scalar = Unicode.Scalar(codepoint) {
                putScalar(scalar)
            } else {
                putScalar(Unicode.Scalar(0xFFFD)!)
            }
        }
    }

    func putScalar(_ scalar: Unicode.Scalar) {
        let width = UnicodeWidth.cellWidth(of: scalar)
        if width == 0 {
            attachCombiningScalar(scalar)
            if scalar.value == 0x200D { zwjPending = true }
            return
        }
        if zwjPending {
            zwjPending = false
            attachCombiningScalar(scalar)
            return
        }

        if pendingWrap {
            if autoWrap {
                wrapCurrentLine()
            } else {
                cursorCol = cols - 1
                pendingWrap = false
            }
        } else if width == 2 && cursorCol == cols - 1 && autoWrap {
            // This gap occupies screen space but isn't a space in copied or searched text.
            mutateActiveLine(cursorRow) { line in
                let last = cols - 1
                line.cells[last] = blankCell()
                line.cells[last].flags |= TerminalCellFlags.wrapPadding.rawValue
                line.graphemes?[UInt32(last)] = nil
                line.hyperlinks?[UInt32(last)] = nil
            }
            wrapCurrentLine()
        }

        let row = cursorRow
        let col = cursorCol
        let fg = currentFG
        let bg = currentBG
        let flags = currentFlags
        let link = currentHyperlink

        mutateActiveLine(row) { line in
            // Clean up any wide glyph we're overwriting.
            if line.cells[col].isWide && col + 1 < cols {
                line.cells[col + 1] = blankCell()
            } else if line.cells[col].isWideContinuation && col > 0 {
                line.cells[col - 1].codepoint = 0x20
                line.cells[col - 1].flags &= ~(TerminalCellFlags.wide.rawValue | TerminalCellFlags.hasGrapheme.rawValue)
            }
            line.graphemes?[UInt32(col)] = nil

            var cellFlags = flags
            if width == 2 && col + 1 < cols {
                cellFlags |= TerminalCellFlags.wide.rawValue
            }
            if let link {
                cellFlags |= TerminalCellFlags.hasHyperlink.rawValue
                if line.hyperlinks == nil { line.hyperlinks = [:] }
                line.hyperlinks?[UInt32(col)] = link
            } else if line.cells[col].hasHyperlink {
                line.hyperlinks?[UInt32(col)] = nil
            }

            line.cells[col] = TerminalCell(codepoint: scalar.value, fg: fg, bg: bg, flags: cellFlags)

            if width == 2 && col + 1 < cols {
                var contFlags = flags | TerminalCellFlags.wideContinuation.rawValue
                if link != nil {
                    contFlags |= TerminalCellFlags.hasHyperlink.rawValue
                    line.hyperlinks?[UInt32(col + 1)] = link
                } else {
                    line.hyperlinks?[UInt32(col + 1)] = nil
                }
                line.graphemes?[UInt32(col + 1)] = nil
                line.cells[col + 1] = TerminalCell(codepoint: 0, fg: fg, bg: bg, flags: contFlags)
            }
        }

        lastScalar = scalar
        lastWriteRow = row
        lastWriteCol = col

        let step = (width == 2 && col + 1 < cols) ? 2 : 1
        if col + step < cols {
            cursorCol = col + step
            pendingWrap = false
        } else {
            cursorCol = cols - 1
            pendingWrap = true
        }
    }

    private func attachCombiningScalar(_ scalar: Unicode.Scalar) {
        guard lastWriteRow >= 0 && lastWriteRow < rows && lastWriteCol >= 0 && lastWriteCol < cols else { return }
        let r = lastWriteRow
        let c = lastWriteCol
        mutateActiveLine(r) { line in
            let existing = line.graphemes?[UInt32(c)] ?? String(Unicode.Scalar(line.cells[c].codepoint) ?? " ")
            if existing.unicodeScalars.count < 16 {
                if line.graphemes == nil { line.graphemes = [:] }
                line.graphemes?[UInt32(c)] = existing + String(scalar)
                line.cells[c].flags |= TerminalCellFlags.hasGrapheme.rawValue
            }
        }
    }

    private func wrapCurrentLine() {
        mutateActiveLine(cursorRow) { $0.isWrapped = true }
        pendingWrap = false
        cursorCol = 0
        lineFeed()
    }
}
