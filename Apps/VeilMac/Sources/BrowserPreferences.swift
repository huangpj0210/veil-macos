import Foundation
import SwiftUI

enum BrowserLinkTarget: String, CaseIterable, Identifiable {
    case inApp = "in_app"
    case system = "system"

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .inApp: "settings.browser.link_target.in_app"
        case .system: "settings.browser.link_target.system"
        }
    }
}

enum BrowserAnnotationScreenshotMode: String, CaseIterable, Identifiable {
    case always = "always"
    case manual = "manual"
    case never = "never"

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .always: "settings.browser.annotation_screenshot.always"
        case .manual: "settings.browser.annotation_screenshot.manual"
        case .never: "settings.browser.annotation_screenshot.never"
        }
    }
}

/// Device-local browser preferences persisted in UserDefaults.
enum BrowserPreferences {
    static let webLinkTargetKey = "browser.open_web_urls"
    static let localLinkTargetKey = "browser.open_local_urls"
    static let floatAgentPagesKey = "browser.float_agent_pages"
    static let showFullURLKey = "browser.show_full_url"
    static let annotationScreenshotKey = "browser.annotation_screenshot"
    static let showEdgeGlowKey = "browser.overlay.edgeGlow"
    static let showAgentCursorKey = "browser.overlay.agentCursor"
    static let selectedProfileKey = "browser.selected_profile"

    static func webLinkTarget(defaults: UserDefaults = .standard) -> BrowserLinkTarget {
        defaults.string(forKey: webLinkTargetKey).flatMap(BrowserLinkTarget.init(rawValue:)) ?? .system
    }

    static func localLinkTarget(defaults: UserDefaults = .standard) -> BrowserLinkTarget {
        defaults.string(forKey: localLinkTargetKey).flatMap(BrowserLinkTarget.init(rawValue:)) ?? .inApp
    }

    static func isLocalURL(_ url: URL) -> Bool {
        guard let rawHost = url.host?.lowercased(), !rawHost.isEmpty else { return false }
        var host = rawHost
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0" {
            return true
        }
        return isIPv4Loopback(host)
    }

    static func shouldOpenInBuiltInBrowser(_ url: URL, defaults: UserDefaults = .standard) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        let target = isLocalURL(url) ? localLinkTarget(defaults: defaults) : webLinkTarget(defaults: defaults)
        return target == .inApp
    }

    private static func isIPv4Loopback(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var first = -1
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int(part), (0...255).contains(value) else { return false }
            if index == 0 { first = value }
        }
        return first == 127
    }
}
