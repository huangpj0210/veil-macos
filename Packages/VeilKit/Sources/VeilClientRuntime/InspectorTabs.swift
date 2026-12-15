import Foundation

/// Openable tools/apps in the thread's right-hand inspector workspace.
public enum InspectorTool: String, CaseIterable, Identifiable, Sendable, Hashable {
    case changes
    case files
    case browser
    case subagents
    case terminal
    case devices
    case pipelines

    public var id: String { rawValue }
}

/// Content currently displayed inside an `InspectorTab` slot.
public enum InspectorTabContent: Hashable, Sendable {
    case newTab
    case tool(InspectorTool)
    case browserOpening(url: String, incognito: Bool = false)
    case browser(surfaceID: String)
    case browserUnavailable
    case terminalOpening
    case terminal(terminalID: String)
}

/// Top-level tab managed by the thread's right-hand inspector tab bar.
/// Uses a stable `id` so replacing a New Tab in place preserves SwiftUI identity
/// and avoids delete+insert tab pill animations.
public struct InspectorTab: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var content: InspectorTabContent

    public init(id: UUID = UUID(), content: InspectorTabContent) {
        self.id = id
        self.content = content
    }

    public var isNewTab: Bool {
        if case .newTab = content { return true }
        return false
    }

    public var isBrowser: Bool {
        switch content {
        case .browserOpening, .browser, .browserUnavailable: true
        case .newTab, .tool, .terminalOpening, .terminal: false
        }
    }

    public var isBrowserOpening: Bool {
        if case .browserOpening = content { return true }
        return false
    }

    public var surfaceID: String? {
        if case let .browser(surfaceID) = content { return surfaceID }
        return nil
    }

    public var isTerminal: Bool {
        switch content {
        case .terminalOpening, .terminal, .tool(.terminal): true
        case .newTab, .tool, .browserOpening, .browser, .browserUnavailable: false
        }
    }

    public var isTerminalOpening: Bool {
        if case .terminalOpening = content { return true }
        return false
    }

    public var terminalID: String? {
        if case let .terminal(terminalID) = content { return terminalID }
        return nil
    }

    public var tool: InspectorTool? {
        if case let .tool(tool) = content { return tool }
        return nil
    }

    public var openingURL: String? {
        if case let .browserOpening(url, _) = content { return url }
        return nil
    }

    public var isOpeningIncognito: Bool {
        if case let .browserOpening(_, incognito) = content { return incognito }
        return false
    }

    public var accessibilityKey: String {
        switch content {
        case .newTab: "newTab:\(id.uuidString)"
        case let .tool(tool): "tool:\(tool.rawValue)"
        case let .browserOpening(url, _): "browserOpening:\(url)"
        case let .browser(surfaceID): "browser:\(surfaceID)"
        case .browserUnavailable: "browserUnavailable:\(id.uuidString)"
        case .terminalOpening: "terminalOpening:\(id.uuidString)"
        case let .terminal(terminalID): "terminal:\(terminalID)"
        }
    }
}

/// Pure state machine for the unified right-sidebar tab bar of a thread.
public struct InspectorTabDeck: Equatable, Sendable {
    public struct CloseTabResult: Equatable, Sendable {
        public let closedSurfaceID: String?
        public let closedTerminalID: String?
        public let shouldHideSidebar: Bool

        public init(closedSurfaceID: String?, closedTerminalID: String? = nil, shouldHideSidebar: Bool) {
            self.closedSurfaceID = closedSurfaceID
            self.closedTerminalID = closedTerminalID
            self.shouldHideSidebar = shouldHideSidebar
        }
    }

    public private(set) var tabs: [InspectorTab]
    public var activeTabID: UUID
    public var pendingBrowserFocus = false
    public var pendingBrowserSurfaceID: String?
    public var pendingTerminalFocus = false
    public var pendingFileQuery = ""
    public var pendingFilePath = ""
    public var focusNewTabSearchCount = 0
    public private(set) var hasSyncedBrowserOnce = false

    public init(initialTabID: UUID = UUID()) {
        let initial = InspectorTab(id: initialTabID, content: .newTab)
        tabs = [initial]
        activeTabID = initial.id
    }

    public var activeTab: InspectorTab? {
        tabs.first { $0.id == activeTabID } ?? tabs.first
    }

    /// Hide the trailing `+` button when only the initial New Tab is open,
    /// matching the clean launcher header; show `+` once any tool or browser tab opens.
    public var showsAddTabButton: Bool {
        !(tabs.count == 1 && tabs[0].isNewTab)
    }

    public mutating func openNewTab() {
        if let existing = tabs.first(where: \.isNewTab) {
            activeTabID = existing.id
        } else {
            let tab = InspectorTab(content: .newTab)
            tabs.append(tab)
            activeTabID = tab.id
        }
        focusNewTabSearchCount += 1
    }

    public mutating func openTool(_ tool: InspectorTool, replacingTabID: UUID? = nil, fileQuery: String? = nil, filePath: String? = nil) {
        if tool == .browser {
            requestBrowserFocus(surfaceID: nil, replacingTabID: replacingTabID)
            return
        }
        if tool == .terminal {
            requestTerminalFocus(replacingTabID: replacingTabID)
            return
        }
        if tool == .files {
            if let fileQuery { pendingFileQuery = fileQuery }
            if let filePath { pendingFilePath = filePath }
        }
        let targetContent = InspectorTabContent.tool(tool)
        if let existing = tabs.first(where: { $0.content == targetContent }) {
            activeTabID = existing.id
            if let replacingTabID,
               replacingTabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == replacingTabID && $0.isNewTab }) {
                tabs.remove(at: replaceIndex)
            }
            return
        }
        if let replacingTabID,
           let replaceIndex = tabs.firstIndex(where: { $0.id == replacingTabID && $0.isNewTab }) {
            tabs[replaceIndex].content = targetContent
            activeTabID = tabs[replaceIndex].id
            return
        }
        let fresh = InspectorTab(content: targetContent)
        tabs.append(fresh)
        activeTabID = fresh.id
    }

    @discardableResult
    public mutating func beginBrowserOpen(inTabID tabID: UUID, url: String, incognito: Bool = false) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == tabID && $0.isNewTab }) else {
            return false
        }
        tabs[index].content = .browserOpening(url: url, incognito: incognito)
        activeTabID = tabID
        pendingBrowserFocus = false
        pendingBrowserSurfaceID = nil
        return true
    }

    @discardableResult
    public mutating func completeBrowserOpen(inTabID tabID: UUID, surfaceID: String) -> Bool {
        let targetContent = InspectorTabContent.browser(surfaceID: surfaceID)
        if let existing = tabs.first(where: { $0.content == targetContent }) {
            activeTabID = existing.id
            if tabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == tabID && ($0.isNewTab || $0.isBrowserOpening) }) {
                tabs.remove(at: replaceIndex)
            }
            pendingBrowserFocus = false
            pendingBrowserSurfaceID = nil
            return true
        }
        guard let index = tabs.firstIndex(where: { $0.id == tabID && ($0.isNewTab || $0.isBrowserOpening) }) else {
            return false
        }
        tabs[index].content = targetContent
        activeTabID = tabID
        pendingBrowserFocus = false
        pendingBrowserSurfaceID = nil
        return true
    }

    public mutating func revertBrowserOpen(inTabID tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID && $0.isBrowserOpening }) else { return }
        tabs[index].content = .newTab
        activeTabID = tabID
    }

    public mutating func replaceTab(_ tabID: UUID, withBrowserSurface surfaceID: String) {
        let targetContent = InspectorTabContent.browser(surfaceID: surfaceID)
        if let existing = tabs.first(where: { $0.content == targetContent }) {
            activeTabID = existing.id
            if tabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == tabID && ($0.isNewTab || $0.isBrowserOpening) }) {
                tabs.remove(at: replaceIndex)
            }
        } else if let index = tabs.firstIndex(where: { $0.id == tabID }) {
            tabs[index].content = targetContent
            activeTabID = tabID
        } else {
            let fresh = InspectorTab(content: targetContent)
            tabs.append(fresh)
            activeTabID = fresh.id
        }
        pendingBrowserFocus = false
        pendingBrowserSurfaceID = nil
    }

    public mutating func replaceTabWithBrowserUnavailable(_ tabID: UUID) {
        if let existing = tabs.first(where: { $0.content == .browserUnavailable }) {
            activeTabID = existing.id
            if tabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == tabID && ($0.isNewTab || $0.isBrowserOpening) }) {
                tabs.remove(at: replaceIndex)
            }
        } else if let index = tabs.firstIndex(where: { $0.id == tabID }) {
            tabs[index].content = .browserUnavailable
            activeTabID = tabID
        } else {
            let unavailable = InspectorTab(content: .browserUnavailable)
            tabs.append(unavailable)
            activeTabID = unavailable.id
        }
        pendingBrowserFocus = false
        pendingBrowserSurfaceID = nil
    }

    public mutating func requestBrowserFocus(surfaceID: String?, replacingTabID: UUID? = nil) {
        if let surfaceID,
           let existing = tabs.first(where: { $0.content == .browser(surfaceID: surfaceID) }) {
            activeTabID = existing.id
            if let replacingTabID,
               replacingTabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == replacingTabID && $0.isNewTab }) {
                tabs.remove(at: replaceIndex)
            }
            pendingBrowserFocus = false
            pendingBrowserSurfaceID = nil
        } else if surfaceID == nil, let existing = tabs.last(where: \.isBrowser) {
            activeTabID = existing.id
            if let replacingTabID,
               replacingTabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == replacingTabID && $0.isNewTab }) {
                tabs.remove(at: replaceIndex)
            }
            pendingBrowserFocus = false
            pendingBrowserSurfaceID = nil
        } else {
            pendingBrowserFocus = true
            pendingBrowserSurfaceID = surfaceID
        }
    }

    @discardableResult
    public mutating func beginTerminalOpen(inTabID tabID: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == tabID && ($0.isNewTab || $0.isTerminalOpening) }) else {
            return false
        }
        tabs[index].content = .terminalOpening
        activeTabID = tabID
        pendingTerminalFocus = false
        return true
    }

    public mutating func openTerminalPlaceholder() -> UUID {
        if let index = tabs.firstIndex(where: { $0.id == activeTabID && $0.isNewTab }) {
            tabs[index].content = .terminalOpening
            pendingTerminalFocus = false
            return tabs[index].id
        }
        let tab = InspectorTab(content: .terminalOpening)
        tabs.append(tab)
        activeTabID = tab.id
        pendingTerminalFocus = false
        return tab.id
    }

    @discardableResult
    public mutating func completeTerminalOpen(inTabID tabID: UUID, terminalID: String) -> Bool {
        let targetContent = InspectorTabContent.terminal(terminalID: terminalID)
        if let existing = tabs.first(where: { $0.content == targetContent }) {
            activeTabID = existing.id
            if tabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == tabID && ($0.isNewTab || $0.isTerminalOpening) }) {
                tabs.remove(at: replaceIndex)
            }
            pendingTerminalFocus = false
            return true
        }
        guard let index = tabs.firstIndex(where: { $0.id == tabID && ($0.isNewTab || $0.isTerminalOpening) }) else {
            return false
        }
        tabs[index].content = targetContent
        activeTabID = tabID
        pendingTerminalFocus = false
        return true
    }

    @discardableResult
    public mutating func replaceTerminal(inTabID tabID: UUID, with terminalID: String) -> Bool {
        let targetContent = InspectorTabContent.terminal(terminalID: terminalID)
        if let existing = tabs.first(where: { $0.content == targetContent }) {
            activeTabID = existing.id
            if tabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == tabID && ($0.isTerminalOpening || $0.terminalID != nil) }) {
                tabs.remove(at: replaceIndex)
            }
            pendingTerminalFocus = false
            return true
        }
        guard let index = tabs.firstIndex(where: { $0.id == tabID && ($0.isTerminalOpening || $0.terminalID != nil) }) else {
            return false
        }
        tabs[index].content = targetContent
        activeTabID = tabID
        pendingTerminalFocus = false
        return true
    }

    public mutating func revertTerminalOpen(inTabID tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID && $0.isTerminalOpening }) else { return }
        tabs[index].content = .newTab
        activeTabID = tabID
    }

    public mutating func requestTerminalFocus(replacingTabID: UUID? = nil) {
        if let existing = tabs.last(where: \.isTerminal) {
            activeTabID = existing.id
            if let replacingTabID,
               replacingTabID != existing.id,
               let replaceIndex = tabs.firstIndex(where: { $0.id == replacingTabID && $0.isNewTab }) {
                tabs.remove(at: replaceIndex)
            }
            pendingTerminalFocus = false
        } else {
            pendingTerminalFocus = true
        }
    }

    @discardableResult
    public mutating func closeTab(_ tabID: UUID) -> CloseTabResult {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else {
            return CloseTabResult(closedSurfaceID: nil, closedTerminalID: nil, shouldHideSidebar: false)
        }
        if tabs.count == 1 && tabs[0].isNewTab {
            return CloseTabResult(closedSurfaceID: nil, closedTerminalID: nil, shouldHideSidebar: true)
        }
        let removed = tabs.remove(at: index)
        if tabs.isEmpty {
            let fresh = InspectorTab(content: .newTab)
            tabs = [fresh]
            activeTabID = fresh.id
        } else if activeTabID == tabID {
            activeTabID = tabs[min(index, tabs.count - 1)].id
        }
        return CloseTabResult(
            closedSurfaceID: removed.surfaceID,
            closedTerminalID: removed.terminalID,
            shouldHideSidebar: false
        )
    }

    public mutating func syncTerminals(
        terminalIDs: [String],
        pendingOpenTerminals: Set<String>,
        closingTerminals: Set<String>,
        deferNewTerminals: Bool = false
    ) {
        let filteredTerminalIDs = terminalIDs.filter { !closingTerminals.contains($0) }
        let validSet = Set(filteredTerminalIDs).union(pendingOpenTerminals)

        let previousActiveIndex = tabs.firstIndex(where: { $0.id == activeTabID })
        var removedActive = false
        tabs.removeAll { tab in
            guard case let .terminal(terminalID) = tab.content else { return false }
            let keep = validSet.contains(terminalID)
            if !keep && tab.id == activeTabID {
                removedActive = true
            }
            return !keep
        }
        if tabs.isEmpty {
            let fresh = InspectorTab(content: .newTab)
            tabs = [fresh]
            activeTabID = fresh.id
        } else if removedActive, let previousActiveIndex {
            activeTabID = tabs[min(previousActiveIndex, tabs.count - 1)].id
        }

        if !deferNewTerminals {
            let existingTerminals = Set(tabs.compactMap(\.terminalID))
            var seenNew: Set<String> = []
            var newTerminals: [String] = []
            for terminalID in filteredTerminalIDs where !existingTerminals.contains(terminalID) {
                if seenNew.insert(terminalID).inserted {
                    newTerminals.append(terminalID)
                }
            }

            if pendingTerminalFocus {
                if let targetTerminal = newTerminals.last {
                    let replaceIndex = tabs.firstIndex(where: { $0.id == activeTabID && $0.isNewTab })
                        ?? tabs.firstIndex(where: \.isNewTab)
                    var targetTabID: UUID?
                    if let replaceIndex {
                        tabs[replaceIndex].content = .terminal(terminalID: targetTerminal)
                        targetTabID = tabs[replaceIndex].id
                    }
                    for terminalID in newTerminals {
                        if terminalID == targetTerminal, let targetTabID {
                            activeTabID = targetTabID
                        } else {
                            let tab = InspectorTab(content: .terminal(terminalID: terminalID))
                            tabs.append(tab)
                            if terminalID == targetTerminal {
                                activeTabID = tab.id
                            }
                        }
                    }
                    if tabs.count > 1 {
                        tabs.removeAll { $0.isNewTab && $0.id != activeTabID }
                    }
                    pendingTerminalFocus = false
                } else if let targetTab = tabs.last(where: \.isTerminal) {
                    activeTabID = targetTab.id
                    if tabs.count > 1 {
                        tabs.removeAll { $0.isNewTab && $0.id != activeTabID }
                    }
                    pendingTerminalFocus = false
                }
            } else {
                for terminalID in newTerminals {
                    tabs.append(InspectorTab(content: .terminal(terminalID: terminalID)))
                }
            }
        }
    }

    public mutating func syncBrowserPages(
        surfaceIDs: [String],
        pendingOpenSurfaces: Set<String>,
        closingSurfaces: Set<String>,
        deferNewSurfaces: Bool = false
    ) {
        let filteredSurfaceIDs = surfaceIDs.filter { !closingSurfaces.contains($0) }
        let validSet = Set(filteredSurfaceIDs).union(pendingOpenSurfaces)

        let previousActiveIndex = tabs.firstIndex(where: { $0.id == activeTabID })
        var removedActive = false
        tabs.removeAll { tab in
            guard case let .browser(surfaceID) = tab.content else { return false }
            let keep = validSet.contains(surfaceID)
            if !keep && tab.id == activeTabID {
                removedActive = true
            }
            return !keep
        }
        if tabs.isEmpty {
            let fresh = InspectorTab(content: .newTab)
            tabs = [fresh]
            activeTabID = fresh.id
        } else if removedActive, let previousActiveIndex {
            activeTabID = tabs[min(previousActiveIndex, tabs.count - 1)].id
        }

        if !deferNewSurfaces {
            let existingSurfaces = Set(tabs.compactMap(\.surfaceID))
            var seenNew: Set<String> = []
            var newSurfaces: [String] = []
            for surfaceID in filteredSurfaceIDs where !existingSurfaces.contains(surfaceID) {
                if seenNew.insert(surfaceID).inserted {
                    newSurfaces.append(surfaceID)
                }
            }

            if pendingBrowserFocus {
                let targetSurface = pendingBrowserSurfaceID.flatMap { id in
                    tabs.contains { $0.content == .browser(surfaceID: id) } || newSurfaces.contains(id) ? id : nil
                } ?? newSurfaces.last ?? tabs.last(where: { $0.surfaceID != nil || $0.isBrowser })?.surfaceID

                if let targetSurface, newSurfaces.contains(targetSurface) {
                    let replaceIndex = tabs.firstIndex(where: { $0.id == activeTabID && $0.isNewTab })
                        ?? tabs.firstIndex(where: \.isNewTab)
                    var targetTabID: UUID?
                    if let replaceIndex {
                        tabs[replaceIndex].content = .browser(surfaceID: targetSurface)
                        targetTabID = tabs[replaceIndex].id
                    }
                    for surfaceID in newSurfaces {
                        if surfaceID == targetSurface, let targetTabID {
                            activeTabID = targetTabID
                        } else {
                            let tab = InspectorTab(content: .browser(surfaceID: surfaceID))
                            tabs.append(tab)
                            if surfaceID == targetSurface {
                                activeTabID = tab.id
                            }
                        }
                    }
                    if tabs.count > 1 {
                        tabs.removeAll { $0.isNewTab && $0.id != activeTabID }
                    }
                    pendingBrowserFocus = false
                    pendingBrowserSurfaceID = nil
                } else {
                    for surfaceID in newSurfaces {
                        tabs.append(InspectorTab(content: .browser(surfaceID: surfaceID)))
                    }
                    let targetTab: InspectorTab? = pendingBrowserSurfaceID.flatMap { id in
                        tabs.first { $0.content == .browser(surfaceID: id) }
                    } ?? tabs.last(where: \.isBrowser)
                    if let targetTab {
                        activeTabID = targetTab.id
                        if tabs.count > 1 {
                            tabs.removeAll { $0.isNewTab && $0.id != activeTabID }
                        }
                        pendingBrowserFocus = false
                        pendingBrowserSurfaceID = nil
                    }
                }
            } else if hasSyncedBrowserOnce, let newest = newSurfaces.last {
                let activeNewTabIndex = tabs.firstIndex(where: { $0.id == activeTabID && $0.isNewTab })
                if let activeNewTabIndex {
                    for surfaceID in newSurfaces where surfaceID != newest {
                        tabs.append(InspectorTab(content: .browser(surfaceID: surfaceID)))
                    }
                    tabs[activeNewTabIndex].content = .browser(surfaceID: newest)
                    activeTabID = tabs[activeNewTabIndex].id
                } else {
                    var newestTabID: UUID?
                    for surfaceID in newSurfaces {
                        let tab = InspectorTab(content: .browser(surfaceID: surfaceID))
                        tabs.append(tab)
                        if surfaceID == newest {
                            newestTabID = tab.id
                        }
                    }
                    if let newestTabID {
                        activeTabID = newestTabID
                    }
                }
            } else {
                for surfaceID in newSurfaces {
                    tabs.append(InspectorTab(content: .browser(surfaceID: surfaceID)))
                }
            }
        }

        hasSyncedBrowserOnce = true
    }
}

/// Distinguishes URLs typed into the New Tab launcher from workspace filenames or search terms.
public enum InspectorURLParser {
    private static let fileExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "json", "jsonc",
        "yaml", "yml", "toml", "md", "markdown", "txt", "html", "htm",
        "css", "scss", "sass", "less", "py", "rs", "go", "rb", "java", "kt",
        "c", "h", "cpp", "hpp", "m", "mm", "sh", "zsh", "bash", "xml",
        "plist", "xcstrings", "pbxproj", "xcodeproj", "svg", "png", "jpg",
        "jpeg", "jpe", "jfif", "gif", "webp", "bmp", "tif", "tiff", "heic",
        "heif", "avif", "ico", "icns", "pdf", "zip", "tar", "gz", "lock", "log",
        "env", "sql", "proto", "csv", "tsv",
    ]

    public static func normalize(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if lower == "about:blank" { return "about:blank" }

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard !text.contains(where: \.isWhitespace),
                  let url = URL(string: text),
                  let host = url.host,
                  !host.isEmpty else {
                return nil
            }
            return text
        }

        if lower.hasPrefix("file://") || lower.hasPrefix("data:") {
            return text.contains(where: \.isWhitespace) ? nil : text
        }

        guard !text.contains(where: \.isWhitespace) else { return nil }

        let authorityEnd = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? text.endIndex
        let authority = String(text[..<authorityEnd])
        let hasPathOrQueryOrFragment = authorityEnd != text.endIndex
        guard !authority.isEmpty else { return nil }

        let host: String
        let hasPort: Bool
        if authority.hasPrefix("[") {
            guard let closeBracket = authority.firstIndex(of: "]") else { return nil }
            host = String(authority[...closeBracket])
            let remainder = authority[authority.index(after: closeBracket)...]
            if remainder.isEmpty {
                hasPort = false
            } else if remainder.hasPrefix(":"), let port = Int(remainder.dropFirst()), (1...65535).contains(port) {
                hasPort = true
            } else {
                return nil
            }
        } else if let colon = authority.firstIndex(of: ":") {
            let portPart = authority[authority.index(after: colon)...]
            guard !portPart.isEmpty, !portPart.contains(":"),
                  let port = Int(portPart), (1...65535).contains(port) else {
                return nil
            }
            host = String(authority[..<colon])
            hasPort = true
        } else {
            host = authority
            hasPort = false
        }

        guard !host.isEmpty else { return nil }

        if isLoopbackHost(host) || isIPv4(host) || host.hasPrefix("[") {
            return "http://" + text
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy(isValidHostLabel) else { return nil }

        if hasPort {
            let scheme = labels.count == 1 ? "http://" : "https://"
            return scheme + text
        }

        guard labels.count >= 2, let tld = labels.last else { return nil }
        let tldString = String(tld)
        guard tldString.count >= 2, tldString.allSatisfy({ $0.isLetter && $0.isASCII }) else {
            return nil
        }

        if !hasPathOrQueryOrFragment && fileExtensions.contains(tldString.lowercased()) {
            return nil
        }

        return "https://" + text
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "[::1]" || lower == "0.0.0.0"
    }

    private static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = Int(part) else { return false }
            return (0...255).contains(value)
        }
    }

    private static func isValidHostLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty, !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
        return label.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
    }
}
