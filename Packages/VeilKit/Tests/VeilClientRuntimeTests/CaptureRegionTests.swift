import CoreGraphics
import Foundation
import Testing
import VeilClientRuntime

@Suite struct CaptureRegionTests {
    let display = CGSize(width: 300, height: 180)
    let source = CGSize(width: 900, height: 540)

    @Test func reverseDragClampsAndRoundsInwards() {
        let crop = CaptureRegion.pixels(from: CGPoint(x: 310, y: 88.5), to: CGPoint(x: 12.2, y: -5),
                                        display: display, source: source)
        #expect(crop == CGRect(x: 37, y: 0, width: 863, height: 265))
    }

    @Test func invalidAndTinyDragsCannotAttachTheEntireFrame() {
        for end in [CGPoint(x: 0.5, y: 30), CGPoint(x: -30, y: -40), CGPoint(x: CGFloat.nan, y: 90)] {
            #expect(CaptureRegion.pixels(from: .zero, to: end, display: display, source: source) == nil)
        }
        #expect(CaptureRegion.pixels(from: .zero, to: CGPoint(x: 72, y: 42), display: .zero, source: source) == nil)
    }
}
