import Foundation
import Testing
@testable import VeilUI

@Suite struct ThinkingOrbTests {
    @Test func glyphPointsAreSymmetricAndWellSpacedInBounds() {
        let points = ThinkingOrbGeometry.glyphPoints
        #expect(points.count == 25)

        let pointSet = Set(points.map { "\($0.x),\($0.y)" })
        for point in points {
            #expect(point.x >= 0 && point.x <= ThinkingOrbGeometry.canvasExtent)
            #expect(point.y >= 0 && point.y <= ThinkingOrbGeometry.canvasExtent)
            let mirroredX = ThinkingOrbGeometry.canvasExtent - point.x
            #expect(pointSet.contains("\(mirroredX),\(point.y)"), "missing mirror for (\(point.x), \(point.y))")
        }

        for i in points.indices {
            for j in (i + 1)..<points.count {
                let dx = points[i].x - points[j].x
                let dy = points[i].y - points[j].y
                let dist = hypot(dx, dy)
                #expect(dist >= 2.0, "points \(i) and \(j) too close: \(dist)")
            }
        }
    }

    @Test func morphFactorFollowsCycleAndRepeatsPeriodically() {
        #expect(ThinkingOrbGeometry.morphFactor(at: 0.0) == 0.0)
        #expect(ThinkingOrbGeometry.morphFactor(at: 4.999) == 0.0)
        #expect(abs(ThinkingOrbGeometry.morphFactor(at: 5.648) - 0.5) < 1e-6)
        #expect(ThinkingOrbGeometry.morphFactor(at: 6.296) == 1.0)
        #expect(ThinkingOrbGeometry.morphFactor(at: 7.0) == 1.0)
        #expect(abs(ThinkingOrbGeometry.morphFactor(at: 7.556) - 0.5) < 1e-6)
        #expect(ThinkingOrbGeometry.morphFactor(at: 7.952) == 0.0)
        #expect(ThinkingOrbGeometry.morphFactor(at: 8.239) == 0.0)

        // Next cycle repeats cleanly
        let cycle = ThinkingOrbGeometry.cyclePeriod
        #expect(abs(ThinkingOrbGeometry.morphFactor(at: cycle + 5.648) - 0.5) < 1e-6)
        #expect(ThinkingOrbGeometry.morphFactor(at: cycle + 6.7) == 1.0)
        #expect(ThinkingOrbGeometry.morphFactor(at: cycle + 1.0) == 0.0)
    }

    @Test func sphereStateHasThirtyFiveVisibleDotsWithDepthOpacity() {
        let dots = ThinkingOrbGeometry.dots(elapsed: 0.0, rotationTime: 0.0)
        #expect(dots.count == 105)

        let visible = dots.filter { $0.opacity > 0.0 }
        #expect(visible.count == 35)

        for dot in dots {
            #expect(dot.x.isFinite && dot.y.isFinite)
            #expect(dot.x >= 1.5 - 1e-9 && dot.x <= 18.5 + 1e-9)
            #expect(dot.y >= 1.5 - 1e-9 && dot.y <= 18.5 + 1e-9)
            if dot.opacity > 0.0 {
                #expect(dot.opacity >= 0.35 - 1e-9 && dot.opacity <= 0.95 + 1e-9)
            } else {
                #expect(dot.opacity == 0.0)
            }
        }
    }

    @Test func glyphHoldStateMatchesGlyphPointsExactly() {
        let dots = ThinkingOrbGeometry.dots(elapsed: 6.7, rotationTime: 1.2)
        #expect(dots.count == 105)

        let visible = dots.filter { $0.opacity > 0.0 }
        let hidden = dots.filter { $0.opacity == 0.0 }
        #expect(visible.count == 25)
        #expect(hidden.count == 80)

        for dot in visible {
            #expect(dot.opacity == 1.0)
        }

        let visiblePoints = Set(visible.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" })
        let expectedPoints = Set(ThinkingOrbGeometry.glyphPoints.map { "\(Int($0.x)),\(Int($0.y))" })
        #expect(visiblePoints == expectedPoints)
    }

    @Test func midMorphProducesFiniteBoundedCoordinatesAndOpacities() {
        let dots = ThinkingOrbGeometry.dots(elapsed: 5.648, rotationTime: 0.7)
        #expect(dots.count == 105)
        for dot in dots {
            #expect(dot.x.isFinite && dot.y.isFinite && dot.opacity.isFinite)
            #expect(dot.opacity >= 0.0 && dot.opacity <= 1.0)
        }
    }

    @Test func staticGlyphDotsMatchGlyphPointsAtFullOpacity() {
        let staticDots = ThinkingOrbGeometry.staticGlyphDots
        #expect(staticDots.count == ThinkingOrbGeometry.glyphPoints.count)
        for (dot, point) in zip(staticDots, ThinkingOrbGeometry.glyphPoints) {
            #expect(dot.x == point.x)
            #expect(dot.y == point.y)
            #expect(dot.radius == ThinkingOrbGeometry.dotRadius)
            #expect(dot.opacity == 1.0)
        }
    }
}
