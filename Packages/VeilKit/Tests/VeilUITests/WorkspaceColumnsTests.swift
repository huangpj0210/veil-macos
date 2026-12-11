#if canImport(AppKit)
import AppKit
#endif
import Foundation
import SwiftUI
import Testing
@testable import VeilUI

@Suite struct WorkspaceColumnsTests {
    @Test func defaultWindowHonorsPreferredWidths() {
        let layout = WorkspaceColumns(width: 1320, sidebar: 264, inspector: .expanded(preferredWidth: 560))
        #expect(layout.sidebarWidth == 264)
        #expect(layout.inspectorWidth == 560)
        #expect(layout.conversationWidth == 444)

        let hidden = WorkspaceColumns(width: 1320, sidebar: 264, inspector: .hidden)
        #expect(hidden.inspectorWidth == 0)
        #expect(hidden.conversationWidth == 1004)
        #expect(hidden.conversationInset == 32)
    }

    @Test func fullHeightPanesFitAtMinimumWindowWidth() {
        let layout = WorkspaceColumns(width: 960, sidebar: 380, inspector: .expanded(preferredWidth: 1400))
        #expect(layout.sidebarWidth == 200)
        #expect(layout.inspectorWidth == 380)
        #expect(layout.conversationWidth == 328)
        #expect(layout.conversationInset == 16)
        #expect(layout.inspectorRange == 380...380)
        #expect(layout.sidebarRange == 200...200)
    }

    @Test func hiddenPanesReturnTheirSpaceToTheEditor() {
        let layout = WorkspaceColumns(width: 960, sidebar: nil, inspector: .expanded(preferredWidth: 1400))
        #expect(layout.inspectorWidth == 528)
        #expect(layout.conversationWidth == 432)
        let editor = WorkspaceColumns(width: 960, sidebar: nil, inspector: .hidden)
        #expect(editor.conversationWidth == 960)
    }

    @Test func resizingPreservesTheReadingColumnAndClampsBothDragRanges() {
        for width in stride(from: CGFloat(960), through: 2400, by: 16) {
            let layout = WorkspaceColumns(width: width, sidebar: 500, inspector: .expanded(preferredWidth: 2000))
            #expect(layout.sidebarRange.contains(layout.sidebarWidth))
            #expect(layout.inspectorRange.contains(layout.inspectorWidth))
            #expect(layout.sidebarWidth <= VeilTheme.Metrics.sidebarMaxWidth)
            #expect(layout.inspectorWidth <= 1400)
            #expect(layout.conversationWidth >= min(width - (VeilTheme.Metrics.sidebarMinWidth + VeilTheme.Metrics.railWidth) - 380, 432))
            #expect(layout.conversationWidth + layout.inspectorWidth + layout.sidebarWidth + VeilTheme.Metrics.railWidth == width)
        }
    }

    @Test func floatingPlanAnchorsTopLeftInWideLeftGutterAndClearsTurnScrubber() {
        let wideNoScrubber = FloatingPlanLayout(conversationWidth: 1272, conversationInset: 32, showsTurnScrubber: false)
        #expect(wideNoScrubber.leftBlankWidth == 256)
        #expect(wideNoScrubber.placement == .leftGutter(leading: 16, top: 12, cardWidth: 228))

        let wideWithScrubber = FloatingPlanLayout(conversationWidth: 1272, conversationInset: 32, showsTurnScrubber: true)
        // Scrubber clearance: max(16, (32 - 22) + 24) = 34; usable = 256 - 34 - 12 = 210
        #expect(wideWithScrubber.placement == .leftGutter(leading: 34, top: 12, cardWidth: 210))

        // Ultra-wide clamps cardWidth at 260 while staying anchored at top-left
        let ultraWide = FloatingPlanLayout(conversationWidth: 1600, conversationInset: 32, showsTurnScrubber: true)
        #expect(ultraWide.leftBlankWidth == 420)
        #expect(ultraWide.placement == .leftGutter(leading: 34, top: 12, cardWidth: 260))
    }

    @Test func floatingPlanDocksAboveComposerWhenLeftGutterIsTooNarrow() {
        let narrow = FloatingPlanLayout(conversationWidth: 960, conversationInset: 32, showsTurnScrubber: true)
        // leftBlank = (960 - 760) / 2 = 100; usable = 100 - 34 - 12 = 54 < 160
        #expect(narrow.leftBlankWidth == 100)
        #expect(narrow.placement == .aboveComposer)

        let veryNarrow = FloatingPlanLayout(conversationWidth: 240, conversationInset: 16, showsTurnScrubber: false)
        #expect(veryNarrow.placement == .aboveComposer)
    }

    #if canImport(AppKit)
    @MainActor
    @Test func cappedHeightLayoutShrinksToIntrinsicContentAndCapsOverflow() {
        final class Box {
            var panelHeight: CGFloat = 0
            var firstItemMinY: CGFloat = 0
            var topLeftFrame: CGRect = .zero
        }

        func measureDocked(stepCount: Int) -> (height: CGFloat, firstItemMinY: CGFloat) {
            let box = Box()
            let steps = VStack(alignment: .leading, spacing: 7) {
                ForEach(0..<stepCount, id: \.self) { idx in
                    Text(verbatim: "Step \(idx + 1)")
                        .font(.system(size: 12.5))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.frame(in: .named("panel")).minY
                        } action: { minY in
                            if idx == 0 { box.firstItemMinY = minY }
                        }
                }
            }

            let root = GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    Color.clear
                    VStack(spacing: 0) {
                        CappedHeightLayout(maxHeight: 320) {
                            VStack(alignment: .leading, spacing: 8) {
                                Capsule().frame(height: 2.5)
                                ViewThatFits(in: .vertical) {
                                    steps
                                    Color.clear.frame(minHeight: 0, maxHeight: .infinity)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 2)
                            .padding(.bottom, 10)
                        }
                        .coordinateSpace(name: "panel")
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { box.panelHeight = $0 }

                        Color.clear.frame(height: 100)
                    }
                    .frame(width: min(760, geo.size.width))
                }
            }

            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            host.layoutSubtreeIfNeeded()
            return (box.panelHeight, box.firstItemMinY)
        }

        let shortPlan = measureDocked(stepCount: 4)
        #expect(shortPlan.height > 60 && shortPlan.height < 160)
        // First step sits right under top padding (2) + progress bar (2.5) + spacing (8) = 12.5, not centered at ~100+
        #expect(shortPlan.firstItemMinY < 20)

        let longPlan = measureDocked(stepCount: 30)
        #expect(abs(longPlan.height - 320) <= 1)

        // Verify top-left overlay placement in wide pane (not vertically or horizontally centered)
        let box = Box()
        let overlayRoot = GeometryReader { geo in
            Color.clear
                .frame(width: geo.size.width, height: geo.size.height)
                .overlay(alignment: .topLeading) {
                    CappedHeightLayout(maxHeight: max(160, geo.size.height - 28)) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: "Plan 4/4")
                            ForEach(0..<4, id: \.self) { idx in
                                Text(verbatim: "Step \(idx + 1)")
                            }
                        }
                        .padding(12)
                        .frame(width: 260, alignment: .leading)
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("pane")) } action: { box.topLeftFrame = $0 }
                    .padding(.top, 12)
                    .padding(.leading, 34)
                }
        }
        .coordinateSpace(name: "pane")

        let overlayHost = NSHostingView(rootView: overlayRoot)
        overlayHost.frame = NSRect(x: 0, y: 0, width: 1600, height: 800)
        overlayHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        overlayHost.layoutSubtreeIfNeeded()

        #expect(abs(box.topLeftFrame.minX - 34) <= 1)
        #expect(abs(box.topLeftFrame.minY - 12) <= 1)
        #expect(abs(box.topLeftFrame.width - 260) <= 1)
        #expect(box.topLeftFrame.height < 220)
    }
    #endif

    @Test func fullWidthInspectorHidesConversationAndFillsRemainingSpace() {
        let withSidebar = WorkspaceColumns(width: 1320, sidebar: 264, inspector: .fullWidth)
        #expect(withSidebar.hidesConversation == true)
        #expect(withSidebar.conversationWidth == 0)
        #expect(withSidebar.sidebarWidth == 264)
        #expect(withSidebar.inspectorWidth == 1004)
        #expect(withSidebar.inspectorRange == 1004...1004)

        let withoutSidebar = WorkspaceColumns(width: 1320, sidebar: nil, inspector: .fullWidth)
        #expect(withoutSidebar.hidesConversation == true)
        #expect(withoutSidebar.conversationWidth == 0)
        #expect(withoutSidebar.sidebarWidth == 0)
        #expect(withoutSidebar.inspectorWidth == 1320)
        #expect(withoutSidebar.inspectorRange == 1320...1320)

        let minWindow = WorkspaceColumns(width: 960, sidebar: 264, inspector: .fullWidth)
        #expect(minWindow.hidesConversation == true)
        #expect(minWindow.sidebarWidth == 264)
        #expect(minWindow.inspectorWidth == 644)
        #expect(minWindow.conversationWidth == 0)

        for width in stride(from: CGFloat(960), through: 2400, by: 16) {
            let layout = WorkspaceColumns(width: width, sidebar: 264, inspector: .fullWidth)
            #expect(layout.hidesConversation == true)
            #expect(layout.conversationWidth == 0)
            #expect(layout.inspectorWidth + layout.sidebarWidth + VeilTheme.Metrics.railWidth == width)
        }
    }
}
