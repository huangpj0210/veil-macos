import AppKit
import SwiftUI

/// Who said a message in a team chat (MA-50): a member with an avatar, or a
/// member that has since left the team.
public struct MessageAuthor: Sendable, Equatable {
    public var name: String
    /// MemberAvatarStyle token or a legacy symbol, and an sRGB hex colour.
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
