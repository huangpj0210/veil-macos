import Foundation
import QuartzCore
import SwiftUI

// Looping decorations drawn with Core Animation instead of SwiftUI animations.
// A repeating SwiftUI animation re-evaluates the view graph, lays out the
// window and re-rasterizes the affected content on the CPU every display
// frame (measured: 7-30% CPU each in a Debug build). Here the shimmer and the
// edge glow are layer animations that the render server plays on the GPU with
// no work in the app, and the thinking orb only moves its dot layers once per
// frame.
//
// All of them play at 30 fps. The window server composites every frame, so its
// cost follows the frame rate: one looping decoration measured about 19% of a
// core at 120 Hz, 8% at 60 fps and 2% at 30 fps.

enum DecorationFrameRate {
    static let range = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
}

import AppKit

/// A flipped, layer-backed view for decorations: never hit-testable, lays out its own layers.
class AnimationLayerView: NSView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    var hostLayer: CALayer { layer! }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
    }

    override func layout() {
        super.layout()
        relayout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        movedToWindow()
    }

    private func relayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutLayers()
        CATransaction.commit()
    }

    func layoutLayers() {}
    func movedToWindow() {}
    func teardown() {}
}

struct AnimationLayer<Layered: AnimationLayerView>: NSViewRepresentable {
    let make: () -> Layered
    let update: (Layered, EnvironmentValues) -> Void

    func makeNSView(context: Context) -> Layered { make() }
    func updateNSView(_ view: Layered, context: Context) { update(view, context.environment) }
    static func dismantleNSView(_ view: Layered, coordinator: ()) { view.teardown() }
}

// MARK: Shimmer

/// A soft highlight band sweeping left to right forever (`LiveShimmer` masks it to the text).
struct ShimmerSweep: View {
    let color: Color

    var body: some View {
        AnimationLayer(make: { ShimmerLayerView() }) { view, environment in
            view.color = color.resolve(in: environment).cgColor
        }
    }
}

final class ShimmerLayerView: AnimationLayerView {
    static let duration: CFTimeInterval = 1.8
    private let band = CAGradientLayer()
    private var sweptWidth: CGFloat = -1

    var color = CGColor(gray: 1, alpha: 0.45) {
        didSet { if color != oldValue { applyColor() } }
    }

    init() {
        super.init(frame: .zero)
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        applyColor()
        hostLayer.addSublayer(band)
    }

    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        let clear = color.copy(alpha: 0) ?? color
        band.colors = [clear, color, clear]
    }

    override func layoutLayers() {
        // Same geometry as the SwiftUI version: a band 0.6× as wide, from one width before to 1.6× past the start.
        let width = max(bounds.width, 40)
        band.frame = CGRect(x: 0, y: 0, width: width * 0.6, height: bounds.height)
        if width != sweptWidth || band.animation(forKey: "sweep") == nil { sweep(width) }
    }

    override func movedToWindow() {
        if window != nil { sweep(max(bounds.width, 40)) }
    }

    private func sweep(_ width: CGFloat) {
        sweptWidth = width
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = -width
        animation.toValue = width * 1.6
        animation.duration = Self.duration
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = DecorationFrameRate.range
        band.add(animation, forKey: "sweep")
    }
}

// MARK: Status pulse dots (recording & active browser control)

/// GPU-animated pulsing red recording indicator dot (30 fps on the render server).
public struct RecordingPulseDot: View {
    public let size: CGFloat
    public let animated: Bool

    public init(size: CGFloat = 10, animated: Bool = true) {
        self.size = size
        self.animated = animated
    }

    public var body: some View {
        AnimationLayer(make: { PulseDotLayerView() }) { view, environment in
            view.color = VeilTheme.danger.resolve(in: environment).cgColor
            view.animated = animated
        }
        .frame(width: size, height: size)
    }
}

/// GPU-animated pulsing accent dot for active browser control banners and tab pills.
public struct AgentActivityPulseDot: View {
    public let size: CGFloat
    public let animated: Bool

    public init(size: CGFloat = 10, animated: Bool = true) {
        self.size = size
        self.animated = animated
    }

    public var body: some View {
        AnimationLayer(make: { PulseDotLayerView() }) { view, environment in
            view.color = VeilTheme.badge.resolve(in: environment).cgColor
            view.animated = animated
        }
        .frame(width: size, height: size)
    }
}

/// GPU-animated pulsing dot with a configurable semantic color for plan indicators.
public struct PlanPulseDot: View {
    public let color: Color
    public let size: CGFloat
    public let animated: Bool

    public init(color: Color = VeilTheme.accent, size: CGFloat = 10, animated: Bool = true) {
        self.color = color
        self.size = size
        self.animated = animated
    }

    public var body: some View {
        AnimationLayer(make: { PulseDotLayerView() }) { view, environment in
            view.color = color.resolve(in: environment).cgColor
            view.animated = animated
        }
        .frame(width: size, height: size)
    }
}

/// GPU-animated spinning progress ring with a center dot for active plan steps (30 fps).
public struct PlanActiveRingView: View {
    public let color: Color
    public let size: CGFloat
    public let animated: Bool

    public init(color: Color = VeilTheme.accent, size: CGFloat = 13, animated: Bool = true) {
        self.color = color
        self.size = size
        self.animated = animated
    }

    public var body: some View {
        AnimationLayer(make: { ActiveRingLayerView() }) { view, environment in
            view.color = color.resolve(in: environment).cgColor
            view.animated = animated
        }
        .frame(width: size, height: size)
    }
}

final class PulseDotLayerView: AnimationLayerView {
    private let halo = CALayer()
    private let core = CALayer()

    var color = CGColor(srgbRed: 0.93, green: 0.25, blue: 0.24, alpha: 1) {
        didSet { if color != oldValue { applyColor() } }
    }

    var animated = true {
        didSet { if animated != oldValue { updateAnimations() } }
    }

    init() {
        super.init(frame: .zero)
        halo.opacity = 0
        hostLayer.addSublayer(halo)
        hostLayer.addSublayer(core)
        applyColor()
    }

    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        core.backgroundColor = color
        halo.backgroundColor = color.copy(alpha: 0.42) ?? color
    }

    override func layoutLayers() {
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        halo.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        halo.cornerRadius = side / 2
        halo.position = center

        let coreSide = max(4, (side * 0.62).rounded())
        core.bounds = CGRect(x: 0, y: 0, width: coreSide, height: coreSide)
        core.cornerRadius = coreSide / 2
        core.position = center

        if window != nil, animated, core.animation(forKey: "breathe") == nil {
            updateAnimations()
        }
    }

    override func movedToWindow() {
        if window != nil { updateAnimations() }
    }

    private func updateAnimations() {
        guard animated else {
            core.removeAnimation(forKey: "breathe")
            halo.removeAnimation(forKey: "ripple")
            core.opacity = 1
            halo.opacity = 0
            return
        }
        if core.animation(forKey: "breathe") == nil {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 1.0
            breathe.toValue = 0.42
            breathe.duration = 0.95
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            breathe.isRemovedOnCompletion = false
            breathe.preferredFrameRateRange = DecorationFrameRate.range
            core.add(breathe, forKey: "breathe")
        }
        if halo.animation(forKey: "ripple") == nil {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.58
            scale.toValue = 1.48
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.68
            fade.toValue = 0.0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = 1.55
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.isRemovedOnCompletion = false
            group.preferredFrameRateRange = DecorationFrameRate.range
            halo.add(group, forKey: "ripple")
        }
    }
}

// MARK: Thinking orb

/// Dot layers moved once per frame (30 fps) by a display link
/// that runs only while the orb is in a visible window. The dots are layers
/// with a corner radius, so the GPU draws them; nothing is rasterized per frame.
final class OrbLayerView: AnimationLayerView {
    private let container = CALayer()
    private var dots: [CALayer] = []
    private var link: CADisplayLink?
    private let origin = Date()
    private var occlusion: NSObjectProtocol?

    var color = CGColor(gray: 0.5, alpha: 1) {
        didSet {
            guard color != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            applyColor()
            CATransaction.commit()
        }
    }

    var reduceMotion = false {
        didSet {
            guard reduceMotion != oldValue else { return }
            updateLink()
            render()
        }
    }

    init() {
        super.init(frame: .zero)
        container.shadowOpacity = 0.25
        container.shadowRadius = 0.35
        container.shadowOffset = .zero
        container.shadowColor = color
        dots = (0..<ThinkingOrbGeometry.particleCount).map { _ in
            let dot = CALayer()
            dot.isHidden = true
            container.addSublayer(dot)
            return dot
        }
        applyColor()
        hostLayer.addSublayer(container)
    }

    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        for dot in dots { dot.backgroundColor = color }
        container.shadowColor = color
    }

    override func layoutLayers() {
        container.frame = bounds
        render()
    }

    override func movedToWindow() {
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        if let window {
            occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                                               queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateLink() }
            }
        }
        updateLink()
        render()
    }

    override func teardown() {
        link?.invalidate()
        link = nil
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
    }

    private var shouldAnimate: Bool {
        guard let window, !reduceMotion else { return false }
        return window.occlusionState.contains(.visible)
    }

    private func updateLink() {
        guard shouldAnimate else {
            // The link retains this view; dropping it whenever the orb cannot be seen also breaks that cycle.
            link?.invalidate()
            link = nil
            return
        }
        guard link == nil else { return }
        let created = displayLink(target: self, selector: #selector(tick))
        created.preferredFrameRateRange = DecorationFrameRate.range
        created.add(to: .main, forMode: .common)
        link = created
    }

    @objc private func tick() { render() }

    private func render() {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let extent = ThinkingOrbGeometry.canvasExtent
        let scale = min(size.width, size.height) / extent
        let xOffset = (size.width - extent * scale) * 0.5
        let yOffset = (size.height - extent * scale) * 0.5
        let now = Date()
        let model = reduceMotion
            ? ThinkingOrbGeometry.staticGlyphDots
            : ThinkingOrbGeometry.dots(elapsed: max(0, now.timeIntervalSince(origin)), rotationTime: now.timeIntervalSinceReferenceDate)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, layer) in dots.enumerated() {
            guard index < model.count, model[index].opacity > 0.005 else {
                if !layer.isHidden { layer.isHidden = true }
                continue
            }
            let dot = model[index]
            let radius = dot.radius * scale
            layer.isHidden = false
            layer.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
            layer.cornerRadius = radius
            layer.position = CGPoint(x: xOffset + dot.x * scale, y: yOffset + dot.y * scale)
            layer.opacity = Float(dot.opacity)
        }
        CATransaction.commit()
    }
}

final class ActiveRingLayerView: AnimationLayerView {
    private static let ringLineWidth: CGFloat = 1.7
    private static let coreDotSize: CGFloat = 3.5

    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private let coreDot = CALayer()

    var color = CGColor(srgbRed: 0.17, green: 0.42, blue: 0.85, alpha: 1) {
        didSet { if color != oldValue { applyColor() } }
    }

    var animated = true {
        didSet { if animated != oldValue { updateAnimations() } }
    }

    init() {
        super.init(frame: .zero)
        trackLayer.fillColor = nil
        trackLayer.lineWidth = Self.ringLineWidth

        arcLayer.fillColor = nil
        arcLayer.lineWidth = Self.ringLineWidth
        arcLayer.lineCap = .round

        hostLayer.addSublayer(trackLayer)
        hostLayer.addSublayer(arcLayer)
        hostLayer.addSublayer(coreDot)
        applyColor()
    }

    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        trackLayer.strokeColor = color.copy(alpha: 0.24) ?? color
        arcLayer.strokeColor = color
        coreDot.backgroundColor = color
    }

    override func layoutLayers() {
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let ringBounds = CGRect(x: 0, y: 0, width: side, height: side)
        let localCenter = CGPoint(x: side * 0.5, y: side * 0.5)
        let radius = max(1, (side - Self.ringLineWidth) * 0.5)

        let trackPath = CGMutablePath()
        trackPath.addEllipse(in: CGRect(
            x: localCenter.x - radius,
            y: localCenter.y - radius,
            width: radius * 2,
            height: radius * 2
        ))
        trackLayer.bounds = ringBounds
        trackLayer.position = center
        trackLayer.path = trackPath

        let arcPath = CGMutablePath()
        arcPath.addArc(
            center: localCenter,
            radius: radius,
            startAngle: -.pi * 0.5,
            endAngle: 0,
            clockwise: false
        )
        arcLayer.bounds = ringBounds
        arcLayer.position = center
        arcLayer.path = arcPath

        coreDot.bounds = CGRect(x: 0, y: 0, width: Self.coreDotSize, height: Self.coreDotSize)
        coreDot.cornerRadius = Self.coreDotSize * 0.5
        coreDot.position = center

        if window != nil, animated, arcLayer.animation(forKey: "spin") == nil {
            updateAnimations()
        }
    }

    override func movedToWindow() {
        if window != nil { updateAnimations() }
    }

    private func updateAnimations() {
        guard animated else {
            arcLayer.removeAnimation(forKey: "spin")
            return
        }
        guard arcLayer.animation(forKey: "spin") == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * Double.pi
        spin.duration = 1.15
        spin.repeatCount = .infinity
        spin.timingFunction = CAMediaTimingFunction(name: .linear)
        spin.isRemovedOnCompletion = false
        spin.preferredFrameRateRange = DecorationFrameRate.range
        arcLayer.add(spin, forKey: "spin")
    }
}
