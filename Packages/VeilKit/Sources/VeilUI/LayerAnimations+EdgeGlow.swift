import Foundation
import QuartzCore
import SwiftUI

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
