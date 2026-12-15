import Foundation
import VeilClientRuntime

/// AppKit addresses marked text in UTF-16 code units. The candidate window,
/// overlay and caret must agree on the occupied terminal cells (I18N-07).
struct TerminalComposition {
    struct Glyph {
        let text: String
        let utf16Offset: Int
        let column: Int
        let width: Int
    }

    let glyphs: [Glyph]
    let width: Int
    let selection: NSRange

    init(_ text: String = "", selection: NSRange = NSRange(location: 0, length: 0)) {
        var glyphs: [Glyph] = []
        var column = 0
        var offset = 0
        for character in text {
            let cluster = String(character)
            let span = max(1, cluster.unicodeScalars.first.map(UnicodeWidth.cellWidth(of:)) ?? 1)
            glyphs.append(Glyph(text: cluster, utf16Offset: offset, column: column, width: span))
            column += span
            offset += cluster.utf16.count
        }
        self.glyphs = glyphs
        width = column
        let start = min(offset, max(0, selection.location))
        self.selection = offset == 0
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: start, length: min(offset - start, max(0, selection.length)))
    }

    func startColumn(cursor: Int, columns: Int) -> Int {
        max(0, min(cursor, columns - width))
    }

    func column(atUTF16 index: Int) -> Int {
        guard !glyphs.isEmpty else { return 0 }
        let offset = index == NSNotFound ? selection.location : index
        if let glyph = glyphs.last, offset >= glyph.utf16Offset + glyph.text.utf16.count { return width }
        return glyphs.last(where: { $0.utf16Offset <= offset })?.column ?? 0
    }
}
