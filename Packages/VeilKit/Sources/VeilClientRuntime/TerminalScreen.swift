import Foundation
import VeilProtocol

extension VPSetupFlow {
    /// Whether the currently running setup step accepts interactive terminal input.
    public var showsTerminalInput: Bool {
        phase == .running && step > 0 && acceptsInput
    }
}

/// A small terminal interpreter for setup output (§7.8): enough for official
/// installers and login commands. Carriage returns and erase-in-line redraw
/// progress bars, cursor moves stay within the lines seen so far, colors and
/// other attributes are dropped, and UTF-8 split across chunks is kept intact.
/// Pure value type shared by every client.
public struct TerminalScreen: Sendable, Equatable {
    private enum Mode: Sendable, Equatable { case text, escape, csi, osc, oscEscape, charset }

    private static let maxColumns = 4096
    private static let maxCSIParameters = 256
    private static let maxOSCBytes = 4096

    private struct Line: Sendable, Equatable {
        var cells: [Character] = [] {
            didSet { cached = nil }
        }
        var cached: String?
        var text: String { cached ?? String(cells) }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.cells == rhs.cells }
    }

    private var rows: [Line] = [Line()]
    private var row = 0
    private var column = 0
    private var mode = Mode.text
    private var parameters: [UInt8] = []
    private var oscBytes = 0
    private var partial: [UInt8] = []
    public let maxLines: Int

    public init(maxLines: Int = 5000) { self.maxLines = max(1, maxLines) }

    public var lines: [String] { rows.map(\.text) }
    /// A PTY read can end halfway through a carriage-return redraw. The old
    /// suffix still belongs on screen, but must not be parsed as new bytes.
    var updateLine: String { String(rows[row].cells.prefix(column)) }

    func lastLines(_ count: Int) -> [String] { rows.suffix(max(0, count)).map(\.text) }
    public var text: String { lines.joined(separator: "\n") }

    /// The command viewer snapshots the same scrollback many times. Reuse
    /// unchanged rows, including when a cursor control rewrites an older line.
    public mutating func renderedText() -> String {
        for index in rows.indices where rows[index].cached == nil {
            rows[index].cached = String(rows[index].cells)
        }
        return text
    }

    public mutating func reset() { self = TerminalScreen(maxLines: maxLines) }

    public mutating func feed(_ data: Data) {
        for byte in data { consume(byte) }
    }

    private mutating func consume(_ byte: UInt8) {
        switch mode {
        case .escape:
            switch byte {
            case UInt8(ascii: "["): mode = .csi; parameters = []
            case UInt8(ascii: "]"): mode = .osc; oscBytes = 0
            case UInt8(ascii: "("), UInt8(ascii: ")"): mode = .charset
            default: mode = .text
            }
        case .charset:
            mode = .text
        case .csi:
            if (0x40...0x7E).contains(byte) {
                control(byte)
                mode = .text
            } else if parameters.count < Self.maxCSIParameters {
                parameters.append(byte)
            } else {
                parameters = []
                mode = .text
            }
        case .osc:
            if byte == 0x07 {
                mode = .text
                oscBytes = 0
            } else if byte == 0x1B {
                mode = .oscEscape
            } else {
                oscBytes += 1
                if oscBytes > Self.maxOSCBytes {
                    mode = .text
                    oscBytes = 0
                }
            }
        case .oscEscape:
            if byte == UInt8(ascii: "\\") || byte == 0x07 {
                mode = .text
                oscBytes = 0
            } else if byte == 0x1B {
                mode = .oscEscape
            } else {
                oscBytes += 1
                if oscBytes > Self.maxOSCBytes {
                    mode = .text
                    oscBytes = 0
                } else {
                    mode = .osc
                }
            }
        case .text:
            if !partial.isEmpty || byte >= 0x80 { return collect(byte) }
            switch byte {
            case 0x1B: mode = .escape
            case 0x0D: column = 0
            case 0x0A: newline()
            case 0x08: column = max(0, column - 1)
            case 0x09: for _ in 0..<(8 - column % 8) { put(" ") }
            case 0x20...0x7E: put(Character(Unicode.Scalar(byte)))
            default: break
            }
        }
    }

    /// Multi-byte UTF-8: waits for the whole sequence, even across chunks.
    private mutating func collect(_ byte: UInt8) {
        if partial.isEmpty {
            guard byte >= 0xC2, byte <= 0xF4 else { return }
        } else if byte & 0xC0 != 0x80 {
            partial = []
            return consume(byte)
        }
        partial.append(byte)
        let lead = partial[0]
        let length = lead >= 0xF0 ? 4 : (lead >= 0xE0 ? 3 : 2)
        guard partial.count == length else { return }
        let decoded = String(decoding: partial, as: UTF8.self)
        partial = []
        if let character = decoded.first { put(character) }
    }

    private mutating func put(_ character: Character) {
        let target = min(column, Self.maxColumns - 1)
        while rows[row].cells.count < target { rows[row].cells.append(" ") }
        if target < rows[row].cells.count { rows[row].cells[target] = character } else { rows[row].cells.append(character) }
        column = min(target + 1, Self.maxColumns)
    }

    private mutating func newline() {
        row += 1
        column = 0
        if row == rows.count { rows.append(Line()) }
        if rows.count > maxLines {
            let overflow = rows.count - maxLines
            rows.removeFirst(overflow)
            row -= overflow
        }
    }

    private mutating func control(_ final: UInt8) {
        // Private modes (`?25l`) and anything else unrecognized are ignored.
        guard parameters.first != UInt8(ascii: "?") else { return }
        let values = String(decoding: parameters, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
        let first = max(0, values.first.flatMap { $0 } ?? 0)
        let count = max(first, 1)
        let rowStep = min(count, rows.count)
        let colStep = min(count, Self.maxColumns)
        switch final {
        case UInt8(ascii: "K"):
            switch first {
            case 1:
                let limit = min(rows[row].cells.count, column >= Int.max ? Int.max : column + 1)
                for index in 0..<limit { rows[row].cells[index] = " " }
            case 2: rows[row].cells = []
            default: if column < rows[row].cells.count { rows[row].cells.removeSubrange(column...) }
            }
        case UInt8(ascii: "J"):
            if first == 0 {
                if column < rows[row].cells.count { rows[row].cells.removeSubrange(column...) }
                rows.removeSubrange((row + 1)...)
            }
        case UInt8(ascii: "A"): row = max(0, row - rowStep)
        case UInt8(ascii: "B"): row = min(rows.count - 1, row + rowStep)
        case UInt8(ascii: "C"): column = min(Self.maxColumns, column + colStep)
        case UInt8(ascii: "D"): column = max(0, column - colStep)
        case UInt8(ascii: "E"): row = min(rows.count - 1, row + rowStep); column = 0
        case UInt8(ascii: "F"): row = max(0, row - rowStep); column = 0
        case UInt8(ascii: "G"): column = min(Self.maxColumns, colStep - 1)
        default: break
        }
    }
}
