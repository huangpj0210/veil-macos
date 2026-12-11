import SwiftUI

/// MAC-01. A window can be smaller than the one in which the user sized the
/// panes. Keep the preferred widths separate from what fits in this window.
public struct WorkspaceColumns: Equatable, Sendable {
    public enum Inspector: Equatable, Sendable {
        case hidden, expanded(preferredWidth: CGFloat), fullWidth
    }

    public let sidebarRange: ClosedRange<CGFloat>
    public let sidebarWidth: CGFloat
    public let inspectorRange: ClosedRange<CGFloat>
    public let inspectorWidth: CGFloat
    public let conversationWidth: CGFloat
    public let hidesConversation: Bool

    public init(width: CGFloat, sidebar: CGFloat?, inspector: Inspector) {
        typealias Metrics = VeilTheme.Metrics
        // Reserve space for the editor, shrink the expanded inspector first,
        // then the thread list. Only below both minima does the editor narrow.
        let readingWidth: CGFloat = inspector == .fullWidth ? 0 : 432
        let panelMinimum: CGFloat
        switch inspector {
        case .hidden: panelMinimum = 0
        case .expanded, .fullWidth: panelMinimum = 380
        }

        let roomForList = width - Metrics.railWidth - readingWidth - panelMinimum
        let listMax = min(Metrics.sidebarMaxWidth, max(Metrics.sidebarMinWidth, roomForList))
        sidebarRange = Metrics.sidebarMinWidth...listMax
        sidebarWidth = sidebar.map { min(listMax, max(Metrics.sidebarMinWidth, $0)) } ?? 0

        let available = width - (sidebar == nil ? 0 : Metrics.railWidth + sidebarWidth)
        switch inspector {
        case .hidden:
            inspectorRange = 0...0
            inspectorWidth = 0
            hidesConversation = false
        case let .expanded(preferredWidth):
            let panelMax = min(1400, max(panelMinimum, available - readingWidth))
            inspectorRange = panelMinimum...panelMax
            inspectorWidth = min(panelMax, max(panelMinimum, preferredWidth))
            hidesConversation = false
        case .fullWidth:
            let full = max(0, available)
            inspectorRange = full...full
            inspectorWidth = full
            hidesConversation = true
        }
        conversationWidth = hidesConversation ? 0 : max(0, available - inspectorWidth)
    }

    /// Use the same measure for messages, requests and the editor.
    public var conversationInset: CGFloat {
        min(32, max(16, (conversationWidth - 320) / 8))
    }
}

/// Constrains a single subview's vertical budget to `maxHeight` while reporting
/// its natural fitting height whenever the content is shorter than `maxHeight`
/// (avoiding `.frame(maxHeight:)` expanding to `maxHeight` and centering short
/// content under a larger parent proposal).
public struct CappedHeightLayout: Layout {
    public let maxHeight: CGFloat

    public init(maxHeight: CGFloat) {
        self.maxHeight = max(0, maxHeight)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = max(0, min(proposal.height ?? maxHeight, maxHeight))
        let size = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: limit))
        return CGSize(width: size.width, height: min(size.height, limit))
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// Computes placement for the floating plan panel inside the conversation pane:
/// anchored at the top-left of the left blank gutter when there is room past the
/// turn scrubber, falling back to docking above the composer on narrower widths.
public struct FloatingPlanLayout: Equatable, Sendable {
    public static let topInset: CGFloat = 12
    public static let bottomInset: CGFloat = 16

    public enum Placement: Equatable, Sendable {
        case leftGutter(leading: CGFloat, top: CGFloat, cardWidth: CGFloat)
        case aboveComposer
    }

    public let leftBlankWidth: CGFloat
    public let placement: Placement

    public init(conversationWidth: CGFloat, conversationInset: CGFloat, showsTurnScrubber: Bool) {
        let contentWidth = min(
            max(0, conversationWidth - conversationInset * 2),
            VeilTheme.Metrics.conversationMaxWidth
        )
        let leftBlank = max(0, (conversationWidth - contentWidth) / 2)
        self.leftBlankWidth = leftBlank

        let leadingClearance: CGFloat = showsTurnScrubber
            ? max(16, max(0, conversationInset - 22) + 24)
            : 16
        let trailingGap: CGFloat = 12
        let usableWidth = leftBlank - leadingClearance - trailingGap
        let minCardWidth: CGFloat = 160
        let maxCardWidth: CGFloat = 260

        if usableWidth >= minCardWidth {
            let cardWidth = min(maxCardWidth, usableWidth)
            placement = .leftGutter(leading: leadingClearance, top: Self.topInset, cardWidth: cardWidth)
        } else {
            placement = .aboveComposer
        }
    }
}
