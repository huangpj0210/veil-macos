import Foundation

/// I18N-08: host-stored preference for the language agents use in user-facing
/// explanations, titles, and summaries. Injected as system instructions when
/// set to a specific preference; `.system` leaves turns without an extra rule.
public enum ReplyLanguagePreference: String, Codable, Sendable, Equatable, CaseIterable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"
    case matchUser = "match"

    public var systemInstruction: String? {
        switch self {
        case .system:
            nil
        case .zhHans:
            "Reply to the user in Simplified Chinese (简体中文) for explanations, summaries, and status updates unless the user explicitly asks for another language."
        case .en:
            "Reply to the user in English for explanations, summaries, and status updates unless the user explicitly asks for another language."
        case .matchUser:
            "Always reply in the same language the user writes in."
        }
    }
}
