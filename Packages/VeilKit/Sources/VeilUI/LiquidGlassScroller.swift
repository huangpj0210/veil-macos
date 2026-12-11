#if canImport(AppKit)
import AppKit
import ObjectiveC.runtime

/// Resolved colors for `LiquidGlassScroller` across appearance, interaction,
/// and accessibility modes.
struct LiquidGlassScrollerPalette: Sendable {
    enum InteractionState: Sendable {
        case resting
        case expanded
        case dragging
    }

    let knobLeading: NSColor
    let knobMid: NSColor
    let knobTrailing: NSColor
    let rimHighlight: NSColor
    let rimShadow: NSColor
    let outerHairline: NSColor
    let slotFill: NSColor
    let slotBorder: NSColor

    static func resolve(
        isDark: Bool,
        state: InteractionState,
        increasedContrast: Bool,
        reduceTransparency: Bool
    ) -> LiquidGlassScrollerPalette {
        let boostContrast = increasedContrast || reduceTransparency
        let bodyAlphaBoost: CGFloat = boostContrast ? 0.26 : 0.0
        let hairlineAlphaBoost: CGFloat = boostContrast ? 0.22 : 0.0

        func clampedAlpha(_ alpha: CGFloat, boost: CGFloat, maxValue: CGFloat) -> CGFloat {
            min(maxValue, alpha + boost)
        }

        if isDark {
            let leadingAlpha: CGFloat
            let midAlpha: CGFloat
            let trailingAlpha: CGFloat
            let rimHighlightAlpha: CGFloat
            let rimShadowAlpha: CGFloat
            let hairlineAlpha: CGFloat

            switch state {
            case .resting:
                leadingAlpha = 0.36
                midAlpha = 0.22
                trailingAlpha = 0.30
                rimHighlightAlpha = 0.46
                rimShadowAlpha = 0.16
                hairlineAlpha = 0.24
            case .expanded:
                leadingAlpha = 0.46
                midAlpha = 0.30
                trailingAlpha = 0.38
                rimHighlightAlpha = 0.58
                rimShadowAlpha = 0.24
                hairlineAlpha = 0.28
            case .dragging:
                leadingAlpha = 0.58
                midAlpha = 0.42
                trailingAlpha = 0.50
                rimHighlightAlpha = 0.68
                rimShadowAlpha = 0.34
                hairlineAlpha = 0.32
            }

            return LiquidGlassScrollerPalette(
                knobLeading: NSColor(srgbRed: 0.88, green: 0.93, blue: 1.00, alpha: clampedAlpha(leadingAlpha, boost: bodyAlphaBoost, maxValue: 0.85)),
                knobMid: NSColor(srgbRed: 0.76, green: 0.84, blue: 0.96, alpha: clampedAlpha(midAlpha, boost: bodyAlphaBoost, maxValue: 0.85)),
                knobTrailing: NSColor(srgbRed: 0.84, green: 0.90, blue: 1.00, alpha: clampedAlpha(trailingAlpha, boost: bodyAlphaBoost, maxValue: 0.85)),
                rimHighlight: NSColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: rimHighlightAlpha),
                rimShadow: NSColor(srgbRed: 0.78, green: 0.87, blue: 1.00, alpha: rimShadowAlpha),
                outerHairline: NSColor(srgbRed: 0.00, green: 0.00, blue: 0.00, alpha: clampedAlpha(hairlineAlpha, boost: hairlineAlphaBoost, maxValue: 0.65)),
                slotFill: NSColor(srgbRed: 0.84, green: 0.90, blue: 1.00, alpha: 0.09),
                slotBorder: NSColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: 0.14)
            )
        } else {
            let leadingColor: NSColor
            let midColor: NSColor
            let trailingColor: NSColor
            let rimHighlightAlpha: CGFloat
            let rimShadowAlpha: CGFloat
            let hairlineAlpha: CGFloat

            switch state {
            case .resting:
                leadingColor = NSColor(srgbRed: 0.48, green: 0.55, blue: 0.66, alpha: clampedAlpha(0.24, boost: bodyAlphaBoost, maxValue: 0.85))
                midColor = NSColor(srgbRed: 0.34, green: 0.41, blue: 0.52, alpha: clampedAlpha(0.34, boost: bodyAlphaBoost, maxValue: 0.85))
                trailingColor = NSColor(srgbRed: 0.42, green: 0.49, blue: 0.60, alpha: clampedAlpha(0.28, boost: bodyAlphaBoost, maxValue: 0.85))
                rimHighlightAlpha = 0.68
                rimShadowAlpha = 0.20
                hairlineAlpha = 0.16
            case .expanded:
                leadingColor = NSColor(srgbRed: 0.44, green: 0.52, blue: 0.64, alpha: clampedAlpha(0.34, boost: bodyAlphaBoost, maxValue: 0.85))
                midColor = NSColor(srgbRed: 0.30, green: 0.37, blue: 0.48, alpha: clampedAlpha(0.44, boost: bodyAlphaBoost, maxValue: 0.85))
                trailingColor = NSColor(srgbRed: 0.38, green: 0.45, blue: 0.57, alpha: clampedAlpha(0.38, boost: bodyAlphaBoost, maxValue: 0.85))
                rimHighlightAlpha = 0.74
                rimShadowAlpha = 0.26
                hairlineAlpha = 0.22
            case .dragging:
                leadingColor = NSColor(srgbRed: 0.38, green: 0.46, blue: 0.58, alpha: clampedAlpha(0.46, boost: bodyAlphaBoost, maxValue: 0.85))
                midColor = NSColor(srgbRed: 0.24, green: 0.31, blue: 0.43, alpha: clampedAlpha(0.56, boost: bodyAlphaBoost, maxValue: 0.85))
                trailingColor = NSColor(srgbRed: 0.32, green: 0.40, blue: 0.52, alpha: clampedAlpha(0.50, boost: bodyAlphaBoost, maxValue: 0.85))
                rimHighlightAlpha = 0.78
                rimShadowAlpha = 0.34
                hairlineAlpha = 0.28
            }

            return LiquidGlassScrollerPalette(
                knobLeading: leadingColor,
                knobMid: midColor,
                knobTrailing: trailingColor,
                rimHighlight: NSColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: rimHighlightAlpha),
                rimShadow: NSColor(srgbRed: 0.24, green: 0.31, blue: 0.44, alpha: rimShadowAlpha),
                outerHairline: NSColor(srgbRed: 0.22, green: 0.29, blue: 0.40, alpha: clampedAlpha(hairlineAlpha, boost: hairlineAlphaBoost, maxValue: 0.65)),
                slotFill: NSColor(srgbRed: 0.32, green: 0.40, blue: 0.54, alpha: 0.07),
                slotBorder: NSColor(srgbRed: 0.28, green: 0.36, blue: 0.50, alpha: 0.12)
            )
        }
    }
}

/// An overlay-compatible `NSScroller` that renders a cool translucent Liquid Glass
/// capsule with specular rim highlights and a whisper-subtle rollover track.
public final class LiquidGlassScroller: NSScroller {
    private var isDraggingKnob = false

    override public class var isCompatibleWithOverlayScrollers: Bool { true }

    override public func mouseDown(with event: NSEvent) {
        isDraggingKnob = true
        invalidateLayers()
        super.mouseDown(with: event)
        isDraggingKnob = false
        invalidateLayers()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateLayers()
    }

    func invalidateLayers() {
        needsDisplay = true
        layer?.sublayers?.forEach { $0.setNeedsDisplay() }
    }

    override public func drawKnob() {
        let knobRect = rect(for: .knob)
        guard !knobRect.isEmpty, knobRect.width > 0, knobRect.height > 0 else { return }

        let isHorizontal = bounds.width > bounds.height
        let minor = min(knobRect.width, knobRect.height)
        let isExpanded = minor > 7.5
        let state: LiquidGlassScrollerPalette.InteractionState = isDraggingKnob ? .dragging : (isExpanded ? .expanded : .resting)
        let palette = currentPalette(state: state)

        let crossInset: CGFloat = isExpanded ? 1.0 : 0.25
        let majorInset: CGFloat = 0.5
        let dx = isHorizontal ? majorInset : crossInset
        let dy = isHorizontal ? crossInset : majorInset
        let candidate = knobRect.insetBy(dx: dx, dy: dy)
        let pillRect = (candidate.width > 1 && candidate.height > 1) ? candidate : knobRect
        let radius = min(pillRect.width, pillRect.height) / 2
        let pill = NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius)

        NSGraphicsContext.saveGraphicsState()
        pill.addClip()
        if let gradient = NSGradient(colorsAndLocations:
            (palette.knobLeading, 0.0),
            (palette.knobMid, 0.52),
            (palette.knobTrailing, 1.0)
        ) {
            gradient.draw(in: pillRect, angle: isHorizontal ? 90 : 0)
        } else {
            palette.knobMid.setFill()
            pill.fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        // Specular glass inner rim along a diagonal catch-light angle.
        let rimRect = pillRect.insetBy(dx: 0.65, dy: 0.65)
        if rimRect.width > 1, rimRect.height > 1, let cgContext = NSGraphicsContext.current?.cgContext {
            let rimRadius = min(rimRect.width, rimRect.height) / 2
            let rimPath = CGPath(roundedRect: rimRect, cornerWidth: rimRadius, cornerHeight: rimRadius, transform: nil)
            cgContext.saveGState()
            cgContext.addPath(rimPath)
            cgContext.setLineWidth(0.75)
            cgContext.replacePathWithStrokedPath()
            cgContext.clip()

            let angleRadians = (isHorizontal ? 55.0 : 35.0) * .pi / 180.0
            let ux = cos(angleRadians)
            let uy = sin(angleRadians)
            let halfW = rimRect.width / 2
            let halfH = rimRect.height / 2
            let center = CGPoint(x: rimRect.midX, y: rimRect.midY)
            let start = CGPoint(x: center.x - ux * halfW, y: center.y - uy * halfH)
            let end = CGPoint(x: center.x + ux * halfW, y: center.y + uy * halfH)

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let colors = [palette.rimHighlight.cgColor, palette.rimShadow.cgColor] as CFArray
            let locations: [CGFloat] = [0.0, 1.0]
            if let cgGradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) {
                cgContext.drawLinearGradient(cgGradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            cgContext.restoreGState()
        }

        // Subtle outer definition hairline inside the capsule bounds.
        let outerRect = pillRect.insetBy(dx: 0.25, dy: 0.25)
        if outerRect.width > 1, outerRect.height > 1 {
            let outerRadius = min(outerRect.width, outerRect.height) / 2
            let outerPath = NSBezierPath(roundedRect: outerRect, xRadius: outerRadius, yRadius: outerRadius)
            outerPath.lineWidth = 0.5
            palette.outerHairline.setStroke()
            outerPath.stroke()
        }
    }

    override public func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        guard !slotRect.isEmpty else { return }
        let trackRect = slotRect.insetBy(dx: 0.5, dy: 0.5)
        guard trackRect.width > 1, trackRect.height > 1 else { return }

        let palette = currentPalette(state: .resting)
        let radius = min(trackRect.width, trackRect.height) / 2
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)

        palette.slotFill.setFill()
        trackPath.fill()

        trackPath.lineWidth = 0.5
        palette.slotBorder.setStroke()
        trackPath.stroke()
    }

    private func currentPalette(state: LiquidGlassScrollerPalette.InteractionState) -> LiquidGlassScrollerPalette {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let workspace = NSWorkspace.shared
        return LiquidGlassScrollerPalette.resolve(
            isDark: isDark,
            state: state,
            increasedContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency
        )
    }
}

/// Installs auto-hiding Liquid Glass overlay scrollbars across all `NSScrollView`
/// instances in the application (SwiftUI `ScrollView`, `Form`, `TextEditor`, and
/// AppKit scroll views), regardless of external mouse settings.
@MainActor public enum VeilScrollbars {
    private static var isInstalled = false
    private static var accessibilityObserver: NSObjectProtocol?
    fileprivate static var configuringScrollViews: Set<ObjectIdentifier> = []

    public static func install() {
        guard !isInstalled else { return }
        isInstalled = true

        // Force process-wide overlay scroller preference without mutating disk defaults
        // or clobbering existing launch-argument volatile domain entries.
        var args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        args["AppleShowScrollBars"] = "WhenScrolling"
        UserDefaults.standard.setVolatileDomain(args, forName: UserDefaults.argumentDomain)

        safeSwizzle(NSScrollView.self, #selector(NSScrollView.tile), #selector(NSScrollView.veil_tile))
        safeSwizzle(NSScrollView.self, #selector(setter: NSScrollView.scrollerStyle), #selector(NSScrollView.veil_setScrollerStyle(_:)))

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                refreshAllScrollbars()
            }
        }
    }

    private static func safeSwizzle(_ cls: AnyClass, _ original: Selector, _ replacement: Selector) {
        guard let originalMethod = class_getInstanceMethod(cls, original),
              let replacementMethod = class_getInstanceMethod(cls, replacement) else { return }

        if class_addMethod(cls, original, method_getImplementation(replacementMethod), method_getTypeEncoding(replacementMethod)) {
            class_replaceMethod(cls, replacement, method_getImplementation(originalMethod), method_getTypeEncoding(originalMethod))
        } else {
            method_exchangeImplementations(originalMethod, replacementMethod)
        }
    }

    private static func refreshAllScrollbars() {
        for window in NSApp?.windows ?? [] {
            guard let contentView = window.contentView else { continue }
            refreshScrollbars(in: contentView)
        }
    }

    private static func refreshScrollbars(in view: NSView) {
        if let scroller = view as? LiquidGlassScroller {
            scroller.invalidateLayers()
        }
        for subview in view.subviews {
            refreshScrollbars(in: subview)
        }
    }
}

@MainActor private extension NSScrollView {
    var veil_isSystemPanel: Bool {
        window is NSSavePanel || window is NSColorPanel || window is NSFontPanel
    }

    @objc func veil_setScrollerStyle(_ style: NSScroller.Style) {
        veil_setScrollerStyle(veil_isSystemPanel ? style : .overlay)
    }

    @objc func veil_tile() {
        if veil_isSystemPanel {
            veil_tile()
            return
        }

        let id = ObjectIdentifier(self)
        if VeilScrollbars.configuringScrollViews.contains(id) {
            veil_tile()
            return
        }

        VeilScrollbars.configuringScrollViews.insert(id)
        defer { VeilScrollbars.configuringScrollViews.remove(id) }

        veil_installLiquidGlassScrollers()
        veil_tile()
        if veil_installLiquidGlassScrollers() {
            veil_tile()
        }
    }

    @discardableResult
    func veil_installLiquidGlassScrollers() -> Bool {
        var changed = false
        if scrollerStyle != .overlay {
            veil_setScrollerStyle(.overlay)
            changed = true
        }
        if !autohidesScrollers {
            autohidesScrollers = true
            changed = true
        }
        if hasVerticalScroller, let existing = verticalScroller, type(of: existing) == NSScroller.self {
            let glass = LiquidGlassScroller(frame: existing.frame)
            glass.controlSize = existing.controlSize
            verticalScroller = glass
            changed = true
        }
        if hasHorizontalScroller, let existing = horizontalScroller, type(of: existing) == NSScroller.self {
            let glass = LiquidGlassScroller(frame: existing.frame)
            glass.controlSize = existing.controlSize
            horizontalScroller = glass
            changed = true
        }
        return changed
    }
}
#endif
