#if os(macOS)
import AppKit
import Foundation
import Metal
import QuartzCore
import VeilClientRuntime

struct TerminalRenderState {
    var scrollOffset: Int = 0
    var selection: TerminalSelection?
    var searchMatches: [TerminalSearchMatch] = []
    var currentSearchIndex: Int = -1
    var hoveredLinkRange: (row: Int, startCol: Int, endCol: Int)?
    var isFocused: Bool = false
    var cursorBlinkOn: Bool = true
    var markedText: String = ""
}

/// Triple-buffered Metal 2-pass instanced renderer for the terminal grid.
/// Builds background/decoration quads and glyph atlas quads directly from the
/// lock-guarded emulator grid into unified shared-memory MTLBuffers.
final class TerminalMetalRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let atlas: TerminalGlyphAtlas

    private let bgPipeline: MTLRenderPipelineState
    private let glyphPipeline: MTLRenderPipelineState
    private let colorGlyphPipeline: MTLRenderPipelineState

    private let maxInFlight = 3
    private let frameSemaphore = DispatchSemaphore(value: 3)
    private var frameIndex = 0
    private var bgBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var bgCapacities: [Int] = [0, 0, 0]
    private var monoBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var monoCapacities: [Int] = [0, 0, 0]
    private var colorBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var colorCapacities: [Int] = [0, 0, 0]

    private var bgStaging: [TerminalQuadInstance] = []
    private var monoStaging: [TerminalQuadInstance] = []
    private var colorStaging: [TerminalQuadInstance] = []

    private var lastFrameTick = ContinuousClock.now
    private var smoothedFPS: Double = 0

    let paddingXPt: CGFloat = 8
    let paddingYPt: CGFloat = 6

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.atlas = TerminalGlyphAtlas(device: device, fontSize: 13, scale: 2)
        do {
            let pipes = try TerminalMetalShaders.makePipelines(device: device, pixelFormat: .bgra8Unorm)
            self.bgPipeline = pipes.bg
            self.glyphPipeline = pipes.glyph
            self.colorGlyphPipeline = pipes.colorGlyph
        } catch {
            return nil
        }
        bgStaging.reserveCapacity(4096)
        monoStaging.reserveCapacity(4096)
        colorStaging.reserveCapacity(128)
    }

    func cellGridSize(forBoundsPt bounds: CGSize) -> (rows: Int, cols: Int) {
        let m = atlas.metrics
        let usableW = max(16, bounds.width - paddingXPt * 2)
        let usableH = max(16, bounds.height - paddingYPt * 2)
        let cols = max(2, min(500, Int(floor(usableW / max(4, m.cellWidthPt)))))
        let rows = max(1, min(500, Int(floor(usableH / max(8, m.cellHeightPt)))))
        return (rows, cols)
    }

    func draw(
        layer: CAMetalLayer,
        session: TerminalSession,
        renderState: TerminalRenderState
    ) {
        let drawableSize = layer.drawableSize
        guard drawableSize.width > 1, drawableSize.height > 1 else { return }

        // Avoid blocking the main thread indefinitely if GPU stalls.
        guard frameSemaphore.wait(timeout: .now() + .milliseconds(32)) == .success else { return }
        let drawStart = ContinuousClock.now
        let slot = frameIndex % maxInFlight
        frameIndex &+= 1

        let scale = max(1, layer.contentsScale)
        let padXPx = Float(round(paddingXPt * scale))
        let padYPx = Float(round(paddingYPt * scale))
        let metrics = atlas.metrics
        let cw = metrics.cellWidthPx
        let ch = metrics.cellHeightPx

        bgStaging.removeAll(keepingCapacity: true)
        monoStaging.removeAll(keepingCapacity: true)
        colorStaging.removeAll(keepingCapacity: true)

        var bgClearColor = MTLClearColor(red: 0.094, green: 0.094, blue: 0.094, alpha: 1.0)
        var isLightMode: UInt32 = 0

        session.withEmulator { emu in
            for attempt in 0..<2 {
                if attempt > 0 {
                    bgStaging.removeAll(keepingCapacity: true)
                    monoStaging.removeAll(keepingCapacity: true)
                    colorStaging.removeAll(keepingCapacity: true)
                }
                let startGen = atlas.generation
                let palette = emu.palette
            isLightMode = palette.isDark ? 0 : 1
            let bg = palette.background
            bgClearColor = MTLClearColor(
                red: Double(bg.r) / 255.0,
                green: Double(bg.g) / 255.0,
                blue: Double(bg.b) / 255.0,
                alpha: 1.0
            )

            let grid = emu.activeGrid
            let visRows = grid.rows
            let visCols = grid.cols
            let scrollback = grid.scrollbackCount
            let clampedOffset = min(scrollback, max(0, renderState.scrollOffset))
            let startAbsRow = scrollback - clampedOffset

            let selStart = renderState.selection?.start
            let selEnd = renderState.selection?.end
            let hasSel = renderState.selection.map { !$0.isEmpty } ?? false

            // Index search matches visible in viewport for O(1) lookup per row.
            var matchesByRow: [Int: [(idx: Int, match: TerminalSearchMatch)]] = [:]
            if !renderState.searchMatches.isEmpty {
                let endAbsRow = startAbsRow + visRows - 1
                for (idx, m) in renderState.searchMatches.enumerated() where m.row >= startAbsRow && m.row <= endAbsRow {
                    matchesByRow[m.row, default: []].append((idx, m))
                }
            }

            let selColor = SIMD4<Float>(palette.selection.0, palette.selection.1, palette.selection.2, palette.selection.3)
            let matchColor = SIMD4<Float>(0.90, 0.72, 0.20, palette.isDark ? 0.28 : 0.34)
            let activeMatchColor = SIMD4<Float>(0.95, 0.56, 0.16, palette.isDark ? 0.52 : 0.48)

            for screenRow in 0..<visRows {
                let absRow = startAbsRow + screenRow
                guard absRow >= 0 && absRow < grid.totalLines else { continue }
                let line = grid.line(atAbsoluteRow: absRow)
                let yPx = padYPx + Float(screenRow) * ch
                let rowMatches = matchesByRow[absRow]

                var col = 0
                while col < min(visCols, line.cells.count) {
                    let cell = line.cells[col]
                    if cell.isWideContinuation {
                        col += 1
                        continue
                    }
                    let span = cell.isWide ? 2 : 1
                    let xPx = padXPx + Float(col) * cw
                    let quadW = cw * Float(span)

                    let flags = cell.flagSet
                    let inverse = flags.contains(.inverse)
                    let bold = flags.contains(.bold)
                    let dim = flags.contains(.dim)
                    let hidden = flags.contains(.hidden)
                    let italic = flags.contains(.italic)

                    var fgRGB = palette.resolve(cell.fg, isForeground: true, bold: bold)
                    var bgRGB = palette.resolve(cell.bg, isForeground: false)
                    if inverse {
                        swap(&fgRGB, &bgRGB)
                    }

                    // 1. Non-default cell background
                    if bgRGB != palette.background {
                        let c = SIMD4<Float>(Float(bgRGB.r) / 255, Float(bgRGB.g) / 255, Float(bgRGB.b) / 255, 1.0)
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(xPx, yPx),
                            size: SIMD2(quadW, ch),
                            uvPos: .zero,
                            uvSize: .zero,
                            color: c
                        ))
                    }

                    // 2. Search highlight
                    if let rowMatches {
                        for (mIdx, m) in rowMatches where col >= m.col && col < m.col + m.length {
                            bgStaging.append(TerminalQuadInstance(
                                pos: SIMD2(xPx, yPx),
                                size: SIMD2(quadW, ch),
                                uvPos: .zero,
                                uvSize: .zero,
                                color: mIdx == renderState.currentSearchIndex ? activeMatchColor : matchColor
                            ))
                            break
                        }
                    }

                    // 3. Selection highlight
                    if hasSel, let s = selStart, let e = selEnd {
                        let inSel: Bool
                        if absRow < s.row || absRow > e.row {
                            inSel = false
                        } else if s.row == e.row {
                            inSel = col >= s.col && col <= e.col
                        } else if absRow == s.row {
                            inSel = col >= s.col
                        } else if absRow == e.row {
                            inSel = col <= e.col
                        } else {
                            inSel = true
                        }
                        if inSel {
                            bgStaging.append(TerminalQuadInstance(
                                pos: SIMD2(xPx, yPx),
                                size: SIMD2(quadW, ch),
                                uvPos: .zero,
                                uvSize: .zero,
                                color: selColor
                            ))
                        }
                    }

                    var fgVec = SIMD4<Float>(
                        Float(fgRGB.r) / 255,
                        Float(fgRGB.g) / 255,
                        Float(fgRGB.b) / 255,
                        dim ? 0.60 : 1.0
                    )
                    if hidden { fgVec.w = 0 }

                    // 4. Underlines & strikethrough
                    let hoverLink = renderState.hoveredLinkRange.map {
                        absRow == $0.row && col >= $0.startCol && col <= $0.endCol
                    } ?? false
                    if flags.contains(.curlyUnderline) {
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(xPx, yPx + metrics.underlineOffsetPx - 1),
                            size: SIMD2(quadW, max(3, metrics.underlineThicknessPx * 2.5)),
                            uvPos: SIMD2(-1, 0),
                            uvSize: SIMD2(Float(span) * 2.0, 0),
                            color: fgVec
                        ))
                    } else if flags.contains(.doubleUnderline) {
                        let t = metrics.underlineThicknessPx
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(xPx, yPx + metrics.underlineOffsetPx - t),
                            size: SIMD2(quadW, t),
                            uvPos: .zero, uvSize: .zero, color: fgVec
                        ))
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(xPx, yPx + metrics.underlineOffsetPx + t),
                            size: SIMD2(quadW, t),
                            uvPos: .zero, uvSize: .zero, color: fgVec
                        ))
                    } else if flags.contains(.underline) || hoverLink {
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(xPx, yPx + metrics.underlineOffsetPx),
                            size: SIMD2(quadW, metrics.underlineThicknessPx),
                            uvPos: .zero, uvSize: .zero, color: fgVec
                        ))
                    }
                    if flags.contains(.strikethrough) {
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(xPx, yPx + ch * 0.5),
                            size: SIMD2(quadW, metrics.underlineThicknessPx),
                            uvPos: .zero, uvSize: .zero, color: fgVec
                        ))
                    }

                    // 5. Glyph quad
                    if !hidden && (cell.codepoint != 0x20 || cell.hasGrapheme) {
                        let grapheme = cell.hasGrapheme ? line.graphemes?[UInt32(col)] : nil
                        if let entry = atlas.entry(
                            forScalar: cell.codepoint,
                            grapheme: grapheme,
                            bold: bold,
                            italic: italic,
                            cellSpan: span
                        ), entry.pixelW > 0 {
                            let inst = TerminalQuadInstance(
                                pos: SIMD2(xPx + entry.bearingX, yPx + entry.bearingY),
                                size: SIMD2(entry.pixelW, entry.pixelH),
                                uvPos: SIMD2(entry.uvX, entry.uvY),
                                uvSize: SIMD2(entry.uvW, entry.uvH),
                                color: entry.isColor ? SIMD4<Float>(1, 1, 1, dim ? 0.65 : 1.0) : fgVec
                            )
                            if entry.isColor {
                                colorStaging.append(inst)
                            } else {
                                monoStaging.append(inst)
                            }
                        }
                    }

                    col += span
                }
            }

            // 6. Cursor & IME Marked Text
            let cursorAbsRow = grid.absoluteRow(forScreenRow: emu.cursorRow)
            let cursorScreenRow = cursorAbsRow - startAbsRow
            if emu.cursorVisible && (0..<visRows).contains(cursorScreenRow) {
                let cx = padXPx + Float(emu.cursorCol) * cw
                let cy = padYPx + Float(cursorScreenRow) * ch
                let cursorCell = emu.cursorCol < visCols ? grid.line(atScreenRow: emu.cursorRow).cells[emu.cursorCol] : .blank
                let cursorW = cursorCell.isWide ? cw * 2 : cw
                let cRGB = palette.cursor
                let cursorVec = SIMD4<Float>(Float(cRGB.r) / 255, Float(cRGB.g) / 255, Float(cRGB.b) / 255, 0.85)

                if !renderState.markedText.isEmpty {
                    appendMarkedTextOverlay(
                        text: renderState.markedText,
                        xPx: cx,
                        yPx: cy,
                        viewportWidth: Float(drawableSize.width),
                        palette: palette
                    )
                } else if !renderState.isFocused {
                    // Hollow outline block when unfocused
                    let t = max(1.0, Float(round(scale)))
                    bgStaging.append(TerminalQuadInstance(pos: SIMD2(cx, cy), size: SIMD2(cursorW, t), uvPos: .zero, uvSize: .zero, color: cursorVec))
                    bgStaging.append(TerminalQuadInstance(pos: SIMD2(cx, cy + ch - t), size: SIMD2(cursorW, t), uvPos: .zero, uvSize: .zero, color: cursorVec))
                    bgStaging.append(TerminalQuadInstance(pos: SIMD2(cx, cy), size: SIMD2(t, ch), uvPos: .zero, uvSize: .zero, color: cursorVec))
                    bgStaging.append(TerminalQuadInstance(pos: SIMD2(cx + cursorW - t, cy), size: SIMD2(t, ch), uvPos: .zero, uvSize: .zero, color: cursorVec))
                } else if !emu.cursorStyle.isBlinking || renderState.cursorBlinkOn {
                    switch emu.cursorStyle {
                    case .blockBlinking, .blockSteady:
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(cx, cy), size: SIMD2(cursorW, ch),
                            uvPos: .zero, uvSize: .zero, color: SIMD4(cursorVec.x, cursorVec.y, cursorVec.z, 0.42)
                        ))
                    case .underlineBlinking, .underlineSteady:
                        let t = max(2.0, Float(round(scale * 1.5)))
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(cx, cy + ch - t), size: SIMD2(cursorW, t),
                            uvPos: .zero, uvSize: .zero, color: cursorVec
                        ))
                    case .barBlinking, .barSteady:
                        let t = max(2.0, Float(round(scale * 1.5)))
                        bgStaging.append(TerminalQuadInstance(
                            pos: SIMD2(cx, cy), size: SIMD2(t, ch),
                            uvPos: .zero, uvSize: .zero, color: cursorVec
                        ))
                    }
                }
            }
                if atlas.generation == startGen { break }
            }
        }

        guard let drawable = layer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            frameSemaphore.signal()
            return
        }

        let semaphore = frameSemaphore
        commandBuffer.addCompletedHandler { _ in
            semaphore.signal()
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = bgClearColor

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
            commandBuffer.commit()
            return
        }

        let viewport = SIMD2<Float>(Float(drawableSize.width), Float(drawableSize.height))

        // Pass 1: Backgrounds, selection, search matches, underlines, cursor
        if !bgStaging.isEmpty, let bgBuf = upload(&bgBuffers[slot], capacity: &bgCapacities[slot], data: bgStaging) {
            var uniforms = TerminalUniforms(viewportSize: viewport, atlasSize: SIMD2(1, 1), isLightMode: isLightMode)
            encoder.setRenderPipelineState(bgPipeline)
            encoder.setVertexBuffer(bgBuf, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: bgStaging.count)
        }

        // Pass 2a: Monochrome text glyphs
        if !monoStaging.isEmpty, let monoBuf = upload(&monoBuffers[slot], capacity: &monoCapacities[slot], data: monoStaging) {
            var uniforms = TerminalUniforms(
                viewportSize: viewport,
                atlasSize: SIMD2(Float(atlas.monoSize), Float(atlas.monoSize)),
                isLightMode: isLightMode
            )
            encoder.setRenderPipelineState(glyphPipeline)
            encoder.setVertexBuffer(monoBuf, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<TerminalUniforms>.stride, index: 1)
            encoder.setFragmentTexture(atlas.monoTexture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: monoStaging.count)
        }

        // Pass 2b: Color emoji glyphs
        if !colorStaging.isEmpty, let colorBuf = upload(&colorBuffers[slot], capacity: &colorCapacities[slot], data: colorStaging) {
            var uniforms = TerminalUniforms(
                viewportSize: viewport,
                atlasSize: SIMD2(Float(atlas.colorSize), Float(atlas.colorSize)),
                isLightMode: isLightMode
            )
            encoder.setRenderPipelineState(colorGlyphPipeline)
            encoder.setVertexBuffer(colorBuf, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalUniforms>.stride, index: 1)
            encoder.setFragmentTexture(atlas.colorTexture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: colorStaging.count)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()

        let now = ContinuousClock.now
        let dt = lastFrameTick.duration(to: now)
        lastFrameTick = now
        let dtSec = Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18
        if dtSec > 0 && dtSec < 0.5 {
            let instantFPS = 1.0 / dtSec
            smoothedFPS = smoothedFPS == 0 ? instantFPS : (smoothedFPS * 0.8 + instantFPS * 0.2)
        }
        let frameDur = drawStart.duration(to: now)
        let frameMs = Double(frameDur.components.seconds) * 1000.0 + Double(frameDur.components.attoseconds) / 1e15
        session.recordRenderStats(fps: smoothedFPS, frameMs: frameMs)
    }

    private func appendMarkedTextOverlay(
        text: String,
        xPx: Float,
        yPx: Float,
        viewportWidth: Float,
        palette: TerminalPalette
    ) {
        let m = atlas.metrics
        let cw = m.cellWidthPx
        let ch = m.cellHeightPx
        var totalSpan = 0
        for scalar in text.unicodeScalars {
            totalSpan += max(1, UnicodeWidth.cellWidth(of: scalar))
        }
        let overlayW = Float(max(1, totalSpan)) * cw
        let clampedX = max(0, min(xPx, max(0, viewportWidth - overlayW - 4)))
        let bg = palette.isDark ? SIMD4<Float>(0.18, 0.22, 0.30, 0.96) : SIMD4<Float>(0.90, 0.94, 1.0, 0.96)
        let fg = SIMD4<Float>(
            Float(palette.foreground.r) / 255,
            Float(palette.foreground.g) / 255,
            Float(palette.foreground.b) / 255,
            1.0
        )
        let underline = SIMD4<Float>(
            Float(palette.cursor.r) / 255,
            Float(palette.cursor.g) / 255,
            Float(palette.cursor.b) / 255,
            1.0
        )
        bgStaging.append(TerminalQuadInstance(pos: SIMD2(clampedX, yPx), size: SIMD2(overlayW, ch), uvPos: .zero, uvSize: .zero, color: bg))
        bgStaging.append(TerminalQuadInstance(
            pos: SIMD2(clampedX, yPx + m.underlineOffsetPx),
            size: SIMD2(overlayW, max(2, m.underlineThicknessPx * 1.5)),
            uvPos: .zero, uvSize: .zero, color: underline
        ))

        var cursorX = clampedX
        for chStr in text {
            let s = String(chStr)
            let span = s.unicodeScalars.first.map { UnicodeWidth.cellWidth(of: $0) == 2 ? 2 : 1 } ?? 1
            if let entry = atlas.entry(forScalar: s.unicodeScalars.first?.value ?? 0x20, grapheme: s.unicodeScalars.count > 1 ? s : nil, bold: false, italic: false, cellSpan: span),
               entry.pixelW > 0 {
                let inst = TerminalQuadInstance(
                    pos: SIMD2(cursorX + entry.bearingX, yPx + entry.bearingY),
                    size: SIMD2(entry.pixelW, entry.pixelH),
                    uvPos: SIMD2(entry.uvX, entry.uvY),
                    uvSize: SIMD2(entry.uvW, entry.uvH),
                    color: entry.isColor ? SIMD4<Float>(1, 1, 1, 1) : fg
                )
                if entry.isColor { colorStaging.append(inst) } else { monoStaging.append(inst) }
            }
            cursorX += Float(span) * cw
        }
    }

    private func upload(_ buffer: inout MTLBuffer?, capacity: inout Int, data: [TerminalQuadInstance]) -> MTLBuffer? {
        let needed = data.count
        if buffer == nil || capacity < needed {
            let nextCap = max(256, needed.nextPowerOfTwo())
            let bytes = nextCap * MemoryLayout<TerminalQuadInstance>.stride
            buffer = device.makeBuffer(length: bytes, options: [.storageModeShared])
            capacity = nextCap
        }
        guard let buf = buffer else { return nil }
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(buf.contents(), base, raw.count)
            }
        }
        return buf
    }
}

private extension Int {
    func nextPowerOfTwo() -> Int {
        var v = self - 1
        v |= v >> 1
        v |= v >> 2
        v |= v >> 4
        v |= v >> 8
        v |= v >> 16
        return v + 1
    }
}
#endif
