import Foundation
import SwiftUI

/// Pure geometry and animation curve for the 3D Fibonacci dot-sphere that
/// periodically morphs into Veil's dot-matrix "V" monogram.
enum ThinkingOrbGeometry {
    struct Point2D: Equatable, Sendable {
        let x: Double
        let y: Double
    }

    struct Dot: Equatable, Sendable {
        let x: Double
        let y: Double
        let radius: Double
        let opacity: Double
    }

    private struct Point3D: Sendable {
        let x: Double
        let y: Double
        let z: Double
    }

    static let canvasExtent: Double = 20.0
    static let particleCount: Int = 105
    static let sphereRadius: Double = 8.5
    static let dotRadius: Double = 0.55
    static let rotationPeriod: TimeInterval = 2.5
    static let cyclePeriod: TimeInterval = 8.24

    static let morphInStart: TimeInterval = 5.0
    static let morphInDuration: TimeInterval = 1.296
    static let holdEnd: TimeInterval = 7.160
    static let morphOutDuration: TimeInterval = 0.792

    /// 25 symmetric points forming Veil's rounded "V" in a 20×20 logical space.
    static let glyphPoints: [Point2D] = [
        Point2D(x: 3, y: 4), Point2D(x: 5, y: 4), Point2D(x: 15, y: 4), Point2D(x: 17, y: 4),
        Point2D(x: 4, y: 6), Point2D(x: 6, y: 6), Point2D(x: 14, y: 6), Point2D(x: 16, y: 6),
        Point2D(x: 5, y: 8), Point2D(x: 7, y: 8), Point2D(x: 13, y: 8), Point2D(x: 15, y: 8),
        Point2D(x: 6, y: 10), Point2D(x: 8, y: 10), Point2D(x: 12, y: 10), Point2D(x: 14, y: 10),
        Point2D(x: 7, y: 12), Point2D(x: 9, y: 12), Point2D(x: 11, y: 12), Point2D(x: 13, y: 12),
        Point2D(x: 8, y: 14), Point2D(x: 10, y: 14), Point2D(x: 12, y: 14),
        Point2D(x: 9, y: 16), Point2D(x: 11, y: 16),
    ]

    private static let spherePoints: [Point3D] = (0..<particleCount).map { index in
        let y = 1.0 - (Double(index) / Double(particleCount - 1)) * 2.0
        let r = sqrt(max(0.0, 1.0 - y * y))
        let theta = Double.pi * (3.0 - sqrt(5.0)) * Double(index)
        return Point3D(x: cos(theta) * r, y: y, z: sin(theta) * r)
    }

    static let targetMap: [Int: Point2D] = Dictionary(
        uniqueKeysWithValues: glyphPoints.enumerated().map { offset, point in
            let particleIndex = Int(floor(Double(offset) * Double(particleCount) / Double(glyphPoints.count)))
            return (particleIndex, point)
        }
    )

    static let staticGlyphDots: [Dot] = glyphPoints.map {
        Dot(x: $0.x, y: $0.y, radius: dotRadius, opacity: 1.0)
    }

    static func easeInOutCubic(_ t: Double) -> Double {
        let clamped = min(max(t, 0.0), 1.0)
        if clamped < 0.5 {
            return 4.0 * clamped * clamped * clamped
        }
        return 1.0 - pow(-2.0 * clamped + 2.0, 3.0) / 2.0
    }

    static func morphFactor(at elapsed: TimeInterval) -> Double {
        let raw = elapsed.truncatingRemainder(dividingBy: cyclePeriod)
        let cycle = raw < 0 ? raw + cyclePeriod : raw
        let morphInEnd = morphInStart + morphInDuration
        let morphOutEnd = holdEnd + morphOutDuration

        if cycle < morphInStart {
            return 0.0
        } else if cycle < morphInEnd {
            return easeInOutCubic((cycle - morphInStart) / morphInDuration)
        } else if cycle < holdEnd {
            return 1.0
        } else if cycle < morphOutEnd {
            return 1.0 - easeInOutCubic((cycle - holdEnd) / morphOutDuration)
        } else {
            return 0.0
        }
    }

    static func dots(elapsed: TimeInterval, rotationTime: TimeInterval) -> [Dot] {
        let s = morphFactor(at: elapsed)
        let angle = (rotationTime / rotationPeriod) * 2.0 * Double.pi
        let cosA = cos(angle)
        let sinA = sin(angle)
        let center = canvasExtent * 0.5

        return (0..<particleCount).map { index in
            let p = spherePoints[index]
            let fx = center + sphereRadius * (p.x * cosA + p.z * sinA)
            let fy = center - sphereRadius * p.y
            let depth = (-p.x * sinA + p.z * cosA + 1.0) * 0.5
            let baseOpacity = (index % 3 == 0) ? (0.35 + 0.6 * depth) : 0.0

            let g: Double = if s == 0.0 || s == 1.0 {
                s
            } else {
                min(max(s + (Double(index) / Double(particleCount) - 0.5) * 0.06, 0.0), 1.0)
            }

            let target = targetMap[index]
            let tx = target?.x ?? fx
            let ty = target?.y ?? fy
            let dx = tx - fx
            let dy = ty - fy
            let dist = max(hypot(dx, dy), 1.0)
            let arc = sin(Double.pi * g) * 0.45 * (index % 2 == 1 ? 1.0 : -1.0)

            let cx = fx + dx * g - (dy / dist) * arc
            let cy = fy + dy * g + (dx / dist) * arc
            let targetOpacity = target != nil ? 1.0 : 0.0
            let opacity = baseOpacity + (targetOpacity - baseOpacity) * g

            return Dot(x: cx, y: cy, radius: dotRadius, opacity: opacity)
        }
    }
}

/// Animated 3D Fibonacci dot-sphere indicator matching ZCode's thinking orb,
/// periodically morphing into Veil's dot-matrix "V" monogram.
public struct ThinkingOrbView: View {
    public var size: CGFloat
    public var color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(size: CGFloat = 18, color: Color = VeilTheme.badge) {
        self.size = size
        self.color = color
    }

    public var body: some View {
        // Drawn by `OrbLayerView` (LayerAnimations.swift): GPU-drawn dot layers, not a per-frame Canvas.
        AnimationLayer(make: { OrbLayerView() }) { view, environment in
            view.color = color.resolve(in: environment).cgColor
            view.reduceMotion = reduceMotion
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
