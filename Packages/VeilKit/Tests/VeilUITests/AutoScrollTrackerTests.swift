import CoreGraphics
import Testing
@testable import VeilUI

@Suite struct AutoScrollTrackerTests {
    private func metrics(content: CGFloat, viewport: CGFloat, minY: CGFloat) -> ScrollViewportMetrics {
        ScrollViewportMetrics(
            contentHeight: content,
            viewportHeight: viewport,
            visibleMinY: minY,
            visibleMaxY: minY + viewport
        )
    }

    @Test func contentGrowthWhileFollowingTriggersNonAnimatedScroll() {
        var tracker = AutoScrollTracker(following: true)
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0) == .none)
        #expect(tracker.isFollowing)

        let action = tracker.handleMetrics(metrics(content: 1120, viewport: 400, minY: 600), now: 1.1)
        #expect(action == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
    }

    @Test func multiFrameProgrammaticSettlementInsideGuardDoesNotDisengageOrSpam() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Large single-frame growth triggers scroll and arms guard.
        #expect(tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 600), now: 1.05) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)

        // Intermediate settlement frame moving down toward bottom (still > 24pt from bottom).
        #expect(tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 720), now: 1.10) == .none)
        #expect(tracker.isFollowing)

        // Reaches bottom -> clears guard cleanly.
        #expect(tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 800), now: 1.15) == .none)
        #expect(tracker.isFollowing)
        #expect(tracker.isNearBottom)
    }

    @Test func staticUpwardUserScrollImmediatelyDisengages() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 800), now: 1.0)

        let action = tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 760), now: 1.1)
        #expect(action == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func simultaneousContentGrowthAndUpwardUserScrollImmediatelyDisengages() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Streaming adds 80pt at bottom while user scrolls up 30pt.
        let action = tracker.handleMetrics(metrics(content: 1080, viewport: 400, minY: 570), now: 1.05)
        #expect(action == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func contentShrinkageAndViewportExpansionAtBottomDoNotDisengage() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Composer shrinks -> viewport expands from 400 to 460; minY clamps down to 540, maxY stays 1000.
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 460, minY: 540), now: 1.1) == .none)
        #expect(tracker.isFollowing)

        // Collapsing an activity group shrinks content from 1000 to 850; minY clamps to 390, maxY stays 850.
        #expect(tracker.handleMetrics(metrics(content: 850, viewport: 460, minY: 390), now: 1.2) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func bottomRubberBandOverscrollAndSnapBackDoNotDisengage() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Overscroll past bottom (maxY = 1020 -> distanceFromBottom = 0).
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 620), now: 1.05) == .none)
        #expect(tracker.isFollowing)

        // Snap back to 600 (minYDelta = -20, distDelta = 0).
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.10) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func layoutSettlingFromBeyondTheOldBottomIsNotAnUpwardScroll() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 1370, viewport: 938, minY: 432), now: 1)
        // A lazy stack can report the old offset for a frame after a height correction.
        _ = tracker.handleMetrics(metrics(content: 1370, viewport: 938, minY: 997), now: 1.1)
        let resized = metrics(content: 1887, viewport: 938, minY: 432)
        #expect(tracker.handleMetrics(resized, now: 1.2) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
    }

    @Test func gentleUpwardScrollWithinThresholdStaysDisengagedUntilDownwardScroll() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)
        #expect(tracker.handleScrollPhase(interacting: true, now: 1.02) == .none)

        // User nudges up 12pt (still within 24pt bottomThreshold).
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 588), now: 1.05) == .none)
        #expect(!tracker.isFollowing)

        // Interaction ends while still within 24pt, but last scroll was upward -> stay disengaged.
        #expect(tracker.handleScrollPhase(interacting: false, now: 1.10) == .none)
        #expect(!tracker.isFollowing)

        // User scrolls back down toward bottom -> re-engages.
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 598), now: 1.20) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func smallWheelStepsDoNotSnapBackBetweenScrollPhases() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 1601, viewport: 938, minY: 663), now: 0)
        // A mouse can deliver a complete interaction for each few-point step.
        for step in 1...10 {
            let now = Double(step)
            _ = tracker.handleScrollPhase(interacting: true, now: now)
            let position = metrics(content: 1601, viewport: 938, minY: 663 - 3 * CGFloat(step))
            #expect(tracker.handleMetrics(position, now: now + 0.01) == .none)
            #expect(tracker.handleScrollPhase(interacting: false, now: now + 0.02) == .none)
            #expect(!tracker.isFollowing)
        }
        #expect(tracker.shouldShowJumpToBottom)
        #expect(tracker.handleContentSignal(now: 11) == .none)
    }

    @Test func preciseTrackpadScrollCanLeaveAndReturnToBottom() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 0)
        _ = tracker.handleScrollPhase(interacting: true, now: 1)
        for offset in 1...30 {
            _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: CGFloat(600 - offset)), now: 1.1)
        }
        #expect(tracker.handleScrollPhase(interacting: false, now: 1.2) == .none)
        #expect(!tracker.isFollowing)
        _ = tracker.handleScrollPhase(interacting: true, now: 2)
        for offset in (0..<30).reversed() {
            _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: CGFloat(600 - offset)), now: 2.1)
        }
        #expect(tracker.handleScrollPhase(interacting: false, now: 2.2) == .none)
        #expect(tracker.isFollowing)
        #expect(tracker.handleMetrics(metrics(content: 1050, viewport: 400, minY: 600), now: 3) == .scrollToBottom(animated: false))
    }

    @Test func activeUserInteractionSuppressesProgrammaticScrollUntilIdle() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)
        #expect(tracker.handleScrollPhase(interacting: true, now: 1.05) == .none)

        // Content arrives while finger/mouse is dragging near bottom -> suppressed during interaction.
        #expect(tracker.handleContentSignal(now: 1.08) == .none)
        #expect(tracker.handleMetrics(metrics(content: 1060, viewport: 400, minY: 600), now: 1.10) == .none)
        #expect(tracker.isFollowing)

        // Interaction finishes while still following and behind bottom -> catches up.
        #expect(tracker.handleScrollPhase(interacting: false, now: 1.20) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
    }

    @Test func pauseFollowingAndAnimatedJumpToBottomWithUpwardCancel() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1600), now: 1.0)

        tracker.pauseFollowing()
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1000), now: 1.05)
        #expect(!tracker.isFollowing)
        #expect(tracker.handleContentSignal(now: 1.10) == .none)

        // Explicit jump to bottom protects mid-animation frames moving downward.
        #expect(tracker.requestScrollToBottom(animated: true, now: 2.0) == .scrollToBottom(animated: true))
        #expect(tracker.isFollowing)
        #expect(tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1200), now: 2.10) == .none)
        #expect(tracker.isFollowing)

        // If user scrolls up mid-animation, immediately cancel following.
        #expect(tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1150), now: 2.15) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func resetClearsPreviousThreadMetricsAndJumpButtonThresholds() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1600), now: 0.9)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1000), now: 1.0)
        #expect(!tracker.isFollowing)
        #expect(tracker.shouldShowJumpToBottom)

        // Switch thread -> reset clears old minY=1000 so smaller minY=100 is not mistaken for upward scroll.
        tracker.reset(following: true)
        #expect(tracker.isFollowing)
        #expect(!tracker.shouldShowJumpToBottom)
        #expect(tracker.handleMetrics(metrics(content: 500, viewport: 400, minY: 0), now: 2.0) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)

        // Small scrollRange <= 120 never shows jump button even when disengaged.
        _ = tracker.handleMetrics(metrics(content: 500, viewport: 400, minY: 100), now: 2.1)
        _ = tracker.handleMetrics(metrics(content: 500, viewport: 400, minY: 20), now: 2.2)
        #expect(!tracker.isFollowing)
        #expect(!tracker.shouldShowJumpToBottom)
    }

    @Test func autoFollowDisabledDoesNotEmitScrollActions() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)
        #expect(tracker.handleContentSignal(autoFollowEnabled: false, now: 1.05) == .none)
        #expect(tracker.handleMetrics(metrics(content: 1100, viewport: 400, minY: 600), autoFollowEnabled: false, now: 1.1) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func topOverflowTracksViewportOffsetBeyondThreshold() {
        #expect(!metrics(content: 600, viewport: 280, minY: 0).hasTopOverflow)
        #expect(!metrics(content: 600, viewport: 280, minY: 2).hasTopOverflow)
        #expect(metrics(content: 600, viewport: 280, minY: 3).hasTopOverflow)
        #expect(metrics(content: 600, viewport: 280, minY: 120).hasTopOverflow)
    }
}
