import Foundation
import SwiftUI

/// Quantized layout snapshot of a scroll view's content and visible viewport.
public struct ScrollViewportMetrics: Equatable, Sendable {
    public let contentHeight: CGFloat
    public let viewportHeight: CGFloat
    public let visibleMinY: CGFloat
    public let visibleMaxY: CGFloat

    public init(contentHeight: CGFloat, viewportHeight: CGFloat, visibleMinY: CGFloat, visibleMaxY: CGFloat) {
        self.contentHeight = max(0, contentHeight)
        self.viewportHeight = max(0, viewportHeight)
        self.visibleMinY = visibleMinY
        self.visibleMaxY = visibleMaxY
    }

    /// Total scrollable distance in points.
    public var scrollRange: CGFloat {
        max(0, contentHeight - viewportHeight)
    }

    /// Ignore elastic overscroll and stale offsets while a lazy stack is resizing.
    fileprivate var boundedMinY: CGFloat {
        min(scrollRange, max(0, visibleMinY))
    }

    /// Distance from the bottom edge of the visible viewport to the end of content.
    public var distanceFromBottom: CGFloat {
        max(0, contentHeight - visibleMaxY)
    }

    /// Whether content is scrolled past the top edge of the viewport.
    public var hasTopOverflow: Bool {
        visibleMinY > 2
    }

    /// Quantizes layout bounds to 1 pt to prevent sub-pixel layout feedback churn.
    public static func quantized(contentHeight: CGFloat, visibleBounds: CGRect) -> ScrollViewportMetrics {
        ScrollViewportMetrics(
            contentHeight: max(0, contentHeight.rounded()),
            viewportHeight: max(0, visibleBounds.height.rounded()),
            visibleMinY: visibleBounds.minY.rounded(),
            visibleMaxY: visibleBounds.maxY.rounded()
        )
    }
}

/// Pure, deterministic state machine coordinating auto-scroll following without
/// fighting user scrolling, layout shrinkage, or multi-frame programmatic jumps.
public struct AutoScrollTracker: Sendable {
    /// Scroll action emitted by state transitions.
    public enum Action: Equatable, Sendable {
        case none
        case scrollToBottom(animated: Bool)
    }

    public let bottomThreshold: CGFloat
    public let upwardScrollTolerance: CGFloat
    public let jumpButtonMinRange: CGFloat
    public let programmaticGuardDuration: TimeInterval

    public private(set) var isFollowing: Bool
    public private(set) var scrollRange: CGFloat = 0
    public private(set) var distanceFromBottom: CGFloat = 0
    public private(set) var isUserInteracting: Bool = false

    private var lastMetrics: ScrollViewportMetrics?
    private var programmaticDeadline: TimeInterval?
    private var lastUserScrollWasUpward = false

    public init(
        following: Bool = true,
        bottomThreshold: CGFloat = 24,
        upwardScrollTolerance: CGFloat = 4,
        jumpButtonMinRange: CGFloat = 120,
        programmaticGuardDuration: TimeInterval = 0.45
    ) {
        self.isFollowing = following
        self.bottomThreshold = bottomThreshold
        self.upwardScrollTolerance = upwardScrollTolerance
        self.jumpButtonMinRange = jumpButtonMinRange
        self.programmaticGuardDuration = programmaticGuardDuration
    }

    /// Whether the viewport is within `bottomThreshold` points of the bottom.
    public var isNearBottom: Bool {
        distanceFromBottom <= bottomThreshold
    }

    /// Whether a floating "jump to bottom" affordance should be presented.
    public var shouldShowJumpToBottom: Bool {
        !isFollowing && scrollRange > jumpButtonMinRange && distanceFromBottom > bottomThreshold
    }

    /// Resets cached geometry and interaction state (e.g. when switching threads).
    public mutating func reset(following: Bool) {
        isFollowing = following
        scrollRange = 0
        distanceFromBottom = 0
        isUserInteracting = false
        lastMetrics = nil
        programmaticDeadline = nil
        lastUserScrollWasUpward = false
    }

    /// Disengages auto-follow before an explicit jump away from the bottom.
    public mutating func pauseFollowing() {
        isFollowing = false
        programmaticDeadline = nil
    }

    /// Re-engages auto-follow and arms the programmatic scroll guard.
    @discardableResult
    public mutating func requestScrollToBottom(animated: Bool, now: TimeInterval) -> Action {
        isFollowing = true
        isUserInteracting = false
        lastUserScrollWasUpward = false
        programmaticDeadline = now + programmaticGuardDuration
        return .scrollToBottom(animated: animated)
    }

    /// Updates active user scroll interaction state from `ScrollPhase`.
    public mutating func handleScrollPhase(
        interacting: Bool,
        autoFollowEnabled: Bool = true,
        now: TimeInterval
    ) -> Action {
        let wasInteracting = isUserInteracting
        isUserInteracting = interacting
        if interacting {
            programmaticDeadline = nil
            return .none
        }
        if wasInteracting {
            if isFollowing && autoFollowEnabled && distanceFromBottom > 1 {
                programmaticDeadline = now + programmaticGuardDuration
                return .scrollToBottom(animated: false)
            }
            if !isFollowing && isNearBottom && (!lastUserScrollWasUpward || scrollRange <= 1) {
                isFollowing = true
            }
        }
        return .none
    }

    /// Handles a content-update signal (such as a timeline revision bump) before or
    /// alongside layout measurement.
    public mutating func handleContentSignal(
        autoFollowEnabled: Bool = true,
        now: TimeInterval
    ) -> Action {
        guard autoFollowEnabled, isFollowing, !isUserInteracting else { return .none }
        if lastMetrics == nil || distanceFromBottom > 1 {
            programmaticDeadline = now + programmaticGuardDuration
            return .scrollToBottom(animated: false)
        }
        return .none
    }

    /// Processes quantized geometry updates and decides whether to follow the bottom.
    public mutating func handleMetrics(
        _ metrics: ScrollViewportMetrics,
        autoFollowEnabled: Bool = true,
        now: TimeInterval
    ) -> Action {
        let previous = lastMetrics
        lastMetrics = metrics
        scrollRange = metrics.scrollRange
        distanceFromBottom = metrics.distanceFromBottom

        guard metrics.contentHeight > 0, metrics.viewportHeight > 0 else {
            return .none
        }

        let nearBottom = metrics.distanceFromBottom <= bottomThreshold
        let contentOrRangeChanged: Bool
        let userScrolledUp: Bool
        let movedDown: Bool

        if let previous {
            let minYDelta = metrics.boundedMinY - previous.boundedMinY
            let distDelta = metrics.distanceFromBottom - previous.distanceFromBottom
            contentOrRangeChanged = abs(metrics.scrollRange - previous.scrollRange) > 0.5
                || abs(metrics.contentHeight - previous.contentHeight) > 0.5
            // A whole wheel interaction can be just one quantized point. Applying
            // the layout tolerance to it would snap back at the end of every step.
            let tolerance = isUserInteracting ? 0 : upwardScrollTolerance
            userScrolledUp = minYDelta < -tolerance && distDelta > tolerance
            movedDown = minYDelta > tolerance
        } else {
            contentOrRangeChanged = false
            userScrolledUp = false
            movedDown = false
        }

        if userScrolledUp {
            lastUserScrollWasUpward = true
            isFollowing = false
            programmaticDeadline = nil
            return .none
        }

        if movedDown || metrics.scrollRange <= 1 {
            lastUserScrollWasUpward = false
        }

        if nearBottom {
            programmaticDeadline = nil
        } else if let deadline = programmaticDeadline, deadline <= now {
            programmaticDeadline = nil
        }

        let inProgrammaticGuard = programmaticDeadline != nil

        if isUserInteracting {
            if nearBottom && !isFollowing && (!lastUserScrollWasUpward || metrics.scrollRange <= 1) {
                isFollowing = true
            }
            return .none
        }

        if isFollowing {
            if nearBottom {
                if autoFollowEnabled && contentOrRangeChanged && metrics.distanceFromBottom > 1 {
                    programmaticDeadline = now + programmaticGuardDuration
                    return .scrollToBottom(animated: false)
                }
                return .none
            }
            if autoFollowEnabled && (contentOrRangeChanged || inProgrammaticGuard || previous == nil) {
                if contentOrRangeChanged || previous == nil {
                    programmaticDeadline = now + programmaticGuardDuration
                    return .scrollToBottom(animated: false)
                }
                return .none
            }
            isFollowing = false
            return .none
        } else {
            if nearBottom && (!lastUserScrollWasUpward || metrics.scrollRange <= 1) {
                isFollowing = true
            }
            return .none
        }
    }
}

/// Non-observable box holding `AutoScrollTracker` so high-frequency geometry updates
/// never trigger SwiftUI view body re-evaluations.
@MainActor
public final class AutoScrollBox {
    public var tracker: AutoScrollTracker

    public init(following: Bool = true) {
        self.tracker = AutoScrollTracker(following: following)
    }

    public func reset(following: Bool) {
        tracker.reset(following: following)
    }

    public func pauseFollowing() {
        tracker.pauseFollowing()
    }

    @discardableResult
    public func requestScrollToBottom(animated: Bool) -> AutoScrollTracker.Action {
        tracker.requestScrollToBottom(animated: animated, now: ProcessInfo.processInfo.systemUptime)
    }

    public func handleScrollPhase(interacting: Bool, autoFollowEnabled: Bool = true) -> AutoScrollTracker.Action {
        tracker.handleScrollPhase(
            interacting: interacting,
            autoFollowEnabled: autoFollowEnabled,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    public func handleContentSignal(autoFollowEnabled: Bool = true) -> AutoScrollTracker.Action {
        tracker.handleContentSignal(
            autoFollowEnabled: autoFollowEnabled,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    public func handleMetrics(
        _ metrics: ScrollViewportMetrics,
        autoFollowEnabled: Bool = true
    ) -> AutoScrollTracker.Action {
        tracker.handleMetrics(
            metrics,
            autoFollowEnabled: autoFollowEnabled,
            now: ProcessInfo.processInfo.systemUptime
        )
    }
}

public extension View {
    /// Reports whether the user is actively dragging, tracking, or decelerating a scroll view
    /// on macOS 15+ / iOS 18+, while remaining a safe no-op on macOS 14 / iOS 17.
    @ViewBuilder
    func veilScrollInteractionObserver(_ onChange: @escaping (Bool) -> Void) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            onScrollPhaseChange { oldPhase, newPhase in
                let wasInteracting = oldPhase == .tracking || oldPhase == .interacting || oldPhase == .decelerating
                let isInteracting = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                if wasInteracting != isInteracting {
                    onChange(isInteracting)
                }
            }
        } else {
            self
        }
    }
}

/// Reusable auto-following vertical scroll container for bounded live logs and activity lists.
public struct AutoFollowingScrollView<Content: View>: View {
    let isLive: Bool
    let topFadeHeight: CGFloat
    private let content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var box = AutoScrollBox(following: true)
    @State private var showsTopFade = false

    private static var endAnchorID: String { "auto-scroll-end" }

    public init(isLive: Bool = true, topFadeHeight: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.isLive = isLive
        self.topFadeHeight = max(0, topFadeHeight)
        self.content = content()
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    content
                    Color.clear
                        .frame(height: 1)
                        .id(Self.endAnchorID)
                }
                .onGeometryChange(for: ScrollViewportMetrics?.self) { geometry in
                    guard let visible = geometry.bounds(of: .scrollView) else { return nil }
                    return ScrollViewportMetrics.quantized(
                        contentHeight: geometry.size.height,
                        visibleBounds: visible
                    )
                } action: { metrics in
                    guard let metrics else { return }
                    if topFadeHeight > 0 {
                        let shouldFade = metrics.hasTopOverflow
                        if showsTopFade != shouldFade { showsTopFade = shouldFade }
                    }
                    perform(box.handleMetrics(metrics, autoFollowEnabled: isLive), proxy: proxy)
                }
            }
            .veilScrollInteractionObserver { interacting in
                perform(box.handleScrollPhase(interacting: interacting, autoFollowEnabled: isLive), proxy: proxy)
            }
            .onAppear {
                if isLive {
                    box.reset(following: true)
                    perform(box.requestScrollToBottom(animated: false), proxy: proxy)
                } else {
                    box.reset(following: false)
                }
            }
            .onChange(of: isLive) { _, live in
                if !live {
                    box.pauseFollowing()
                } else if box.tracker.isNearBottom {
                    perform(box.requestScrollToBottom(animated: false), proxy: proxy)
                }
            }
            .mask {
                if showsTopFade, topFadeHeight > 0 {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: topFadeHeight)
                        Color.black
                    }
                } else {
                    Color.black
                }
            }
        }
    }

    private func perform(_ action: AutoScrollTracker.Action, proxy: ScrollViewProxy) {
        switch action {
        case .none:
            return
        case let .scrollToBottom(animated):
            if animated && !reduceMotion {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(Self.endAnchorID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(Self.endAnchorID, anchor: .bottom)
            }
        }
    }
}
