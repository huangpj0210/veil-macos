import SwiftUI
import AppKit

/// The app's palette. Dark values follow the Codex desktop layout the Mac
/// window is modeled on; light values keep the same structure on a light base.
/// Every color adapts to the system appearance.
public enum VeilTheme {
    public static let sidebar = dynamic(light: 0xF3F3F3, dark: 0x212121)
    public static let backgroundColor: NSColor = dynamicPlatformColor(light: 0xFFFFFF, dark: 0x181818)
    public static let background = Color(nsColor: backgroundColor)
    public static let surface = dynamic(light: 0xF5F5F5, dark: 0x2D2D2D)
    public static let surfaceRaised = dynamic(light: 0xFFFFFF, dark: 0x343434)
    public static let codeBackground = dynamic(light: 0xF6F6F6, dark: 0x2E2E2E)
    public static let inlineCode = dynamic(light: 0xEDEDED, dark: 0x2E2E2E)
    public static let rowSelected = dynamic(light: 0xE6E6E6, dark: 0x363636)
    public static let rowHover = dynamic(light: 0xECECEC, dark: 0x2A2A2A)
    public static let separator = dynamic(light: 0xE4E4E4, dark: 0x2F2F2F)
    public static let border = dynamic(light: 0xE2E2E2, dark: 0x3A3A3A)
    public static let primaryText = dynamic(light: 0x1D1D1F, dark: 0xECECEC)
    public static let secondaryText = dynamic(light: 0x6E6E73, dark: 0x8C8C8C)
    /// Secondary labels over the composer's lighter material, especially in dark mode.
    public static let composerSecondaryText = primaryText.opacity(0.68)
    public static let tertiaryText = dynamic(light: 0x9A9AA0, dark: 0x5F5F5F)
    // MA-50. Keep the chat palette independent of ordinary developer threads.
    public static let chatSidebar = dynamic(light: 0xFAFAFB, dark: 0x202023)
    public static let chatInk = dynamic(light: 0x666B78, dark: 0xADB2C0)
    public static let chatAccent = dynamic(light: 0x5967BF, dark: 0xA2ACFF)
    public static let chatSent = dynamic(light: 0x5D6BC5, dark: 0x505DAD)
    public static let chatReceived = dynamic(light: 0xF2F2F3, dark: 0x2B2B2F)
    public static let chatSelected = dynamic(light: 0xEBEDF8, dark: 0x30334C)
    public static let userBubble = dynamic(light: 0xDCE8FC, dark: 0x193E76)
    public static let userBubbleText = dynamic(light: 0x0F2747, dark: 0xF2F6FD)
    public static let accent = dynamic(light: 0x2B6CD9, dark: 0x2C67C5)
    public static let badge = dynamic(light: 0x2F86EE, dark: 0x349AFC)
    public static let link = dynamic(light: 0x1A6FD8, dark: 0x5AA9FF)
    public static let warning = dynamic(light: 0xD4691F, dark: 0xF08A4B)
    public static let danger = dynamic(light: 0xD33A35, dark: 0xEE413D)
    public static let added = dynamic(light: 0x1F8F44, dark: 0x4FBF6E)
    public static let removed = dynamic(light: 0xD33A35, dark: 0xEE413D)
    public static let tick = dynamic(light: 0xC9C9C9, dark: 0x4F4F4F)
    public static let tickActive = dynamic(light: 0x6E6E73, dark: 0xA6A6A6)

    /// Widths and radii shared by the Mac window and, later, iPad.
    public enum Metrics {
        public static let railWidth: CGFloat = 52
        public static let sidebarDefaultWidth: CGFloat = 264
        public static let sidebarMinWidth: CGFloat = 200
        public static let sidebarMaxWidth: CGFloat = 380
        public static let panelWidth: CGFloat = 276
        public static let conversationMaxWidth: CGFloat = 760
        public static let cardRadius: CGFloat = 14
        public static let composerRadius: CGFloat = 24
        public static let rowRadius: CGFloat = 7
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: dynamicPlatformColor(light: light, dark: dark))
    }

    private static func dynamicPlatformColor(light: UInt32, dark: UInt32) -> NSColor {
        let lightColor = rgb(light)
        let darkColor = rgb(dark)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
        }
    }

    private static func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}

/// Device-local Markdown / UI text scale options (MAC-08).
public enum VeilFontScale: String, CaseIterable, Identifiable, Sendable {
    case small
    case standard
    case large
    case extraLarge

    public static let storageKey = "device.fontScale"

    public var id: String { rawValue }

    public var scale: CGFloat {
        switch self {
        case .small: 0.9
        case .standard: 1.0
        case .large: 1.15
        case .extraLarge: 1.3
        }
    }

    public var titleKey: LocalizedStringKey {
        switch self {
        case .small: "settings.appearance.font_size.small"
        case .standard: "settings.appearance.font_size.default"
        case .large: "settings.appearance.font_size.large"
        case .extraLarge: "settings.appearance.font_size.extra_large"
        }
    }
}

private struct VeilFontScaleEnvironmentKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

public extension EnvironmentValues {
    var veilFontScale: CGFloat {
        get { self[VeilFontScaleEnvironmentKey.self] }
        set { self[VeilFontScaleEnvironmentKey.self] = newValue }
    }
}

/// Maps system Dynamic Type sizes onto a bounded multiplier for custom-sized Markdown
/// and workspace typography while preserving compact layout ergonomics (OPS-04).
public enum VeilDynamicType {
    public static func multiplier(for size: DynamicTypeSize) -> CGFloat {
        switch size {
        case .xSmall: 0.85
        case .small: 0.90
        case .medium: 0.95
        case .large: 1.00
        case .xLarge: 1.08
        case .xxLarge: 1.15
        case .xxxLarge: 1.24
        case .accessibility1: 1.32
        case .accessibility2: 1.38
        case .accessibility3: 1.44
        case .accessibility4: 1.50
        case .accessibility5: 1.55
        @unknown default: 1.00
        }
    }
}
