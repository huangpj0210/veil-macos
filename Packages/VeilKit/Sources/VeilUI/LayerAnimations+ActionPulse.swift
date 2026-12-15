import Foundation
import QuartzCore
import SwiftUI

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
