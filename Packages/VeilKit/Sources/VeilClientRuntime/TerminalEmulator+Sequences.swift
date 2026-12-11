import Foundation

extension TerminalEmulator {
    // MARK: C0 & Escape

    func executeC0(_ byte: UInt8) {
        switch byte {
        case 0x07: // BEL
            bellCount &+= 1
        case 0x08: // BS
            pendingWrap = false
            cursorCol = max(0, cursorCol - 1)
        case 0x09: // HT
            pendingWrap = false
            var next = cursorCol + 1
            while next < cols && !tabStops[next] { next += 1 }
            cursorCol = min(cols - 1, next)
        case 0x0A, 0x0B, 0x0C: // LF / VT / FF
            pendingWrap = false
            lineFeed()
        case 0x0D: // CR
            pendingWrap = false
            cursorCol = 0
        default:
            break
        }
    }

    func lineFeed() {
        if cursorRow == scrollBottom {
            scrollUpInRegion(count: 1)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        if cursorRow == scrollTop {
            scrollDownInRegion(count: 1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    func dispatchEscape(_ final: UInt8) {
        let inter = intermediates.first
        if inter == nil {
            switch final {
            case UInt8(ascii: "7"): saveCursor()
            case UInt8(ascii: "8"): restoreCursor()
            case UInt8(ascii: "D"): pendingWrap = false; lineFeed()
            case UInt8(ascii: "E"): pendingWrap = false; cursorCol = 0; lineFeed()
            case UInt8(ascii: "H"): if cursorCol < tabStops.count { tabStops[cursorCol] = true }
            case UInt8(ascii: "M"): pendingWrap = false; reverseIndex()
            case UInt8(ascii: "c"): fullReset()
            case UInt8(ascii: "="): applicationKeypad = true
            case UInt8(ascii: ">"): applicationKeypad = false
            default: break
            }
        } else if inter == UInt8(ascii: "#") && final == UInt8(ascii: "8") {
            let eCell = TerminalCell(codepoint: UInt32(UInt8(ascii: "E")), fg: currentFG, bg: currentBG, flags: currentFlags)
            let gen = activeGrid.generation
            for r in 0..<rows {
                mutateActiveLine(r) { $0.reset(cols: cols, blank: eCell, generation: gen) }
            }
        }
    }

    // MARK: CSI Dispatch

    func dispatchCSI(final: UInt8) {
        let firstByte = csiRaw.first
        let isPrivate = firstByte == UInt8(ascii: "?")
        let isGreater = firstByte == UInt8(ascii: ">")
        let startIdx = (isPrivate || isGreater || firstByte == UInt8(ascii: "=")) ? 1 : 0
        let inter = intermediates.first

        if isPrivate {
            parseParams(from: startIdx)
            switch final {
            case UInt8(ascii: "h"): setPrivateModes(csiParams, enabled: true)
            case UInt8(ascii: "l"): setPrivateModes(csiParams, enabled: false)
            default: break
            }
            return
        }

        if isGreater {
            if final == UInt8(ascii: "c") {
                onResponse?(Data("\u{1B}[>41;354;0c".utf8)) // DA2
            }
            return
        }

        if inter == UInt8(ascii: " ") {
            if final == UInt8(ascii: "q") {
                parseParams(from: startIdx)
                let p = csiParams.first ?? 1
                cursorStyle = TerminalCursorStyle(rawValue: UInt8(clamping: p == 0 ? 1 : p)) ?? .blockBlinking
            }
            return
        }

        if final == UInt8(ascii: "m") {
            applySGR(from: startIdx)
            return
        }

        parseParams(from: startIdx)
        let p1 = csiParams.first ?? 0
        let count = max(1, p1)

        switch final {
        case UInt8(ascii: "@"): insertCells(count)
        case UInt8(ascii: "A"): pendingWrap = false; cursorRow = max(cursorRow >= scrollTop ? scrollTop : 0, cursorRow - count)
        case UInt8(ascii: "B"): pendingWrap = false; cursorRow = min(cursorRow <= scrollBottom ? scrollBottom : rows - 1, cursorRow + count)
        case UInt8(ascii: "C"): pendingWrap = false; cursorCol = min(cols - 1, cursorCol + count)
        case UInt8(ascii: "D"): pendingWrap = false; cursorCol = max(0, cursorCol - count)
        case UInt8(ascii: "E"): pendingWrap = false; cursorCol = 0; cursorRow = min(rows - 1, cursorRow + count)
        case UInt8(ascii: "F"): pendingWrap = false; cursorCol = 0; cursorRow = max(0, cursorRow - count)
        case UInt8(ascii: "G"), UInt8(ascii: "`"): pendingWrap = false; cursorCol = min(cols - 1, max(0, count - 1))
        case UInt8(ascii: "H"), UInt8(ascii: "f"):
            pendingWrap = false
            let r = max(1, p1) - 1
            let c = max(1, csiParams.count > 1 ? csiParams[1] : 1) - 1
            let minRow = originMode ? scrollTop : 0
            let maxRow = originMode ? scrollBottom : rows - 1
            cursorRow = min(maxRow, max(minRow, minRow + r))
            cursorCol = min(cols - 1, max(0, c))
        case UInt8(ascii: "J"): eraseInDisplay(p1)
        case UInt8(ascii: "K"): eraseInLine(p1)
        case UInt8(ascii: "L"): insertLines(count)
        case UInt8(ascii: "M"): deleteLines(count)
        case UInt8(ascii: "P"): deleteCells(count)
        case UInt8(ascii: "S"): scrollUpInRegion(count: count)
        case UInt8(ascii: "T"): scrollDownInRegion(count: count)
        case UInt8(ascii: "X"): eraseCharacters(count)
        case UInt8(ascii: "b"): // REP
            let s = lastScalar
            for _ in 0..<min(count, cols * rows) { putScalar(s) }
        case UInt8(ascii: "c"):
            if p1 == 0 { onResponse?(Data("\u{1B}[?62;22c".utf8)) } // DA1
        case UInt8(ascii: "d"): pendingWrap = false; cursorRow = min(rows - 1, max(0, count - 1))
        case UInt8(ascii: "g"):
            if p1 == 0, cursorCol < tabStops.count { tabStops[cursorCol] = false }
            else if p1 == 3 { tabStops = Array(repeating: false, count: cols) }
        case UInt8(ascii: "n"):
            if p1 == 5 { onResponse?(Data("\u{1B}[0n".utf8)) }
            else if p1 == 6 {
                let reportedRow = (originMode ? cursorRow - scrollTop : cursorRow) + 1
                onResponse?(Data("\u{1B}[\(reportedRow);\(cursorCol + 1)R".utf8))
            }
        case UInt8(ascii: "r"): // DECSTBM
            let top = max(1, p1) - 1
            let bot = (csiParams.count > 1 && csiParams[1] > 0 ? csiParams[1] : rows) - 1
            if top < bot && bot < rows {
                scrollTop = top
                scrollBottom = bot
                pendingWrap = false
                cursorRow = originMode ? scrollTop : 0
                cursorCol = 0
            }
        case UInt8(ascii: "s"): saveCursor()
        case UInt8(ascii: "u"): restoreCursor()
        default: break
        }
    }

    private func setPrivateModes(_ params: [Int], enabled: Bool) {
        for mode in params {
            switch mode {
            case 1: applicationCursorKeys = enabled
            case 6:
                originMode = enabled
                pendingWrap = false
                cursorRow = enabled ? scrollTop : 0
                cursorCol = 0
            case 7: autoWrap = enabled
            case 9: mouseMode = enabled ? .x10 : .none
            case 25: cursorVisible = enabled
            case 47, 1047: switchScreen(toAlternate: enabled, saveCursor: false)
            case 1049: switchScreen(toAlternate: enabled, saveCursor: true)
            case 1000: mouseMode = enabled ? .normal : .none
            case 1002: mouseMode = enabled ? .buttonEvent : .none
            case 1003: mouseMode = enabled ? .anyEvent : .none
            case 1004: focusReporting = enabled
            case 1006: sgrMouseMode = enabled
            case 2004: bracketedPaste = enabled
            case 2026:
                synchronizedOutput = enabled
                synchronizedSince = enabled ? ContinuousClock.now : nil
            default: break
            }
        }
    }

    private func switchScreen(toAlternate: Bool, saveCursor: Bool) {
        guard toAlternate != usingAlternateScreen else { return }
        if toAlternate {
            if saveCursor { self.saveCursor() }
            usingAlternateScreen = true
            alternateGrid.clearAll(blank: blankCell())
            cursorRow = 0
            cursorCol = 0
        } else {
            usingAlternateScreen = false
            if saveCursor { self.restoreCursor() }
        }
        pendingWrap = false
        scrollTop = 0
        scrollBottom = rows - 1
    }

    private func saveCursor() {
        let saved = SavedCursor(
            row: cursorRow, col: cursorCol,
            fg: currentFG, bg: currentBG, flags: currentFlags,
            originMode: originMode, autoWrap: autoWrap
        )
        if usingAlternateScreen { alternateSaved = saved } else { primarySaved = saved }
    }

    private func restoreCursor() {
        let saved = usingAlternateScreen ? alternateSaved : primarySaved
        cursorRow = min(rows - 1, max(0, saved.row))
        cursorCol = min(cols - 1, max(0, saved.col))
        currentFG = saved.fg
        currentBG = saved.bg
        currentFlags = saved.flags
        originMode = saved.originMode
        autoWrap = saved.autoWrap
        pendingWrap = false
    }

    private func fullReset() {
        usingAlternateScreen = false
        primaryGrid.clearAll(blank: .blank)
        alternateGrid.clearAll(blank: .blank)
        cursorRow = 0
        cursorCol = 0
        cursorVisible = true
        cursorStyle = .blockBlinking
        pendingWrap = false
        scrollTop = 0
        scrollBottom = rows - 1
        currentFG = TerminalColor.defaultFG
        currentBG = TerminalColor.defaultBG
        currentFlags = 0
        currentHyperlink = nil
        applicationCursorKeys = false
        applicationKeypad = false
        autoWrap = true
        originMode = false
        bracketedPaste = false
        focusReporting = false
        mouseMode = .none
        sgrMouseMode = false
        synchronizedOutput = false
        synchronizedSince = nil
        promptRows.removeAll(keepingCapacity: true)
    }

    // MARK: SGR

    private func applySGR(from startIdx: Int) {
        if startIdx >= csiRaw.count {
            currentFG = TerminalColor.defaultFG
            currentBG = TerminalColor.defaultBG
            currentFlags = 0
            return
        }
        var hasColon = false
        for idx in startIdx..<csiRaw.count where csiRaw[idx] == UInt8(ascii: ":") {
            hasColon = true
            break
        }
        if hasColon {
            applySGRSlow(String(decoding: csiRaw[startIdx...], as: UTF8.self))
            return
        }
        parseParams(from: startIdx)
        var i = 0
        let n = csiParams.count
        while i < n {
            i += applySGRParam(at: i, count: n) { idx in csiParams[idx] }
        }
    }

    private func applySGRParam(at i: Int, count n: Int, param: (Int) -> Int) -> Int {
        let code = param(i)
        switch code {
        case 0:
            currentFG = TerminalColor.defaultFG
            currentBG = TerminalColor.defaultBG
            currentFlags = 0
        case 1: currentFlags |= TerminalCellFlags.bold.rawValue
        case 2: currentFlags |= TerminalCellFlags.dim.rawValue
        case 3: currentFlags |= TerminalCellFlags.italic.rawValue
        case 4:
            currentFlags &= ~TerminalCellFlags.anyUnderlineMask
            currentFlags |= TerminalCellFlags.underline.rawValue
        case 5, 6: currentFlags |= TerminalCellFlags.blink.rawValue
        case 7: currentFlags |= TerminalCellFlags.inverse.rawValue
        case 8: currentFlags |= TerminalCellFlags.hidden.rawValue
        case 9: currentFlags |= TerminalCellFlags.strikethrough.rawValue
        case 21:
            currentFlags &= ~TerminalCellFlags.anyUnderlineMask
            currentFlags |= TerminalCellFlags.doubleUnderline.rawValue
        case 22: currentFlags &= ~(TerminalCellFlags.bold.rawValue | TerminalCellFlags.dim.rawValue)
        case 23: currentFlags &= ~TerminalCellFlags.italic.rawValue
        case 24: currentFlags &= ~TerminalCellFlags.anyUnderlineMask
        case 25: currentFlags &= ~TerminalCellFlags.blink.rawValue
        case 27: currentFlags &= ~TerminalCellFlags.inverse.rawValue
        case 28: currentFlags &= ~TerminalCellFlags.hidden.rawValue
        case 29: currentFlags &= ~TerminalCellFlags.strikethrough.rawValue
        case 30...37: currentFG = TerminalColor.packIndexed(UInt8(code - 30))
        case 38:
            if i + 1 < n {
                let kind = param(i + 1)
                if kind == 5, i + 2 < n {
                    currentFG = TerminalColor.packIndexed(UInt8(clamping: param(i + 2)))
                    return 3
                } else if kind == 2, i + 4 < n {
                    currentFG = TerminalColor.packRGB(
                        UInt8(clamping: param(i + 2)),
                        UInt8(clamping: param(i + 3)),
                        UInt8(clamping: param(i + 4))
                    )
                    return 5
                }
            }
        case 39: currentFG = TerminalColor.defaultFG
        case 40...47: currentBG = TerminalColor.packIndexed(UInt8(code - 40))
        case 48:
            if i + 1 < n {
                let kind = param(i + 1)
                if kind == 5, i + 2 < n {
                    currentBG = TerminalColor.packIndexed(UInt8(clamping: param(i + 2)))
                    return 3
                } else if kind == 2, i + 4 < n {
                    currentBG = TerminalColor.packRGB(
                        UInt8(clamping: param(i + 2)),
                        UInt8(clamping: param(i + 3)),
                        UInt8(clamping: param(i + 4))
                    )
                    return 5
                }
            }
        case 49: currentBG = TerminalColor.defaultBG
        case 90...97: currentFG = TerminalColor.packIndexed(UInt8(code - 90 + 8))
        case 100...107: currentBG = TerminalColor.packIndexed(UInt8(code - 100 + 8))
        default: break
        }
        return 1
    }

    private func applySGRSlow(_ raw: String) {
        let tokens = raw.split(separator: ";", omittingEmptySubsequences: false)
        var i = 0
        let n = tokens.count
        while i < n {
            let token = tokens[i]
            if token.contains(":") {
                let subs = token.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
                applySGRColon(subs)
                i += 1
            } else {
                i += applySGRParam(at: i, count: n) { idx in Int(tokens[idx]) ?? 0 }
            }
        }
    }

    private func applySGRColon(_ subs: [Int]) {
        guard let head = subs.first else { return }
        switch head {
        case 4:
            let style = subs.count > 1 ? subs[1] : 1
            currentFlags &= ~TerminalCellFlags.anyUnderlineMask
            switch style {
            case 1: currentFlags |= TerminalCellFlags.underline.rawValue
            case 2: currentFlags |= TerminalCellFlags.doubleUnderline.rawValue
            case 3: currentFlags |= TerminalCellFlags.curlyUnderline.rawValue
            default: break
            }
        case 38, 48:
            let isFG = head == 38
            guard subs.count >= 3 else { return }
            if subs[1] == 5 {
                let c = TerminalColor.packIndexed(UInt8(clamping: subs[2]))
                if isFG { currentFG = c } else { currentBG = c }
            } else if subs[1] == 2 {
                let offset = subs.count >= 6 ? 3 : 2
                guard subs.count >= offset + 3 else { return }
                let c = TerminalColor.packRGB(UInt8(clamping: subs[offset]), UInt8(clamping: subs[offset + 1]), UInt8(clamping: subs[offset + 2]))
                if isFG { currentFG = c } else { currentBG = c }
            }
        default: break
        }
    }

    // MARK: OSC Dispatch

    func dispatchOSC() {
        let text = String(decoding: oscBuffer, as: UTF8.self)
        guard let semi = text.firstIndex(of: ";") else { return }
        let kind = String(text[..<semi])
        let body = String(text[text.index(after: semi)...])

        switch kind {
        case "0", "2":
            title = body
        case "7":
            if let url = URL(string: body), url.scheme == "file" {
                currentDirectory = url.path
            }
        case "8":
            if let secondSemi = body.firstIndex(of: ";") {
                let uri = String(body[body.index(after: secondSemi)...])
                currentHyperlink = uri.isEmpty ? nil : uri
            }
        case "10":
            if body == "?" {
                onResponse?(Data("\u{1B}]10;\(palette.x11String(palette.foreground))\u{1B}\\".utf8))
            }
        case "11":
            if body == "?" {
                onResponse?(Data("\u{1B}]11;\(palette.x11String(palette.background))\u{1B}\\".utf8))
            }
        case "133":
            if body == "A" || body.hasPrefix("A;") {
                let absRow = activeGrid.absoluteRow(forScreenRow: cursorRow)
                if promptRows.last != absRow {
                    promptRows.append(absRow)
                    if promptRows.count > 2000 { promptRows.removeFirst(promptRows.count - 2000) }
                }
            }
        default:
            break
        }
    }

    // MARK: Editing & Scrolling Helpers

    func blankCell() -> TerminalCell {
        TerminalCell(codepoint: 0x20, fg: currentFG, bg: currentBG, flags: 0)
    }

    @discardableResult
    func mutateActiveLine<T>(_ row: Int, _ body: (inout TerminalLine) -> T) -> T {
        if usingAlternateScreen {
            return alternateGrid.withMutableScreenLine(row, body)
        } else {
            return primaryGrid.withMutableScreenLine(row, body)
        }
    }

    private func scrollUpInRegion(count: Int) {
        let blank = blankCell()
        if usingAlternateScreen {
            alternateGrid.scrollUp(top: scrollTop, bottom: scrollBottom, count: count, blank: blank)
        } else {
            primaryGrid.scrollUp(top: scrollTop, bottom: scrollBottom, count: count, blank: blank)
        }
    }

    private func scrollDownInRegion(count: Int) {
        let blank = blankCell()
        if usingAlternateScreen {
            alternateGrid.scrollDown(top: scrollTop, bottom: scrollBottom, count: count, blank: blank)
        } else {
            primaryGrid.scrollDown(top: scrollTop, bottom: scrollBottom, count: count, blank: blank)
        }
    }

    private func eraseInDisplay(_ mode: Int) {
        let blank = blankCell()
        let gen = activeGrid.generation
        switch mode {
        case 0:
            eraseRow(cursorRow, from: cursorCol, to: cols, blank: blank)
            if cursorRow + 1 < rows {
                for r in (cursorRow + 1)..<rows {
                    mutateActiveLine(r) { $0.reset(cols: cols, blank: blank, generation: gen) }
                }
            }
        case 1:
            if cursorRow > 0 {
                for r in 0..<cursorRow {
                    mutateActiveLine(r) { $0.reset(cols: cols, blank: blank, generation: gen) }
                }
            }
            eraseRow(cursorRow, from: 0, to: min(cols, cursorCol + 1), blank: blank)
        case 2:
            for r in 0..<rows {
                mutateActiveLine(r) { $0.reset(cols: cols, blank: blank, generation: gen) }
            }
        case 3:
            if !usingAlternateScreen { primaryGrid.clearScrollback(); promptRows.removeAll(keepingCapacity: true) }
        default: break
        }
    }

    private func eraseInLine(_ mode: Int) {
        let blank = blankCell()
        switch mode {
        case 0: eraseRow(cursorRow, from: cursorCol, to: cols, blank: blank)
        case 1: eraseRow(cursorRow, from: 0, to: min(cols, cursorCol + 1), blank: blank)
        case 2:
            let gen = activeGrid.generation
            mutateActiveLine(cursorRow) { $0.reset(cols: cols, blank: blank, generation: gen) }
        default: break
        }
    }

    private func eraseCharacters(_ count: Int) {
        eraseRow(cursorRow, from: cursorCol, to: min(cols, cursorCol + count), blank: blankCell())
    }

    private func eraseRow(_ row: Int, from startCol: Int, to endCol: Int, blank: TerminalCell) {
        guard startCol < endCol else { return }
        mutateActiveLine(row) { line in
            for c in startCol..<endCol {
                line.cells[c] = blank
                line.graphemes?[UInt32(c)] = nil
                line.hyperlinks?[UInt32(c)] = nil
            }
            if endCol >= cols { line.isWrapped = false }
        }
    }

    private func insertCells(_ count: Int) {
        let shift = min(count, cols - cursorCol)
        guard shift > 0 else { return }
        let blank = blankCell()
        mutateActiveLine(cursorRow) { line in
            for c in stride(from: cols - 1, through: cursorCol + shift, by: -1) {
                line.cells[c] = line.cells[c - shift]
                let g = line.graphemes?[UInt32(c - shift)]
                line.graphemes?[UInt32(c)] = g
                let h = line.hyperlinks?[UInt32(c - shift)]
                line.hyperlinks?[UInt32(c)] = h
            }
            for c in cursorCol..<(cursorCol + shift) {
                line.cells[c] = blank
                line.graphemes?[UInt32(c)] = nil
                line.hyperlinks?[UInt32(c)] = nil
            }
        }
    }

    private func deleteCells(_ count: Int) {
        let shift = min(count, cols - cursorCol)
        guard shift > 0 else { return }
        let blank = blankCell()
        mutateActiveLine(cursorRow) { line in
            if cursorCol > 0 && line.cells[cursorCol].isWideContinuation {
                line.cells[cursorCol - 1] = blank
                line.graphemes?[UInt32(cursorCol - 1)] = nil
            }
            for c in cursorCol..<(cols - shift) {
                line.cells[c] = line.cells[c + shift]
                let g = line.graphemes?[UInt32(c + shift)]
                line.graphemes?[UInt32(c)] = g
                let h = line.hyperlinks?[UInt32(c + shift)]
                line.hyperlinks?[UInt32(c)] = h
            }
            if line.cells[cursorCol].isWideContinuation {
                line.cells[cursorCol] = blank
                line.graphemes?[UInt32(cursorCol)] = nil
            }
            for c in (cols - shift)..<cols {
                line.cells[c] = blank
                line.graphemes?[UInt32(c)] = nil
                line.hyperlinks?[UInt32(c)] = nil
            }
            if cols > 0 && line.cells[cols - 1].isWide {
                line.cells[cols - 1] = blank
                line.graphemes?[UInt32(cols - 1)] = nil
            }
        }
    }

    private func insertLines(_ count: Int) {
        guard (scrollTop...scrollBottom).contains(cursorRow) else { return }
        let blank = blankCell()
        if usingAlternateScreen {
            alternateGrid.scrollDown(top: cursorRow, bottom: scrollBottom, count: count, blank: blank)
        } else {
            primaryGrid.scrollDown(top: cursorRow, bottom: scrollBottom, count: count, blank: blank)
        }
    }

    private func deleteLines(_ count: Int) {
        guard (scrollTop...scrollBottom).contains(cursorRow) else { return }
        let blank = blankCell()
        if usingAlternateScreen {
            alternateGrid.scrollUp(top: cursorRow, bottom: scrollBottom, count: count, blank: blank)
        } else {
            primaryGrid.scrollUp(top: cursorRow, bottom: scrollBottom, count: count, blank: blank)
        }
    }

    private func parseParams(from startIdx: Int) {
        csiParams.removeAll(keepingCapacity: true)
        guard startIdx < csiRaw.count else { return }
        let maxParam = 1_000_000
        var acc = 0
        for idx in startIdx..<csiRaw.count {
            let b = csiRaw[idx]
            if b >= 0x30 && b <= 0x39 {
                let digit = Int(b - 0x30)
                if acc >= maxParam {
                    acc = maxParam
                } else {
                    acc = min(maxParam, acc * 10 + digit)
                }
            } else if b == UInt8(ascii: ";") {
                csiParams.append(acc)
                acc = 0
            }
        }
        csiParams.append(acc)
    }
}
