import AppKit
import QuartzCore
import SwiftUI

/// Compact enough for the existing 32-character VPTeamMember.avatar field.
/// Reading a legacy profile does not rewrite it or change the session revision.
public struct MemberAvatarStyle: Equatable, Sendable {
    public enum Form: String, CaseIterable, Sendable {
        case bean, cat, cloud, drop, bunny, blob, tile, peak
        case star, ghost, bear, sprout, heart, flame, fish, flower, mushroom, planet, bat, crown

        /// Narrow heads need a shorter glance, including when the eyes lift.
        fileprivate var travel: CGFloat {
            switch self {
            case .drop, .peak, .star, .planet, .bat: 0.04
            case .sprout, .heart, .flame, .fish, .flower, .mushroom, .crown: 0.06
            case .bean, .cat, .cloud, .bunny, .blob, .tile, .ghost, .bear: 0.09
            }
        }
    }

    public enum Eyes: String, CaseIterable, Sendable {
        case glance, round, grin, focus, wink, sleepy, calm, squeeze, sparkle, love
    }

    public var form: Form
    public var eyes: Eyes
    public var animated: Bool

    public init(form: Form, eyes: Eyes = .glance, animated: Bool = true) {
        self.form = form
        self.eyes = eyes
        self.animated = animated
    }

    public var token: String {
        "v1.\(form.rawValue).\(eyes.rawValue).\(animated ? 1 : 0)"
    }

    public init(token: String) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, parts[0] == "v1", let form = Form(rawValue: String(parts[1])),
           let eyes = Eyes(rawValue: String(parts[2])), parts[3] == "0" || parts[3] == "1" {
            self.init(form: form, eyes: eyes, animated: parts[3] == "1")
            return
        }
        switch token {
        case "hare": self.init(form: .bunny)
        case "cat", "pawprint": self.init(form: .cat)
        case "tortoise": self.init(form: .cloud)
        case "bird", "fish": self.init(form: .drop, eyes: .focus)
        case "dog", "ladybug": self.init(form: .blob, eyes: .round)
        case "ant", "binoculars": self.init(form: .tile)
        case "sparkles", "wand.and.stars": self.init(form: .peak)
        default: self.init(form: .bean)
        }
    }
}

public struct MemberAvatarView: View {
    let author: MessageAuthor
    let size: CGFloat
    let active: Bool
    let animate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    public init(_ author: MessageAuthor, size: CGFloat, active: Bool = false, animate: Bool = true) {
        self.author = author
        self.size = size
        self.active = active
        self.animate = animate
    }

    public var body: some View {
        let style = MemberAvatarStyle(token: author.glyph)
        let tint = author.tintColor ?? VeilTheme.chatAccent
        let moving = animate && style.animated && !reduceMotion && !author.removed
        let ink = eyeColor(on: tint)
        ZStack {
            AvatarOutline(form: style.form).fill(tint)
                .overlay(AvatarOutline(form: style.form).stroke(VeilTheme.primaryText.opacity(0.13), lineWidth: 0.65))
            if style.form == .cat { CatWhiskers().fill(Color(nsColor: ink)) }
            if moving {
                AnimationLayer(make: { AvatarEyesLayer(frame: .zero) }) { view, _ in
                    view.configure(style, ink: ink, active: active, hovered: hovered)
                }
                .allowsHitTesting(false)
            } else {
                AvatarEyes(style: style).fill(Color(nsColor: ink))
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .onHover { if moving { hovered = $0 } }
        .accessibilityHidden(true)
    }

    private func eyeColor(on tint: Color) -> NSColor {
        guard let rgb = NSColor(tint).usingColorSpace(.sRGB) else { return .white }
        return 0.21 * rgb.redComponent + 0.72 * rgb.greenComponent + 0.07 * rgb.blueComponent > 0.82
            ? NSColor(white: 0.12, alpha: 1) : .white
    }
}

/// Silhouettes share a 64 pt drawing space. The face sits a little off centre.
private struct AvatarOutline: Shape {
    let form: MemberAvatarStyle.Form

    func path(in rect: CGRect) -> Path {
        var path = Path()
        func move(_ x: CGFloat, _ y: CGFloat) { path.move(to: CGPoint(x: x, y: y)) }
        func curve(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            path.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: x1, y: y1), control2: CGPoint(x: x2, y: y2))
        }
        switch form {
        case .bean:
            move(33, 6)
            curve(57, 1, 67, 21, 58, 40)
            curve(49, 60, 27, 65, 11, 51)
            curve(-6, 36, 1, 12, 33, 6)
        case .blob:
            move(31, 2)
            curve(53, 0, 65, 15, 62, 34)
            curve(60, 52, 48, 63, 30, 62)
            curve(12, 62, 0, 49, 2, 30)
            curve(3, 15, 15, 3, 31, 2)
        case .cat:
            move(8, 21)
            curve(3, 0, 4, -3, 21, 11)
            curve(27, 9, 34, 9, 40, 11)
            curve(55, -3, 57, -2, 53, 21)
            curve(57, 27, 57, 38, 54, 45)
            curve(42, 72, 3, 64, 3, 37)
            curve(3, 31, 5, 25, 8, 21)
            path.closeSubpath()
            for offset in [CGFloat(0), 4, 8] {
                move(47, 32 + offset * 0.4)
                path.addLine(to: CGPoint(x: 64, y: 26 + offset))
                path.addLine(to: CGPoint(x: 48, y: 34 + offset * 0.4))
                path.closeSubpath()
            }
        case .cloud:
            move(9, 26)
            curve(9, 10, 24, 3, 36, 12)
            curve(48, 7, 56, 16, 56, 26)
            curve(67, 35, 62, 51, 48, 51)
            curve(41, 61, 26, 61, 19, 54)
            curve(1, 55, -4, 37, 9, 26)
        case .bunny:
            move(13, 25)
            curve(1, -3, 19, -11, 26, 20)
            curve(29, 19, 33, 19, 36, 20)
            curve(43, -13, 60, -1, 49, 25)
            curve(69, 47, 50, 62, 31, 62)
            curve(6, 62, -5, 42, 13, 25)
        case .drop:
            move(29, 4)
            curve(32, -1, 33, 1, 36, 6)
            curve(44, 20, 54, 32, 53, 43)
            curve(51, 69, 13, 69, 11, 43)
            curve(10, 32, 19, 22, 29, 4)
        case .tile:
            move(31, 3)
            curve(58, 2, 61, 5, 61, 32)
            curve(61, 59, 58, 61, 32, 61)
            curve(5, 61, 3, 58, 3, 32)
            curve(3, 6, 6, 4, 31, 3)
        case .peak:
            move(23, 10)
            curve(28, 0, 36, 0, 42, 10)
            path.addLine(to: CGPoint(x: 61, y: 45))
            curve(66, 54, 61, 60, 53, 60)
            path.addLine(to: CGPoint(x: 11, y: 60))
            curve(1, 60, -1, 52, 3, 45)
            path.addLine(to: CGPoint(x: 23, y: 10))
        case .star:
            move(24, 14)
            curve(30, -2, 35, -2, 41, 14)
            curve(43, 18, 44, 19, 52, 19)
            curve(66, 19, 67, 25, 55, 36)
            curve(50, 40, 50, 41, 52, 48)
            curve(57, 63, 51, 65, 38, 57)
            curve(33, 54, 31, 54, 26, 57)
            curve(13, 65, 7, 62, 12, 47)
            curve(14, 41, 13, 40, 9, 36)
            curve(-3, 25, -2, 19, 13, 19)
            curve(20, 19, 22, 18, 24, 14)
        case .ghost:
            move(5, 34)
            curve(5, 15, 15, 3, 32, 3)
            curve(50, 3, 59, 16, 59, 34)
            curve(59, 45, 64, 59, 56, 60)
            curve(51, 61, 48, 53, 44, 53)
            curve(40, 53, 38, 62, 32, 62)
            curve(26, 62, 24, 53, 20, 53)
            curve(16, 53, 13, 61, 7, 60)
            curve(0, 59, 5, 45, 5, 34)
        case .bear:
            move(6, 25)
            curve(-8, 8, 14, -5, 23, 12)
            curve(28, 10, 36, 10, 41, 12)
            curve(50, -5, 72, 8, 58, 25)
            curve(69, 46, 55, 60, 32, 60)
            curve(9, 60, -5, 46, 6, 25)
        case .sprout:
            move(29, 22)
            curve(28, 9, 12, 23, 7, 5)
            curve(6, 0, 25, 0, 31, 13)
            curve(35, 3, 43, 0, 56, 2)
            curve(55, 21, 36, 12, 35, 22)
            curve(67, 22, 63, 62, 32, 62)
            curve(1, 62, -3, 22, 29, 22)
        case .heart:
            move(32, 16)
            curve(18, -5, -5, 10, 4, 31)
            curve(8, 42, 22, 55, 29, 59)
            curve(31, 60, 33, 60, 35, 59)
            curve(42, 55, 56, 42, 60, 31)
            curve(69, 10, 46, -5, 32, 16)
        case .flame:
            move(31, 2)
            curve(34, 7, 31, 13, 24, 20)
            curve(20, 24, 16, 24, 15, 17)
            curve(1, 32, 5, 62, 32, 62)
            curve(54, 62, 64, 43, 52, 20)
            curve(50, 28, 45, 28, 45, 22)
            curve(45, 14, 41, 7, 31, 2)
        case .fish:
            move(16, 24)
            curve(26, 4, 59, 6, 63, 32)
            curve(59, 58, 26, 60, 16, 40)
            curve(0, 57, -1, 48, 4, 32)
            curve(-1, 16, 0, 7, 16, 24)
        case .flower:
            move(21, 13)
            curve(22, -3, 42, -3, 43, 13)
            curve(57, 6, 68, 24, 54, 32)
            curve(68, 40, 57, 58, 43, 51)
            curve(42, 67, 22, 67, 21, 51)
            curve(7, 58, -4, 40, 10, 32)
            curve(-4, 24, 7, 6, 21, 13)
        case .mushroom:
            move(20, 41)
            curve(9, 41, 2, 40, 2, 33)
            curve(2, 21, 17, 3, 32, 3)
            curve(47, 3, 62, 21, 62, 33)
            curve(62, 40, 55, 41, 44, 41)
            curve(47, 53, 50, 61, 32, 61)
            curve(14, 61, 17, 53, 20, 41)
        case .planet:
            // The gap between the two contours follows the background through the ring.
            move(10, 29)
            curve(14, 2, 50, 2, 54, 29)
            curve(65, 30, 66, 34, 59, 36)
            curve(47, 40, 17, 40, 5, 36)
            curve(-2, 34, -1, 30, 10, 29)
            path.closeSubpath()
            move(12, 41)
            curve(23, 43, 41, 43, 52, 41)
            curve(44, 61, 20, 61, 12, 41)
            path.closeSubpath()
            path = path.applying(CGAffineTransform(translationX: 32, y: 32).rotated(by: -0.34).translatedBy(x: -32, y: -32))
        case .bat:
            move(18, 24)
            curve(14, 18, 6, 15, 1, 15)
            curve(2, 21, 0, 33, 5, 44)
            curve(10, 39, 15, 41, 17, 49)
            curve(23, 45, 28, 51, 32, 57)
            curve(36, 51, 41, 45, 47, 49)
            curve(49, 41, 54, 39, 59, 44)
            curve(64, 33, 62, 21, 63, 15)
            curve(58, 15, 50, 18, 46, 24)
            curve(46, 3, 44, 4, 37, 16)
            curve(34, 15, 30, 15, 27, 16)
            curve(20, 4, 18, 3, 18, 24)
        case .crown:
            move(8, 50)
            curve(0, 8, -3, 5, 17, 20)
            curve(21, 23, 22, 22, 24, 17)
            curve(31, 0, 33, 0, 40, 17)
            curve(42, 22, 43, 23, 47, 20)
            curve(67, 5, 64, 8, 56, 50)
            curve(54, 60, 10, 60, 8, 50)
        }
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width / 64, y: rect.height / 64))
    }
}

private struct CatWhiskers: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for offset in [CGFloat(0), 4, 8] {
            path.move(to: CGPoint(x: 35, y: 35 + offset * 0.3))
            path.addLine(to: CGPoint(x: 18, y: 35 + offset))
            path.addLine(to: CGPoint(x: 33, y: 37 + offset * 0.3))
            path.closeSubpath()
        }
        return path.applying(CGAffineTransform(scaleX: rect.width / 64, y: rect.height / 64))
    }
}

private struct AvatarEyes: Shape {
    let style: MemberAvatarStyle

    var center: CGPoint {
        switch style.form {
        case .cat: CGPoint(x: 38, y: 27)
        case .drop, .peak: CGPoint(x: 33, y: 36)
        case .bunny: CGPoint(x: 38, y: 35)
        case .cloud: CGPoint(x: 41, y: 26)
        case .bean, .blob, .tile: CGPoint(x: 42, y: 21)
        case .star, .flower: CGPoint(x: 34, y: 31)
        case .ghost: CGPoint(x: 37, y: 24)
        case .bear: CGPoint(x: 36, y: 32)
        case .sprout, .crown: CGPoint(x: 37, y: 38)
        case .heart: CGPoint(x: 37, y: 28)
        case .flame: CGPoint(x: 35, y: 39)
        case .fish: CGPoint(x: 46, y: 30)
        case .mushroom: CGPoint(x: 36, y: 26)
        case .planet: CGPoint(x: 32, y: 24)
        case .bat: CGPoint(x: 32, y: 32)
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for side: CGFloat in [-1, 1] {
            let x = center.x + side * 6.6, y = center.y - (style.eyes == .glance ? side * 1.6 : 0)
            var stroke = Path()
            switch style.eyes {
            case .calm:
                stroke.move(to: CGPoint(x: x - 3, y: y))
                stroke.addLine(to: CGPoint(x: x + 3, y: y))
            case .squeeze:
                stroke.move(to: CGPoint(x: x + side * 2.5, y: y - 3.5))
                stroke.addLine(to: CGPoint(x: x - side * 2.5, y: y))
                stroke.addLine(to: CGPoint(x: x + side * 2.5, y: y + 3.5))
            case .sparkle:
                path.move(to: CGPoint(x: x, y: y - 6))
                for (dx, dy): (CGFloat, CGFloat) in [(1.8,-1.8), (5.5,0), (1.8,1.8), (0,6),
                                                     (-1.8,1.8), (-5.5,0), (-1.8,-1.8)] {
                    path.addLine(to: CGPoint(x: x + dx, y: y + dy))
                }
                path.closeSubpath()
                continue
            case .love:
                path.move(to: CGPoint(x: x, y: y + 5))
                path.addCurve(to: CGPoint(x: x, y: y - 2), control1: CGPoint(x: x - 10, y: y - 3),
                              control2: CGPoint(x: x - 3, y: y - 7))
                path.addCurve(to: CGPoint(x: x, y: y + 5), control1: CGPoint(x: x + 3, y: y - 7),
                              control2: CGPoint(x: x + 10, y: y - 3))
                path.closeSubpath()
                continue
            case .wink where side > 0, .grin, .sleepy:
                let sign: CGFloat = style.eyes == .sleepy ? -1 : 1
                stroke.move(to: CGPoint(x: x - 3.3, y: y + sign))
                stroke.addQuadCurve(to: CGPoint(x: x + 3.3, y: y + sign),
                                    control: CGPoint(x: x, y: y - sign * 5.5))
            case .glance, .round, .focus, .wink:
                let round = style.eyes == .round || style.eyes == .wink
                let width: CGFloat = round ? 6.6 : 5
                let height: CGFloat = round ? 7.6 : 11
                let eye = Path(roundedRect: CGRect(x: -width / 2, y: -height / 2, width: width, height: height), cornerRadius: width / 2)
                let angle: CGFloat = style.eyes == .focus ? side * 0.4 : (round ? 0 : -0.42)
                path.addPath(eye, transform: CGAffineTransform(translationX: x, y: y).rotated(by: angle))
                continue
            }
            path.addPath(stroke.strokedPath(StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)))
        }
        return path.applying(CGAffineTransform(scaleX: rect.width / 64, y: rect.height / 64))
    }
}

/// The render server plays both tracks. Nothing invalidates a SwiftUI row per frame.
private final class AvatarEyesLayer: AnimationLayerView {
    private let face = CAShapeLayer()
    private var style: MemberAvatarStyle?
    private var active = false
    private var hovered = false
    private let phase = Double.random(in: 0..<1)

    func configure(_ next: MemberAvatarStyle, ink: NSColor, active: Bool, hovered: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if face.superlayer == nil { hostLayer.addSublayer(face) }
        face.fillColor = ink.cgColor
        guard style != next || self.active != active || self.hovered != hovered else { return }
        style = next
        self.active = active
        self.hovered = hovered
        face.path = nil
        layoutLayers()
    }

    override func layoutLayers() {
        guard let style, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? 2
        guard face.path == nil || face.bounds != bounds || face.contentsScale != scale else { return }
        let eyes = AvatarEyes(style: style)
        face.bounds = bounds
        face.anchorPoint = CGPoint(x: eyes.center.x / 64, y: eyes.center.y / 64)
        face.position = CGPoint(x: bounds.width * face.anchorPoint.x, y: bounds.height * face.anchorPoint.y)
        face.contentsScale = scale
        face.path = eyes.path(in: bounds).cgPath
        updateMotion()
    }

    override func movedToWindow() { updateMotion() }
    override func teardown() { face.removeAllAnimations() }

    private func updateMotion() {
        face.removeAllAnimations()
        guard window != nil, face.path != nil, let style else { return }
        let duration = (active ? 2.2 : 5.4) + phase * 1.1
        func track(_ key: String, _ values: [CGFloat], _ times: [NSNumber]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.keyTimes = times
            animation.duration = duration
            animation.timeOffset = phase * duration
            animation.preferredFrameRateRange = DecorationFrameRate.range
            animation.repeatCount = .infinity
            face.add(animation, forKey: key)
        }
        track("transform.scale.y", [1, 1, 0.11, 1, 1], [0, 0.46, 0.48, 0.51, 1])
        let distance = bounds.width * style.form.travel
        track("transform.translation.x", [0, 0, -distance, -distance, 0, 0], [0, 0.16, 0.22, 0.47, 0.54, 1])
        if active || hovered {
            track("transform.translation.y", [0, -distance, 0, -distance / 2, 0, 0], [0, 0.1, 0.2, 0.28, 0.36, 1])
        }
    }
}
