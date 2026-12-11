#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal

/// Rasterized glyph entry inside the monochrome or color Metal texture atlas.
struct TerminalAtlasEntry {
    var uvX: Float
    var uvY: Float
    var uvW: Float
    var uvH: Float
    var bearingX: Float // Pixels from cell left
    var bearingY: Float // Pixels from cell top
    var pixelW: Float
    var pixelH: Float
    var isColor: Bool
}

struct TerminalCellMetrics {
    var pointSize: CGFloat
    var scale: CGFloat
    var cellWidthPt: CGFloat
    var cellHeightPt: CGFloat
    var cellWidthPx: Float
    var cellHeightPx: Float
    var ascentPx: Float
    var underlineOffsetPx: Float
    var underlineThicknessPx: Float
}

/// Dynamic CoreText glyph rasterizer + skyline shelf packer for Metal terminal rendering.
final class TerminalGlyphAtlas {
    private struct GlyphKey: Hashable {
        var scalar: UInt32
        var graphemeHash: UInt64
        var styleBits: UInt8 // bit0=bold, bit1=italic
    }

    private struct ShelfPacker {
        let width: Int
        let height: Int
        var nextX: Int = 1
        var nextY: Int = 1
        var rowHeight: Int = 0

        mutating func allocate(w: Int, h: Int) -> (x: Int, y: Int)? {
            let pw = w + 1
            let ph = h + 1
            if nextX + pw > width {
                nextX = 1
                nextY += rowHeight
                rowHeight = 0
            }
            if nextY + ph > height {
                return nil
            }
            let pos = (nextX, nextY)
            nextX += pw
            rowHeight = max(rowHeight, ph)
            return pos
        }

        mutating func reset() {
            nextX = 1
            nextY = 1
            rowHeight = 0
        }
    }

    let device: MTLDevice
    private(set) var monoTexture: MTLTexture
    private(set) var colorTexture: MTLTexture
    private(set) var generation: UInt64 = 0
    let monoSize = 2048
    let colorSize = 1024

    private(set) var metrics: TerminalCellMetrics
    private var fonts: [CTFont] = [] // 0: regular, 1: bold, 2: italic, 3: boldItalic
    private var monoPacker: ShelfPacker
    private var colorPacker: ShelfPacker
    private var cache: [GlyphKey: TerminalAtlasEntry] = [:]

    init(device: MTLDevice, fontSize: CGFloat = 13, scale: CGFloat = 2) {
        self.device = device
        self.monoPacker = ShelfPacker(width: monoSize, height: monoSize)
        self.colorPacker = ShelfPacker(width: colorSize, height: colorSize)

        self.monoTexture = Self.makeAtlasTexture(device: device, pixelFormat: .r8Unorm, size: monoSize)
        self.colorTexture = Self.makeAtlasTexture(device: device, pixelFormat: .bgra8Unorm, size: colorSize)

        let (loadedFonts, loadedMetrics) = Self.buildFontsAndMetrics(pointSize: fontSize, scale: scale)
        self.fonts = loadedFonts
        self.metrics = loadedMetrics
        self.cache.reserveCapacity(1024)
    }

    func updateFont(pointSize: CGFloat, scale: CGFloat) -> Bool {
        let clampedSize = min(28, max(9, pointSize))
        let clampedScale = max(1, scale)
        guard abs(metrics.pointSize - clampedSize) > 0.05 || abs(metrics.scale - clampedScale) > 0.05 else {
            return false
        }
        let (loadedFonts, loadedMetrics) = Self.buildFontsAndMetrics(pointSize: clampedSize, scale: clampedScale)
        self.fonts = loadedFonts
        self.metrics = loadedMetrics
        resetAtlases()
        return true
    }

    func entry(forScalar scalar: UInt32, grapheme: String?, bold: Bool, italic: Bool, cellSpan: Int) -> TerminalAtlasEntry? {
        let styleBits: UInt8 = (bold ? 1 : 0) | (italic ? 2 : 0)
        let key = GlyphKey(
            scalar: grapheme == nil ? scalar : 0,
            graphemeHash: grapheme.map { Self.fnv1a($0) } ?? 0,
            styleBits: styleBits
        )
        if let cached = cache[key] {
            return cached
        }
        let text: String
        if let grapheme {
            text = grapheme
        } else if let s = Unicode.Scalar(scalar) {
            text = String(s)
        } else {
            return nil
        }
        guard let built = rasterize(text: text, styleBits: styleBits, cellSpan: cellSpan) else {
            return nil
        }
        cache[key] = built
        return built
    }

    private static func makeAtlasTexture(device: MTLDevice, pixelFormat: MTLPixelFormat, size: Int) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: size,
            height: size,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)!
    }

    private func resetAtlases() {
        generation &+= 1
        cache.removeAll(keepingCapacity: true)
        monoPacker.reset()
        colorPacker.reset()
        monoTexture = Self.makeAtlasTexture(device: device, pixelFormat: .r8Unorm, size: monoSize)
        colorTexture = Self.makeAtlasTexture(device: device, pixelFormat: .bgra8Unorm, size: colorSize)
    }

    private func rasterize(text: String, styleBits: UInt8, cellSpan: Int) -> TerminalAtlasEntry? {
        let baseFont = fonts[Int(styleBits)]
        let resolvedFont = Self.resolveFont(for: text, baseFont: baseFont)
        let isColor = CTFontGetSymbolicTraits(resolvedFont).contains(.traitColorGlyphs)

        var attributes: [CFString: Any] = [kCTFontAttributeName: resolvedFont]
        if !isColor {
            attributes[kCTForegroundColorFromContextAttributeName] = kCFBooleanTrue
        }
        let attrString = CFAttributedStringCreate(
            nil,
            text as CFString,
            attributes as CFDictionary
        )!
        let line = CTLineCreateWithAttributedString(attrString)
        let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds, .useOpticalBounds])

        let pad = 2
        let maxW = max(8, Int(ceil(metrics.cellWidthPx * Float(max(1, cellSpan)) * 1.6)))
        let maxH = max(8, Int(ceil(metrics.cellHeightPx * 1.6)))

        let rawW = Int(ceil(bounds.width)) + pad * 2
        let rawH = Int(ceil(bounds.height)) + pad * 2
        if rawW <= pad * 2 || rawH <= pad * 2 {
            // Whitespace or zero-ink glyph.
            return TerminalAtlasEntry(uvX: 0, uvY: 0, uvW: 0, uvH: 0, bearingX: 0, bearingY: 0, pixelW: 0, pixelH: 0, isColor: false)
        }

        let pxW = min(maxW, rawW)
        let pxH = min(maxH, rawH)
        let boxLeft = floor(bounds.origin.x) - CGFloat(pad)
        let boxTop = ceil(bounds.origin.y + bounds.size.height) + CGFloat(pad)
        let boxBottom = boxTop - CGFloat(pxH)

        if isColor {
            let allocated = colorPacker.allocate(w: pxW, h: pxH) ?? {
                resetAtlases()
                return colorPacker.allocate(w: pxW, h: pxH)
            }()
            guard let pos = allocated else { return nil }
            let bytesPerRow = pxW * 4
            var pixels = [UInt8](repeating: 0, count: pxH * bytesPerRow)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(
                data: &pixels,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return nil }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.textPosition = CGPoint(x: -boxLeft, y: -boxBottom)
            CTLineDraw(line, ctx)

            colorTexture.replace(
                region: MTLRegionMake2D(pos.x, pos.y, pxW, pxH),
                mipmapLevel: 0,
                withBytes: pixels,
                bytesPerRow: bytesPerRow
            )

            return TerminalAtlasEntry(
                uvX: Float(pos.x),
                uvY: Float(pos.y),
                uvW: Float(pxW),
                uvH: Float(pxH),
                bearingX: Float(boxLeft),
                bearingY: metrics.ascentPx - Float(boxTop),
                pixelW: Float(pxW),
                pixelH: Float(pxH),
                isColor: true
            )
        } else {
            let allocated = monoPacker.allocate(w: pxW, h: pxH) ?? {
                resetAtlases()
                return monoPacker.allocate(w: pxW, h: pxH)
            }()
            guard let pos = allocated else { return nil }
            var pixels = [UInt8](repeating: 0, count: pxH * pxW)
            let graySpace = CGColorSpaceCreateDeviceGray()
            guard let ctx = CGContext(
                data: &pixels,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: pxW,
                space: graySpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return nil }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(false)
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.textPosition = CGPoint(x: -boxLeft, y: -boxBottom)
            CTLineDraw(line, ctx)

            monoTexture.replace(
                region: MTLRegionMake2D(pos.x, pos.y, pxW, pxH),
                mipmapLevel: 0,
                withBytes: pixels,
                bytesPerRow: pxW
            )

            return TerminalAtlasEntry(
                uvX: Float(pos.x),
                uvY: Float(pos.y),
                uvW: Float(pxW),
                uvH: Float(pxH),
                bearingX: Float(boxLeft),
                bearingY: metrics.ascentPx - Float(boxTop),
                pixelW: Float(pxW),
                pixelH: Float(pxH),
                isColor: false
            )
        }
    }

    private static func resolveFont(for text: String, baseFont: CTFont) -> CTFont {
        let cfText = text as CFString
        let length = CFStringGetLength(cfText)
        guard length > 0 else { return baseFont }
        var chars = [UniChar](repeating: 0, count: length)
        CFStringGetCharacters(cfText, CFRange(location: 0, length: length), &chars)
        var glyphs = [CGGlyph](repeating: 0, count: length)
        if CTFontGetGlyphsForCharacters(baseFont, &chars, &glyphs, length) {
            return baseFont
        }
        return CTFontCreateForString(baseFont, cfText, CFRange(location: 0, length: length))
    }

    private static func buildFontsAndMetrics(pointSize: CGFloat, scale: CGFloat) -> ([CTFont], TerminalCellMetrics) {
        let pxSize = pointSize * scale
        let nsRegular = NSFont.monospacedSystemFont(ofSize: pxSize, weight: .regular)
        let nsBold = NSFont.monospacedSystemFont(ofSize: pxSize, weight: .semibold)

        let regular = nsRegular as CTFont
        let bold = nsBold as CTFont
        let italic = CTFontCreateCopyWithSymbolicTraits(regular, 0, nil, .traitItalic, .traitItalic) ?? regular
        let boldItalic = CTFontCreateCopyWithSymbolicTraits(bold, 0, nil, .traitItalic, .traitItalic) ?? bold

        var mGlyph: CGGlyph = 0
        var mChar: UniChar = 0x004D // 'M'
        CTFontGetGlyphsForCharacters(regular, &mChar, &mGlyph, 1)
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(regular, .horizontal, &mGlyph, &advance, 1)

        let ascent = CTFontGetAscent(regular)
        let descent = CTFontGetDescent(regular)
        let leading = CTFontGetLeading(regular)

        let cellWidthPx = Float(max(4, ceil(advance.width)))
        let rawHeightPx = ceil(ascent + descent + max(leading, pxSize * 0.14))
        let cellHeightPx = Float(max(8, rawHeightPx))
        let ascentPx = Float(ceil(ascent + (rawHeightPx - (ascent + descent)) * 0.45))

        let metrics = TerminalCellMetrics(
            pointSize: pointSize,
            scale: scale,
            cellWidthPt: CGFloat(cellWidthPx) / scale,
            cellHeightPt: CGFloat(cellHeightPx) / scale,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx,
            ascentPx: ascentPx,
            underlineOffsetPx: ascentPx + Float(max(2, ceil(descent * 0.35))),
            underlineThicknessPx: Float(max(1, round(scale)))
        )
        return ([regular, bold, italic, boldItalic], metrics)
    }

    private static func fnv1a(_ string: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }
}
#endif
