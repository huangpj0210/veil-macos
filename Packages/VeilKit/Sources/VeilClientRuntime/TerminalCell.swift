import Foundation

/// Packed 16-byte terminal cell for cache-friendly grid storage and fast GPU instancing.
public struct TerminalCell: Equatable, Sendable {
    public var codepoint: UInt32
    public var fg: UInt32
    public var bg: UInt32
    public var flags: UInt32

    public init(
        codepoint: UInt32 = 0x20,
        fg: UInt32 = TerminalColor.defaultFG,
        bg: UInt32 = TerminalColor.defaultBG,
        flags: UInt32 = 0
    ) {
        self.codepoint = codepoint
        self.fg = fg
        self.bg = bg
        self.flags = flags
    }

    public static let blank = TerminalCell()

    @inlinable public var flagSet: TerminalCellFlags {
        get { TerminalCellFlags(rawValue: flags) }
        set { flags = newValue.rawValue }
    }

    @inlinable public var isWide: Bool { (flags & TerminalCellFlags.wide.rawValue) != 0 }
    @inlinable public var isWideContinuation: Bool { (flags & TerminalCellFlags.wideContinuation.rawValue) != 0 }
    @inlinable public var hasGrapheme: Bool { (flags & TerminalCellFlags.hasGrapheme.rawValue) != 0 }
    @inlinable public var hasHyperlink: Bool { (flags & TerminalCellFlags.hasHyperlink.rawValue) != 0 }
}

public struct TerminalCellFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let bold             = TerminalCellFlags(rawValue: 1 << 0)
    public static let dim              = TerminalCellFlags(rawValue: 1 << 1)
    public static let italic           = TerminalCellFlags(rawValue: 1 << 2)
    public static let underline        = TerminalCellFlags(rawValue: 1 << 3)
    public static let doubleUnderline  = TerminalCellFlags(rawValue: 1 << 4)
    public static let curlyUnderline   = TerminalCellFlags(rawValue: 1 << 5)
    public static let blink            = TerminalCellFlags(rawValue: 1 << 6)
    public static let inverse          = TerminalCellFlags(rawValue: 1 << 7)
    public static let hidden           = TerminalCellFlags(rawValue: 1 << 8)
    public static let strikethrough    = TerminalCellFlags(rawValue: 1 << 9)
    public static let wide             = TerminalCellFlags(rawValue: 1 << 10)
    public static let wideContinuation = TerminalCellFlags(rawValue: 1 << 11)
    public static let hasGrapheme      = TerminalCellFlags(rawValue: 1 << 12)
    public static let hasHyperlink     = TerminalCellFlags(rawValue: 1 << 13)
    /// The last column left unused when a double-width character wraps.
    public static let wrapPadding      = TerminalCellFlags(rawValue: 1 << 14)

    public static let anyUnderlineMask: UInt32 = underline.rawValue | doubleUnderline.rawValue | curlyUnderline.rawValue
}

/// Compact 32-bit packed terminal color representation.
/// Tag byte (bits 24..31): 0 = default, 1 = 256-palette index, 2 = 24-bit RGB.
public enum TerminalColor: Sendable, Equatable {
    case `default`
    case indexed(UInt8)
    case rgb(UInt8, UInt8, UInt8)

    public static let defaultFG: UInt32 = 0
    public static let defaultBG: UInt32 = 0

    @inlinable public static func packIndexed(_ index: UInt8) -> UInt32 {
        0x0100_0000 | UInt32(index)
    }

    @inlinable public static func packRGB(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt32 {
        0x0200_0000 | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
    }

    @inlinable public static func unpack(_ packed: UInt32) -> TerminalColor {
        switch packed >> 24 {
        case 1: .indexed(UInt8(packed & 0xFF))
        case 2: .rgb(UInt8((packed >> 16) & 0xFF), UInt8((packed >> 8) & 0xFF), UInt8(packed & 0xFF))
        default: .default
        }
    }
}

public struct TerminalRGB: Equatable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init(hex: UInt32) {
        self.r = UInt8((hex >> 16) & 0xFF)
        self.g = UInt8((hex >> 8) & 0xFF)
        self.b = UInt8(hex & 0xFF)
    }

    @inlinable public var floatTuple: (Float, Float, Float, Float) {
        (Float(r) / 255.0, Float(g) / 255.0, Float(b) / 255.0, 1.0)
    }
}

/// Veil-matched Dark & Light 256-color terminal palettes.
public struct TerminalPalette: Sendable, Equatable {
    public let isDark: Bool
    public let background: TerminalRGB
    public let foreground: TerminalRGB
    public let cursor: TerminalRGB
    public let selection: (Float, Float, Float, Float)
    public let ansi: [TerminalRGB]
    public let table256: [TerminalRGB]

    public static let dark = TerminalPalette(
        isDark: true,
        background: TerminalRGB(hex: 0x181818),
        foreground: TerminalRGB(hex: 0xECECEC),
        cursor: TerminalRGB(hex: 0x5AA9FF),
        selection: (0.20, 0.45, 0.85, 0.34),
        ansi: [
            TerminalRGB(hex: 0x262626), // 0 black
            TerminalRGB(hex: 0xF16B66), // 1 red
            TerminalRGB(hex: 0x5CD07B), // 2 green
            TerminalRGB(hex: 0xE5B567), // 3 yellow
            TerminalRGB(hex: 0x5AA9FF), // 4 blue
            TerminalRGB(hex: 0xC678DD), // 5 magenta
            TerminalRGB(hex: 0x4EC9B0), // 6 cyan
            TerminalRGB(hex: 0xD4D4D4), // 7 white
            TerminalRGB(hex: 0x6E6E73), // 8 bright black
            TerminalRGB(hex: 0xFF7B77), // 9 bright red
            TerminalRGB(hex: 0x73E08F), // 10 bright green
            TerminalRGB(hex: 0xF5C878), // 11 bright yellow
            TerminalRGB(hex: 0x7CC0FF), // 12 bright blue
            TerminalRGB(hex: 0xD896EC), // 13 bright magenta
            TerminalRGB(hex: 0x6FE3CA), // 14 bright cyan
            TerminalRGB(hex: 0xFFFFFF), // 15 bright white
        ]
    )

    public static let light = TerminalPalette(
        isDark: false,
        background: TerminalRGB(hex: 0xFFFFFF),
        foreground: TerminalRGB(hex: 0x1D1D1F),
        cursor: TerminalRGB(hex: 0x2B6CD9),
        selection: (0.17, 0.42, 0.85, 0.22),
        ansi: [
            TerminalRGB(hex: 0x1D1D1F), // 0 black
            TerminalRGB(hex: 0xC82E29), // 1 red
            TerminalRGB(hex: 0x177A38), // 2 green
            TerminalRGB(hex: 0xA65B00), // 3 yellow
            TerminalRGB(hex: 0x1A6FD8), // 4 blue
            TerminalRGB(hex: 0x8E3AA8), // 5 magenta
            TerminalRGB(hex: 0x0B7A75), // 6 cyan
            TerminalRGB(hex: 0x6E6E73), // 7 white
            TerminalRGB(hex: 0x8E8E93), // 8 bright black
            TerminalRGB(hex: 0xDF3D38), // 9 bright red
            TerminalRGB(hex: 0x1F9446), // 10 bright green
            TerminalRGB(hex: 0xBF6E0A), // 11 bright yellow
            TerminalRGB(hex: 0x2B7DE9), // 12 bright blue
            TerminalRGB(hex: 0xA84CC4), // 13 bright magenta
            TerminalRGB(hex: 0x13948E), // 14 bright cyan
            TerminalRGB(hex: 0x3A3A3C), // 15 bright white
        ]
    )

    private init(
        isDark: Bool,
        background: TerminalRGB,
        foreground: TerminalRGB,
        cursor: TerminalRGB,
        selection: (Float, Float, Float, Float),
        ansi: [TerminalRGB]
    ) {
        self.isDark = isDark
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.selection = selection
        self.ansi = ansi
        self.table256 = Self.buildTable256(ansi: ansi)
    }

    public static func == (lhs: TerminalPalette, rhs: TerminalPalette) -> Bool {
        lhs.isDark == rhs.isDark
    }

    private static func buildTable256(ansi: [TerminalRGB]) -> [TerminalRGB] {
        var table = ansi
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        for r in levels {
            for g in levels {
                for b in levels {
                    table.append(TerminalRGB(r, g, b))
                }
            }
        }
        for i in 0..<24 {
            let v = UInt8(8 + i * 10)
            table.append(TerminalRGB(v, v, v))
        }
        return table
    }

    @inlinable public func resolve(_ packed: UInt32, isForeground: Bool, bold: Bool = false) -> TerminalRGB {
        let tag = packed >> 24
        if tag == 1 {
            var idx = Int(packed & 0xFF)
            if isForeground && bold && idx < 8 { idx += 8 }
            return table256[idx]
        } else if tag == 2 {
            return TerminalRGB(UInt8((packed >> 16) & 0xFF), UInt8((packed >> 8) & 0xFF), UInt8(packed & 0xFF))
        }
        return isForeground ? foreground : background
    }

    /// Formats a color in XParseColor `rgb:rrrr/gggg/bbbb` form for OSC 10/11 replies.
    public func x11String(_ rgb: TerminalRGB) -> String {
        String(format: "rgb:%02x%02x/%02x%02x/%02x%02x", rgb.r, rgb.r, rgb.g, rgb.g, rgb.b, rgb.b)
    }
}

public enum TerminalCursorStyle: UInt8, Sendable, Equatable {
    case blockBlinking = 1
    case blockSteady = 2
    case underlineBlinking = 3
    case underlineSteady = 4
    case barBlinking = 5
    case barSteady = 6

    public var isBlinking: Bool {
        switch self {
        case .blockBlinking, .underlineBlinking, .barBlinking: true
        case .blockSteady, .underlineSteady, .barSteady: false
        }
    }
}

public enum TerminalMouseMode: Int, Sendable, Equatable {
    case none = 0
    case x10 = 9
    case normal = 1000
    case buttonEvent = 1002
    case anyEvent = 1003
}

public struct TerminalPoint: Equatable, Comparable, Sendable {
    public var row: Int // Absolute line index (0 = oldest retained scrollback line)
    public var col: Int

    public init(row: Int, col: Int) {
        self.row = row
        self.col = col
    }

    public static func < (lhs: TerminalPoint, rhs: TerminalPoint) -> Bool {
        lhs.row != rhs.row ? lhs.row < rhs.row : lhs.col < rhs.col
    }
}

public struct TerminalSelection: Equatable, Sendable {
    public var anchor: TerminalPoint
    public var active: TerminalPoint

    public init(anchor: TerminalPoint, active: TerminalPoint) {
        self.anchor = anchor
        self.active = active
    }

    public var start: TerminalPoint { min(anchor, active) }
    public var end: TerminalPoint { max(anchor, active) }
    public var isEmpty: Bool { anchor == active }
}

public struct TerminalSearchMatch: Equatable, Sendable {
    public var row: Int // Absolute line index
    public var col: Int
    public var length: Int // Physical cells, including any soft wraps.

    public init(row: Int, col: Int, length: Int) {
        self.row = row
        self.col = col
        self.length = length
    }

    public func columns(on line: Int, width: Int) -> Range<Int>? {
        guard width > 0, line >= row, length > 0 else { return nil }
        let start = col - (line - row) * width
        let end = min(width, start + length)
        guard end > max(0, start) else { return nil }
        return max(0, start)..<end
    }
}

/// Fast East Asian Width / combining mark width lookup for terminal cell layout (I18N-07).
public enum UnicodeWidth {
    @inlinable public static func cellWidth(of scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v < 0x80 {
            return (v >= 0x20 && v < 0x7F) ? 1 : 0
        }
        // Fast path for common CJK Unified Ideographs before checking rarer blocks.
        if v >= 0x4E00 && v <= 0x9FFF { return 2 }
        if v < 0xA0 { return 0 }
        if v < 0x0300 { return 1 } // includes U+00AD soft hyphen and Latin/IPA blocks

        // Combining marks, variation selectors, ZWJ, format controls.
        if (v >= 0x0300 && v <= 0x036F)
            || (v >= 0x1AB0 && v <= 0x1AFF)
            || (v >= 0x1DC0 && v <= 0x1DFF)
            || (v >= 0x200B && v <= 0x200F)
            || (v >= 0x2028 && v <= 0x202E)
            || (v >= 0x20D0 && v <= 0x20FF)
            || (v >= 0xFE00 && v <= 0xFE0F)
            || (v >= 0xFE20 && v <= 0xFE2F)
            || (v >= 0x1F3FB && v <= 0x1F3FF) // emoji skin tone modifiers
            || (v >= 0xE0100 && v <= 0xE01EF) {
            return 0
        }

        // East Asian Wide & Fullwidth + Emoji blocks.
        if v >= 0x1100 {
            if v <= 0x115F // Hangul Jamo
                || v == 0x231A || v == 0x231B
                || (v >= 0x2329 && v <= 0x232A)
                || (v >= 0x23E9 && v <= 0x23F3)
                || (v >= 0x23F8 && v <= 0x23FA)
                || v == 0x25FD || v == 0x25FE
                || (v >= 0x2600 && v <= 0x27BF && isWideSymbolOrEmoji(v))
                || (v >= 0x2E80 && v <= 0x303E)
                || (v >= 0x3040 && v <= 0x33FF)
                || (v >= 0x3400 && v <= 0x4DBF)
                || (v >= 0xA000 && v <= 0xA4CF)
                || (v >= 0xA960 && v <= 0xA97F)
                || (v >= 0xAC00 && v <= 0xD7A3)
                || (v >= 0xF900 && v <= 0xFAFF)
                || (v >= 0xFE10 && v <= 0xFE19)
                || (v >= 0xFE30 && v <= 0xFE6F)
                || (v >= 0xFF01 && v <= 0xFF60)
                || (v >= 0xFFE0 && v <= 0xFFE6)
                || (v >= 0x1F000 && v <= 0x1FAFF)
                || (v >= 0x20000 && v <= 0x2FFFD)
                || (v >= 0x30000 && v <= 0x3FFFD) {
                return 2
            }
        }
        return 1
    }

    @usableFromInline static func isWideSymbolOrEmoji(_ v: UInt32) -> Bool {
        switch v {
        case 0x2614, 0x2615, 0x2648...0x2653, 0x267F, 0x2693, 0x26A1,
             0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE,
             0x26D4, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26FA, 0x26FD,
             0x2705, 0x270A, 0x270B, 0x2728, 0x274C, 0x274E, 0x2753...0x2755,
             0x2757, 0x2795...0x2797, 0x27B0, 0x27BF:
            return true
        default:
            return false
        }
    }
}
