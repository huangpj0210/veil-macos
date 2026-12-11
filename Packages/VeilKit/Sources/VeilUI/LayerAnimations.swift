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

#if os(macOS)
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
#else
import UIKit

class AnimationLayerView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { nil }

    var hostLayer: CALayer { layer }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutLayers()
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        movedToWindow()
    }

    func layoutLayers() {}
    func movedToWindow() {}
    func teardown() {}
}

struct AnimationLayer<Layered: AnimationLayerView>: UIViewRepresentable {
    let make: () -> Layered
    let update: (Layered, EnvironmentValues) -> Void

    func makeUIView(context: Context) -> Layered { make() }
    func updateUIView(_ view: Layered, context: Context) { update(view, context.environment) }
    static func dismantleUIView(_ view: Layered, coordinator: ()) { view.teardown() }
}
#endif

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

// MARK: Agent edge glow

/// The browser viewer's dynamic aura while an agent holds the page: a multi-stop
/// conic light comet sweeping around the perimeter with a feathered inner ambient
/// wash, accelerating while an action is actively executing (design §5.2.3).
struct AgentEdgeGlow: View {
    let animated: Bool
    var acting: Bool = false

    var body: some View {
        AnimationLayer(make: { EdgeGlowLayerView() }) { view, environment in
            view.color = VeilTheme.accent.resolve(in: environment).cgColor
            view.acting = acting
            view.animated = animated
        }
    }
}

final class EdgeGlowLayerView: AnimationLayerView {
    static let rimWidth: CGFloat = 2.5
    static let idlePeriod: CFTimeInterval = 4.8
    static let actingPeriod: CFTimeInterval = 2.4
    private static let haloSpecs: [(width: CGFloat, alpha: CGFloat)] = [
        (5, 0.36),
        (12, 0.16),
        (22, 0.06),
    ]
    private static let gradientLocations: [NSNumber] = [
        0.00, 0.10, 0.17, 0.22, 0.28, 0.38, 0.50, 0.64, 0.72, 0.86, 1.00,
    ]

    private let haloRing = CALayer()
    private let haloGradient = CAGradientLayer()
    private let haloMask = CALayer()
    private var haloBands: [CAShapeLayer] = []

    private let rimRing = CALayer()
    private let rimGradient = CAGradientLayer()
    private let rimBorder = CAShapeLayer()

    var color = CGColor(srgbRed: 0.17, green: 0.42, blue: 0.85, alpha: 1) {
        didSet { if color != oldValue { applyColor() } }
    }

    var acting = false {
        didSet {
            guard acting != oldValue else { return }
            applyPhase(animated: animated)
            if animated { turn(forceRestart: true) }
        }
    }

    var animated = true {
        didSet {
            guard animated != oldValue else { return }
            applyPhase(animated: false)
            turn(forceRestart: true)
        }
    }

    init() {
        super.init(frame: .zero)
        for gradient in [haloGradient, rimGradient] {
            gradient.type = .conic
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.locations = Self.gradientLocations
        }

        haloBands = Self.haloSpecs.map { spec in
            let band = CAShapeLayer()
            band.fillColor = nil
            band.strokeColor = CGColor(gray: 0, alpha: spec.alpha)
            band.lineWidth = spec.width
            haloMask.addSublayer(band)
            return band
        }
        haloRing.mask = haloMask
        haloRing.addSublayer(haloGradient)

        rimBorder.fillColor = nil
        rimBorder.strokeColor = CGColor(gray: 0, alpha: 1)
        rimBorder.lineWidth = Self.rimWidth
        rimRing.mask = rimBorder
        rimRing.addSublayer(rimGradient)

        applyColor()
        applyPhase(animated: false)
        hostLayer.addSublayer(haloRing)
        hostLayer.addSublayer(rimRing)
    }

    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        let dim = color.copy(alpha: 0.16) ?? color
        let mid = color.copy(alpha: 0.58) ?? color
        let cyan = CGColor(srgbRed: 0.20, green: 0.78, blue: 0.99, alpha: 0.96)
        let cometHead = CGColor(srgbRed: 0.78, green: 0.95, blue: 1.00, alpha: 1.0)
        let electricBlue = CGColor(srgbRed: 0.22, green: 0.55, blue: 0.99, alpha: 0.96)
        let indigoTail = CGColor(srgbRed: 0.49, green: 0.43, blue: 0.98, alpha: 0.74)
        let softWave = CGColor(srgbRed: 0.28, green: 0.69, blue: 0.98, alpha: 0.82)
        let softIndigo = CGColor(srgbRed: 0.40, green: 0.49, blue: 0.96, alpha: 0.52)
        let palette = [
            dim, mid, cyan, cometHead, electricBlue, indigoTail,
            dim, softWave, softIndigo, dim, dim,
        ]
        rimGradient.colors = palette
        haloGradient.colors = palette
    }

    private func applyPhase(animated animateOpacity: Bool) {
        let targetHalo: Float = !self.animated ? 0.30 : (acting ? 1.0 : 0.52)
        let targetRim: Float = !self.animated ? 0.72 : (acting ? 1.0 : 0.84)
        if animateOpacity {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.28)
            haloRing.opacity = targetHalo
            rimRing.opacity = targetRim
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            haloRing.opacity = targetHalo
            rimRing.opacity = targetRim
            CATransaction.commit()
        }
    }

    override func layoutLayers() {
        haloRing.frame = bounds
        haloMask.frame = bounds
        for (band, spec) in zip(haloBands, Self.haloSpecs) {
            band.frame = bounds
            let inset = spec.width / 2
            let rect = bounds.insetBy(dx: inset, dy: inset)
            band.path = rect.width > 0 && rect.height > 0 ? CGPath(rect: rect, transform: nil) : nil
        }

        rimRing.frame = bounds
        rimBorder.frame = bounds
        let rimInset = Self.rimWidth / 2
        let rimRect = bounds.insetBy(dx: rimInset, dy: rimInset)
        rimBorder.path = rimRect.width > 0 && rimRect.height > 0 ? CGPath(rect: rimRect, transform: nil) : nil

        // A square over the diagonal, so turning it never uncovers a corner.
        let side = ceil(hypot(bounds.width, bounds.height))
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        haloGradient.bounds = square
        haloGradient.position = center
        rimGradient.bounds = square
        rimGradient.position = center

        if window != nil, animated, rimGradient.animation(forKey: "turn") == nil {
            turn(forceRestart: false)
        }
    }

    override func movedToWindow() {
        if window != nil {
            turn(forceRestart: false)
        }
    }

    private func currentRotationAngle() -> Double {
        let raw = (rimGradient.presentation() ?? rimGradient).value(forKeyPath: "transform.rotation.z") as? Double ?? 0
        let twoPi = 2 * Double.pi
        let wrapped = raw.truncatingRemainder(dividingBy: twoPi)
        return wrapped < 0 ? wrapped + twoPi : wrapped
    }

    private func turn(forceRestart: Bool) {
        guard animated else {
            rimGradient.removeAnimation(forKey: "turn")
            haloGradient.removeAnimation(forKey: "turn")
            return
        }
        if !forceRestart, rimGradient.animation(forKey: "turn") != nil { return }
        let startAngle = forceRestart ? currentRotationAngle() : 0
        let period = acting ? Self.actingPeriod : Self.idlePeriod
        for target in [rimGradient, haloGradient] {
            let animation = CABasicAnimation(keyPath: "transform.rotation.z")
            animation.fromValue = startAngle
            animation.toValue = startAngle + 2 * Double.pi
            animation.duration = period
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.isRemovedOnCompletion = false
            animation.preferredFrameRateRange = DecorationFrameRate.range
            target.add(animation, forKey: "turn")
        }
    }
}

// MARK: Agent action ripple

/// One-shot multi-ring shockwave burst played on the GPU at each agent click,
/// scroll or tap target (design §5.2.3, §5.2.4, §5.2.7).
struct AgentActionPulse: View {
    let triggerID: Int
    let reduceMotion: Bool

    var body: some View {
        AnimationLayer(make: { ActionPulseLayerView() }) { view, environment in
            view.color = VeilTheme.accent.resolve(in: environment).cgColor
            view.reduceMotion = reduceMotion
            view.trigger(id: triggerID)
        }
    }
}

final class ActionPulseLayerView: AnimationLayerView {
    private static let baseRingDiameter: CGFloat = 34
    private static let coreDiameter: CGFloat = 10

    private let outerRing = CAShapeLayer()
    private let innerRing = CAShapeLayer()
    private let coreDot = CALayer()
    private var lastTriggerID = 0

    var reduceMotion = false

    var color = CGColor(srgbRed: 0.17, green: 0.42, blue: 0.85, alpha: 1) {
        didSet { if color != oldValue { applyColor() } }
    }

    init() {
        super.init(frame: .zero)
        let ringRect = CGRect(x: 0, y: 0, width: Self.baseRingDiameter, height: Self.baseRingDiameter)
        let ringPath = CGPath(ellipseIn: ringRect, transform: nil)
        for ring in [outerRing, innerRing] {
            ring.bounds = ringRect
            ring.path = ringPath
            ring.fillColor = nil
            ring.opacity = 0
            hostLayer.addSublayer(ring)
        }
        innerRing.lineWidth = 2.2
        outerRing.lineWidth = 1.5

        coreDot.bounds = CGRect(x: 0, y: 0, width: Self.coreDiameter, height: Self.coreDiameter)
        coreDot.cornerRadius = Self.coreDiameter / 2
        coreDot.opacity = 0
        hostLayer.addSublayer(coreDot)
        applyColor()
    }

    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        let cyan = CGColor(srgbRed: 0.22, green: 0.75, blue: 0.99, alpha: 1)
        innerRing.strokeColor = cyan
        outerRing.strokeColor = color
        coreDot.backgroundColor = cyan
    }

    override func layoutLayers() {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        outerRing.position = center
        innerRing.position = center
        coreDot.position = center
    }

    func trigger(id: Int) {
        guard id > 0, id != lastTriggerID else { return }
        lastTriggerID = id
        outerRing.removeAllAnimations()
        innerRing.removeAllAnimations()
        coreDot.removeAllAnimations()

        if reduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.85
            fade.toValue = 0
            fade.duration = 0.16
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            coreDot.add(fade, forKey: "flash")
            return
        }

        let springOut = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)

        // Center impact flash
        let coreScale = CABasicAnimation(keyPath: "transform.scale")
        coreScale.fromValue = 0.45
        coreScale.toValue = 1.3
        let coreFade = CABasicAnimation(keyPath: "opacity")
        coreFade.fromValue = 0.95
        coreFade.toValue = 0
        let coreGroup = CAAnimationGroup()
        coreGroup.animations = [coreScale, coreFade]
        coreGroup.duration = 0.26
        coreGroup.timingFunction = springOut
        coreGroup.preferredFrameRateRange = DecorationFrameRate.range
        coreDot.add(coreGroup, forKey: "burst")

        // Primary expanding shockwave
        let innerScale = CABasicAnimation(keyPath: "transform.scale")
        innerScale.fromValue = 0.28
        innerScale.toValue = 1.48
        let innerFade = CABasicAnimation(keyPath: "opacity")
        innerFade.fromValue = 0.95
        innerFade.toValue = 0
        let innerWidth = CABasicAnimation(keyPath: "lineWidth")
        innerWidth.fromValue = 2.4
        innerWidth.toValue = 0.9
        let innerGroup = CAAnimationGroup()
        innerGroup.animations = [innerScale, innerFade, innerWidth]
        innerGroup.duration = 0.44
        innerGroup.timingFunction = springOut
        innerGroup.preferredFrameRateRange = DecorationFrameRate.range
        innerRing.add(innerGroup, forKey: "burst")

        // Secondary trailing halo wave
        let outerScale = CABasicAnimation(keyPath: "transform.scale")
        outerScale.fromValue = 0.34
        outerScale.toValue = 2.08
        let outerFade = CABasicAnimation(keyPath: "opacity")
        outerFade.fromValue = 0.62
        outerFade.toValue = 0
        let outerGroup = CAAnimationGroup()
        outerGroup.animations = [outerScale, outerFade]
        outerGroup.beginTime = CACurrentMediaTime() + 0.07
        outerGroup.duration = 0.52
        outerGroup.timingFunction = springOut
        outerGroup.preferredFrameRateRange = DecorationFrameRate.range
        outerRing.add(outerGroup, forKey: "burst")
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
    #if os(macOS)
    private var occlusion: NSObjectProtocol?
    #endif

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
        #if os(macOS)
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        if let window {
            occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                                               queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateLink() }
            }
        }
        #endif
        updateLink()
        render()
    }

    override func teardown() {
        link?.invalidate()
        link = nil
        #if os(macOS)
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        #endif
    }

    private var shouldAnimate: Bool {
        guard let window, !reduceMotion else { return false }
        #if os(macOS)
        return window.occlusionState.contains(.visible)
        #else
        return true
        #endif
    }

    private func updateLink() {
        guard shouldAnimate else {
            // The link retains this view; dropping it whenever the orb cannot be seen also breaks that cycle.
            link?.invalidate()
            link = nil
            return
        }
        guard link == nil else { return }
        #if os(macOS)
        let created = displayLink(target: self, selector: #selector(tick))
        #else
        let created = CADisplayLink(target: self, selector: #selector(tick))
        #endif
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
