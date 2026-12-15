import Foundation
import Testing
@testable import VeilUI

@Suite struct InspectorTabStripTests {
    @Test func overflowStartsOnlyWhenPillsAndGapsNoLongerFit() {
        #expect(!InspectorTabLayout.needsScrolling(count: 1, width: 80))
        #expect(!InspectorTabLayout.needsScrolling(count: 3, width: 296))
        #expect(InspectorTabLayout.needsScrolling(count: 3, width: 295))
    }

    @Test func firstLastAndMiddleAreVisibleEvenAfterResizingOrJumping() {
        for width: CGFloat in [112, 155, 280, 540, 1400] {
            let layout = InspectorTabLayout(count: 500, width: width)
            #expect(layout.offset(at: 0) == 0)
            #expect(layout.offset(at: 499) == layout.limit)
            for index in [0, 1, 3, 250, 498, 499] {
                let visible = layout.visibleRange(at: CGFloat(index))
                let leading = CGFloat(index) * layout.stride - layout.offset(at: CGFloat(index))
                #expect(visible.contains(index))
                #expect(visible.count <= Int(ceil(width / layout.stride)) + 3)
                #expect(leading >= 0 && leading + layout.tabWidth <= width)
            }
        }
    }

    @Test func previewCanReverseAndCommitsOnlyOnceOnLift() {
        let layout = InspectorTabLayout(count: 30, width: 312)
        var swipe = InspectorTabSwipe()
        swipe.move(by: layout.stride * 5.2, from: 3, layout: layout)
        #expect(swipe.destination == 8)
        swipe.move(by: -layout.stride * 2.6, from: 3, layout: layout)
        #expect(swipe.destination == 6)
        #expect(swipe.finish(cancelled: false) == 6)
        #expect(swipe.finish(cancelled: false) == nil)
    }

    @Test func edgesClampWithoutOvershootAndSmallMovementsSnapBack() {
        let layout = InspectorTabLayout(count: 8, width: 310)
        var swipe = InspectorTabSwipe()
        swipe.move(by: -900, from: 2, layout: layout)
        #expect(swipe.destination == 0)
        swipe.move(by: layout.stride, from: 2, layout: layout)
        #expect(swipe.destination == 1)
        swipe.move(by: 2000, from: 2, layout: layout)
        #expect(swipe.destination == 7)
        swipe.move(by: -layout.stride, from: 2, layout: layout)
        #expect(swipe.finish(cancelled: false) == 6)
        swipe.move(by: 0.4 * layout.stride, from: 6, layout: layout)
        #expect(swipe.finish(cancelled: false) == 6)
    }

    @Test func cancellingAnInFlightPreviewDoesNotSelectAReplacementTab() {
        var swipe = InspectorTabSwipe()
        swipe.move(by: 670, from: 0, layout: InspectorTabLayout(count: 20, width: 260))
        #expect(swipe.destination == 5)
        #expect(swipe.finish(cancelled: true) == nil)
        #expect(swipe.position == nil)
        #expect(swipe.finish(cancelled: false) == nil)
    }
}
