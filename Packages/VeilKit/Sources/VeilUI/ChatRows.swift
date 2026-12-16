import AppKit
import SwiftUI

/// Who said a message in a team chat (MA-50): a member with an avatar, or a
/// member that has since left the team.
public struct MessageAuthor: Sendable, Equatable {
    public var name: String
    /// MemberAvatarStyle token and an sRGB hex colour.
    public var glyph: String
    public var color: String
    /// The member is no longer in the team.
    public var removed = false

    public init(name: String, glyph: String = "", color: String = "", removed: Bool = false) {
        self.name = name
        self.glyph = glyph
        self.color = color
        self.removed = removed
    }

    public var removedLabel: String? {
        removed ? VeilLabels.string("team.member.removed") : nil
    }

    /// The colour of an avatar, or nil when it is not written as "#RRGGBB".
    public var tintColor: Color? {
        let hex = color.hasPrefix("#") ? String(color.dropFirst()) : ""
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

/// The line above a member's first message in a turn: avatar and name.
public struct MessageAuthorView: View {
    let author: MessageAuthor

    public init(_ author: MessageAuthor) {
        self.author = author
    }

    public var body: some View {
        HStack(spacing: 8) {
            MemberAvatarView(author, size: 22)
            Text(verbatim: author.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
            if let label = author.removedLabel {
                Text(verbatim: label)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Geometry shared by the chat title, transcript and input dock.
public enum ChatLayout {
    public static let column: CGFloat = 880
    public static let inset: CGFloat = 20
    public static let avatar: CGFloat = 30
    public static let gutter: CGFloat = avatar + 10
    public static let bodySize: CGFloat = 14.5
    public static let rowGap: CGFloat = 6
    public static let groupGap: CGFloat = 18

    public static func messageWidth(available: CGFloat, sent: Bool, wide: Bool) -> CGFloat {
        let limit: CGFloat = sent ? 600 : (wide ? 796 : 680)
        // One small menu is always reachable, even when the message uses its full measure.
        let usable = max(0, available - 36)
        return min(limit, usable, sent && available > 480 ? available * 0.76 : usable)
    }
}

public struct ChatGrouping: Equatable, Sendable {
    public var continues = false
    public var hasNext = false
    public init() {}

    public enum Speaker: Equatable, Sendable {
        case user
        case member(String)
    }

    /// A nil speaker is a barrier, e.g. a tool, quoted request, or task result.
    public static func groups(_ messages: [(id: String, speaker: Speaker?, ms: Int64, separator: Bool)],
                              calendar: Calendar = .current) -> [String: Self] {
        var result: [String: Self] = [:]
        for (prior, next) in zip(messages, messages.dropFirst()) {
            guard let speaker = next.speaker, speaker == prior.speaker, !next.separator,
                  prior.ms > 0, next.ms >= prior.ms, next.ms - prior.ms < 180_000,
                  calendar.isDate(Date(timeIntervalSince1970: Double(prior.ms) / 1000),
                                  inSameDayAs: Date(timeIntervalSince1970: Double(next.ms) / 1000)) else { continue }
            result[prior.id, default: Self()].hasNext = true
            result[next.id, default: Self()].continues = true
        }
        return result
    }
}

/// Measure short text at its natural width. Scrollable Markdown needs a finite
/// viewport instead. Incoming actions use the space beside the bubble.
private struct ChatLane: Layout {
    let sent: Bool
    let wide: Bool

    private func measure(_ width: CGFloat, _ views: Subviews) -> (CGSize, CGSize) {
        let cap = ChatLayout.messageWidth(available: width, sent: sent, wide: wide)
        let natural = ceil(views[0].sizeThatFits(.unspecified).width)
        let measure = min(cap, max(wide ? 320 : 0, natural))
        let body = views[0].sizeThatFits(.init(width: measure, height: nil))
        guard !sent else { return (body, .zero) }
        let actions = views[1].sizeThatFits(.init(width: max(0, width - body.width - 6), height: nil))
        return (body, actions)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? ChatLayout.column, ChatLayout.column)
        let (body, actions) = measure(width, subviews)
        return CGSize(width: width, height: max(body.height, actions.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (body, actions) = measure(bounds.width, subviews)
        let x = sent ? bounds.maxX - body.width : bounds.minX
        subviews[0].place(at: CGPoint(x: x, y: bounds.minY), proposal: .init(body))
        guard !sent else { return }
        let toolsX = x + body.width + 6
        subviews[1].place(at: CGPoint(x: toolsX, y: bounds.minY + min(3, max(0, body.height - actions.height) / 2)),
                          proposal: .init(actions))
    }
}

public struct ChatMessageFrame<Content: View, Actions: View>: View {
    let author: MessageAuthor?
    let ms: Int64
    let grouping: ChatGrouping
    let active: Bool
    let wide: Bool
    let content: Content
    let actions: Actions
    let actionsVisible: Bool

    public init(author: MessageAuthor?, ms: Int64, grouping: ChatGrouping, active: Bool = false,
                wide: Bool = false, actionsVisible: Bool = true,
                @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.author = author
        self.ms = ms
        self.grouping = grouping
        self.active = active
        self.wide = wide
        self.content = content()
        self.actions = actions()
        self.actionsVisible = actionsVisible
    }

    private var date: Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    @ViewBuilder private var stamp: some View {
        if ms > 0 {
            Text(date, format: .dateTime.hour().minute())
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(VeilTheme.chatInk)
                .fixedSize()
                .help(Text(date, format: .dateTime.month().day().hour().minute()))
        }
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let author {
                Color.clear.frame(width: ChatLayout.avatar, height: ChatLayout.avatar)
                    .overlay {
                        if !grouping.continues || active {
                            MemberAvatarView(author, size: ChatLayout.avatar, active: active)
                                .accessibilityHidden(true)
                        }
                    }
            }
            VStack(alignment: author == nil ? .trailing : .leading, spacing: 5) {
                if let author, !grouping.continues {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: author.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1).help(Text(verbatim: author.name))
                        if let label = author.removedLabel {
                            Text(verbatim: label).font(.caption).foregroundStyle(VeilTheme.chatInk)
                        }
                        stamp
                    }
                    .frame(minHeight: 20)
                    .accessibilityElement(children: .combine)
                }
                ChatLane(sent: author == nil, wide: wide) {
                    VStack(spacing: 0) { content }
                    if author != nil { ZStack { actions.opacity(actionsVisible ? 1 : 0) } }
                }
                if author == nil {
                    // Keep the row height stable as the pointer moves onto the toolbar.
                    ZStack(alignment: .trailing) {
                        if !grouping.hasNext {
                            stamp.padding(.trailing, 4).opacity(actionsVisible ? 0 : 1)
                        }
                        actions.opacity(actionsVisible ? 1 : 0)
                    }
                }
            }
        }
        .padding(.top, grouping.continues ? 0 : ChatLayout.groupGap - ChatLayout.rowGap)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: author?.name ?? ""))
        .accessibilityValue(ms > 0 ? Text(date, format: .dateTime.hour().minute()) : Text(verbatim: ""))
    }
}

public extension View {
    func chatBubble(sent: Bool, grouping: ChatGrouping) -> some View {
        let joined: CGFloat = 6
        let round: CGFloat = 15
        return padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(sent ? VeilTheme.chatSent : VeilTheme.chatReceived, in: UnevenRoundedRectangle(
                topLeadingRadius: sent ? round : joined,
                bottomLeadingRadius: !sent && grouping.hasNext ? joined : round,
                bottomTrailingRadius: sent && grouping.hasNext ? joined : round,
                topTrailingRadius: sent && grouping.continues ? joined : round, style: .continuous))
    }
}

public struct ChatDateDivider: View {
    let label: String
    let isDay: Bool

    public init(label: String, isDay: Bool) {
        self.label = label
        self.isDay = isDay
    }

    public var body: some View {
        HStack(spacing: 12) {
            if isDay { DividerLine() }
            Text(verbatim: label)
                .font(.system(size: 11.5, weight: isDay ? .medium : .regular))
                .foregroundStyle(VeilTheme.chatInk)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            if isDay { DividerLine() }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, isDay ? 12 : 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(.isHeader)
    }

    private struct DividerLine: View {
        @Environment(\.displayScale) private var scale
        var body: some View { Rectangle().fill(VeilTheme.separator).frame(height: 1 / scale) }
    }
}

public struct ChatComposerSurface: View {
    let focused: Bool
    public init(focused: Bool) { self.focused = focused }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        shape.fill(VeilTheme.chatSidebar)
            .overlay(shape.strokeBorder(focused ? VeilTheme.chatAccent.opacity(0.72) : VeilTheme.border))
    }
}
