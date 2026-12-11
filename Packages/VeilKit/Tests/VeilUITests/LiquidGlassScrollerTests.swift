#if canImport(AppKit)
import AppKit
import SwiftUI
import Testing
@testable import VeilUI

@Suite(.serialized)
struct LiquidGlassScrollerTests {
    @MainActor
    @Test func installIsIdempotentPreservesExistingVolatileArgsAndForcesOverlay() {
        var existing = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        existing["VeilTestCustomFlag"] = "enabled"
        UserDefaults.standard.setVolatileDomain(existing, forName: UserDefaults.argumentDomain)

        VeilScrollbars.install()
        VeilScrollbars.install()

        let after = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        #expect(after["VeilTestCustomFlag"] as? String == "enabled")
        #expect(after["AppleShowScrollBars"] as? String == "WhenScrolling")
        #expect(NSScroller.preferredScrollerStyle == .overlay)
    }

    @MainActor
    @Test func paletteProgressionAndAccessibilityBoost() {
        for isDark in [false, true] {
            let resting = LiquidGlassScrollerPalette.resolve(isDark: isDark, state: .resting, increasedContrast: false, reduceTransparency: false)
            let expanded = LiquidGlassScrollerPalette.resolve(isDark: isDark, state: .expanded, increasedContrast: false, reduceTransparency: false)
            let dragging = LiquidGlassScrollerPalette.resolve(isDark: isDark, state: .dragging, increasedContrast: false, reduceTransparency: false)

            #expect(resting.knobLeading.alphaComponent < expanded.knobLeading.alphaComponent)
            #expect(expanded.knobLeading.alphaComponent < dragging.knobLeading.alphaComponent)
            #expect(resting.knobMid.alphaComponent < expanded.knobMid.alphaComponent)
            #expect(expanded.knobMid.alphaComponent < dragging.knobMid.alphaComponent)
            #expect(resting.rimHighlight.alphaComponent < expanded.rimHighlight.alphaComponent)
            #expect(expanded.rimHighlight.alphaComponent < dragging.rimHighlight.alphaComponent)

            let boostedContrast = LiquidGlassScrollerPalette.resolve(isDark: isDark, state: .resting, increasedContrast: true, reduceTransparency: false)
            let boostedTransparency = LiquidGlassScrollerPalette.resolve(isDark: isDark, state: .resting, increasedContrast: false, reduceTransparency: true)
            #expect(boostedContrast.knobMid.alphaComponent > resting.knobMid.alphaComponent)
            #expect(boostedContrast.outerHairline.alphaComponent > resting.outerHairline.alphaComponent)
            #expect(boostedTransparency.knobMid.alphaComponent > resting.knobMid.alphaComponent)
        }

        let darkResting = LiquidGlassScrollerPalette.resolve(isDark: true, state: .resting, increasedContrast: false, reduceTransparency: false)
        let lightResting = LiquidGlassScrollerPalette.resolve(isDark: false, state: .resting, increasedContrast: false, reduceTransparency: false)
        #expect(darkResting.knobMid.redComponent != lightResting.knobMid.redComponent)
    }

    @MainActor
    @Test func swiftUIScrollViewsAreOverlayAutoHiddenAndGlassStyled() async throws {
        _ = NSApplication.shared
        VeilScrollbars.install()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 540),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = VStack(spacing: 8) {
            ScrollView {
                VStack { ForEach(0..<100, id: \.self) { i in Text("Row \(i)").frame(maxWidth: .infinity) } }
            }
            .frame(height: 120)

            ScrollView(.horizontal) {
                HStack { ForEach(0..<40, id: \.self) { i in Text("Col \(i)").padding() } }
            }
            .frame(height: 60)

            ScrollView {
                VStack { ForEach(0..<40, id: \.self) { i in Text("Hidden \(i)") } }
            }
            .scrollIndicators(.never)
            .frame(height: 60)

            TextEditor(text: .constant(String(repeating: "Line\n", count: 30)))
                .frame(height: 100)

            Form {
                Section("Settings") {
                    ForEach(0..<20, id: \.self) { i in Text("Item \(i)") }
                }
            }
            .formStyle(.grouped)
            .frame(height: 120)
        }

        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 540)
        window.contentView = hosting
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        let scrollViews = collectScrollViews(in: hosting)
        #expect(scrollViews.count >= 4)

        var verticalGlassCount = 0
        var horizontalGlassCount = 0
        var optOutScrollViewCount = 0

        for sv in scrollViews {
            #expect(sv.scrollerStyle == .overlay)
            #expect(sv.autohidesScrollers == true)

            sv.scrollerStyle = .legacy
            #expect(sv.scrollerStyle == .overlay)

            if sv.hasVerticalScroller {
                let v = sv.verticalScroller
                #expect(v is LiquidGlassScroller)
                verticalGlassCount += 1
                let opacities = v?.layer?.sublayers?.map(\.opacity) ?? []
                for opacity in opacities {
                    #expect(opacity == 0.0)
                }
            }
            if sv.hasHorizontalScroller {
                let h = sv.horizontalScroller
                #expect(h is LiquidGlassScroller)
                horizontalGlassCount += 1
                let opacities = h?.layer?.sublayers?.map(\.opacity) ?? []
                for opacity in opacities {
                    #expect(opacity == 0.0)
                }
            }
            if !sv.hasVerticalScroller && !sv.hasHorizontalScroller {
                optOutScrollViewCount += 1
            }
        }

        #expect(verticalGlassCount >= 3)
        #expect(horizontalGlassCount >= 1)
        #expect(optOutScrollViewCount >= 1)
    }

    @MainActor
    @Test func drawKnobAndSlotRenderNonTransparentPixelsInBothAppearancesAndOrientations() {
        for appearanceName: NSAppearance.Name in [.aqua, .darkAqua] {
            let appearance = NSAppearance(named: appearanceName)
            for isHorizontal in [false, true] {
                let frame = isHorizontal
                    ? NSRect(x: 0, y: 0, width: 160, height: 17)
                    : NSRect(x: 0, y: 0, width: 17, height: 160)
                let scroller = LiquidGlassScroller(frame: frame)
                scroller.scrollerStyle = .overlay
                scroller.appearance = appearance
                scroller.floatValue = 0.35
                scroller.knobProportion = 0.3

                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(frame.width),
                    pixelsHigh: Int(frame.height),
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )!
                let bitmapContext = NSGraphicsContext(bitmapImageRep: rep)!
                let cgContext = bitmapContext.cgContext
                cgContext.translateBy(x: 0, y: frame.height)
                cgContext.scaleBy(x: 1, y: -1)
                let flippedContext = NSGraphicsContext(cgContext: cgContext, flipped: true)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = flippedContext

                let slotRect = scroller.rect(for: .knobSlot)
                scroller.drawKnobSlot(in: slotRect, highlight: false)
                scroller.drawKnob()

                NSGraphicsContext.restoreGraphicsState()

                let knobRect = scroller.rect(for: .knob)
                #expect(!knobRect.isEmpty)
                let sampleX = min(max(Int(knobRect.midX), 0), Int(frame.width) - 1)
                let sampleY = min(max(Int(knobRect.midY), 0), Int(frame.height) - 1)
                let color = rep.colorAt(x: sampleX, y: sampleY)
                #expect((color?.alphaComponent ?? 0) > 0.05)
            }
        }
    }

    @MainActor
    private func collectScrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let scrollView = view as? NSScrollView {
            result.append(scrollView)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectScrollViews(in: subview))
        }
        return result
    }
}
#endif
