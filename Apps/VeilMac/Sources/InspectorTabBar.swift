import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Unified top tab bar for the right-hand inspector sidebar.
/// Displays New Tab, open tool tabs, and thread browser pages in a single row.
struct InspectorTabBar: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.windowChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let deck: InspectorTabDeck
    let browser: ThreadBrowserStore
    let terminal: ThreadTerminalStore
    let changedFiles: Int
    let runningSubagents: Int
    let isFullWidth: Bool
    let onSelectTab: (InspectorTab) -> Void
    let onCloseTab: (InspectorTab) -> Void
    let onAddNewTab: () -> Void
    let onAddNewIncognitoTab: () -> Void
    let onMentionPage: (VPBrowserPage) -> Void
    let onToggleSidebar: () -> Void

    private var showsWindowChromeControls: Bool { isFullWidth && !window.showsSidebarList }
    private var leadingPadding: CGFloat {
        showsWindowChromeControls ? max(16, chrome.leadingInset - VeilTheme.Metrics.railWidth) : 8
    }

    var body: some View {
        HStack(spacing: 6) {
            if showsWindowChromeControls {
                HStack(spacing: 2) {
                    if window.route.isConversation {
                        RoundToolbarButton(icon: "sidebar.left", help: "sidebar.toggle") {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { window.sidebarVisible = true }
                        }
                    }
                    RoundToolbarButton(icon: "chevron.left", help: "nav.back") { window.goBack() }.disabled(!window.canGoBack)
                    RoundToolbarButton(icon: "chevron.right", help: "nav.forward") { window.goForward() }.disabled(!window.canGoForward)
                }
                .padding(.trailing, 4)
            }

            tabRow

            HStack(spacing: 6) {
                RoundToolbarButton(
                    icon: window.isInspectorExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: window.isInspectorExpanded ? "inspector.restore" : "inspector.expand"
                ) {
                    let shouldAnimate = !reduceMotion && deck.activeTab?.isBrowser != true
                    withAnimation(shouldAnimate ? .easeOut(duration: 0.18) : nil) {
                        window.toggleExpandInspector()
                    }
                }
                .accessibilityIdentifier("inspector.expand")

                RoundToolbarButton(icon: "sidebar.right", help: "menu.toggle_panel", selected: true) {
                    onToggleSidebar()
                }
                .accessibilityIdentifier("thread.tools")
            }
        }
        .padding(.leading, leadingPadding)
        .padding(.trailing, 16)
        .frame(maxWidth: .infinity)
        .frame(height: chrome.barHeight)
        .background(WindowDragArea())
    }

    private var tabRow: some View {
        GeometryReader { proxy in
            let available = proxy.size.width - (deck.showsAddTabButton ? 26 + InspectorTabLayout.gap : 0)
            let overflow = InspectorTabLayout.needsScrolling(count: deck.tabs.count, width: available)
            let active = deck.tabs.firstIndex { $0.id == deck.activeTabID } ?? 0
            HStack(spacing: InspectorTabLayout.gap) {
                if overflow {
                    stepButton(forward: false, active: active)
                    InspectorTabStrip(tabs: deck.tabs, active: active, select: onSelectTab, pill: tabPill)
                        // Discard an in-flight preview if a poll inserts or
                        // removes tabs. Title updates keep the same identity.
                        .id(deck.tabs.map(\.id))
                    stepButton(forward: true, active: active)
                    tabMenu
                } else {
                    ViewThatFits(in: .horizontal) {
                        fittedTabs.fixedSize(horizontal: true, vertical: false)
                        fittedTabs
                    }
                }
                if deck.showsAddTabButton { addTabButton }
                if !overflow { Spacer(minLength: 0) }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 30)
    }

    private var fittedTabs: some View {
        HStack(spacing: InspectorTabLayout.gap) {
            ForEach(deck.tabs) { tab in tabPill(tab) }
        }
    }

    private func stepButton(forward: Bool, active: Int) -> some View {
        let index = active + (forward ? 1 : -1)
        let label: LocalizedStringKey = forward ? "inspector.tab.next" : "inspector.tab.previous"
        return RoundToolbarButton(icon: forward ? "chevron.right" : "chevron.left", help: label, diameter: 22) {
            if deck.tabs.indices.contains(index) { onSelectTab(deck.tabs[index]) }
        }
        .disabled(!deck.tabs.indices.contains(index))
        .accessibilityIdentifier(forward ? "inspector.tab.next" : "inspector.tab.previous")
    }

    private var tabMenu: some View {
        Menu {
            ForEach(deck.tabs) { tab in
                Button {
                    onSelectTab(tab)
                } label: {
                    if tab.id == deck.activeTabID {
                        Label { tabPill(tab).accessibilityText } icon: { Image(systemName: "checkmark") }
                    } else {
                        tabPill(tab).accessibilityText
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(RoundToolbarButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("inspector.tab.all"))
        .accessibilityLabel(Text("inspector.tab.all"))
        .accessibilityIdentifier("inspector.tab.all")
    }

    private func tabPill(_ tab: InspectorTab) -> InspectorTabPill {
        let rec = tab.surfaceID.map { browser.recordingState(for: $0) } ?? (false, 0)
        return InspectorTabPill(
            tab: tab,
            active: tab.id == deck.activeTabID,
            page: tab.surfaceID.flatMap { browser.page(for: $0) },
            pendingURL: tab.surfaceID.flatMap { browser.pendingOpenURLs[$0] },
            isPendingOpen: tab.surfaceID.map { browser.pendingOpenSurfaces.contains($0) } ?? false,
            isPendingIncognito: tab.surfaceID.map { browser.pendingOpenIncognito.contains($0) } ?? false,
            isRecording: rec.recording,
            recordingStartedAtMs: rec.startedAtMs,
            agentControlling: tab.surfaceID != nil && browser.space.controller == .agent && !browser.space.ended,
            terminalInfo: tab.terminalID.flatMap { terminal.info(for: $0) },
            terminalSnapshot: tab.terminalID.flatMap { terminal.snapshots[$0] },
            isClosing: tab.surfaceID.map { browser.closingSurfaces.contains($0) }
                ?? tab.terminalID.map { terminal.closingTerminals.contains($0) }
                ?? false,
            badgeCount: badgeCount(for: tab),
            reduceMotion: reduceMotion,
            onSelect: { onSelectTab(tab) },
            onClose: { onCloseTab(tab) },
            onMention: { page in onMentionPage(page) }
        )
    }

    private func badgeCount(for tab: InspectorTab) -> Int {
        switch tab.content {
        case .tool(.changes): changedFiles
        case .tool(.subagents): runningSubagents
        default: 0
        }
    }

    private var addTabButton: some View {
        RoundToolbarButton(icon: "plus", help: "inspector.tab.new_tab", diameter: 26, action: onAddNewTab)
        .accessibilityIdentifier("inspector.tab.add")
        .contextMenu {
            if host.isConnected {
                Button("browser.open_new_incognito", action: onAddNewIncognitoTab)
            }
        }
    }
}

private struct InspectorTabPill: View {
    let tab: InspectorTab
    let active: Bool
    let page: VPBrowserPage?
    let pendingURL: String?
    let isPendingOpen: Bool
    let isPendingIncognito: Bool
    let isRecording: Bool
    let recordingStartedAtMs: Int64
    let agentControlling: Bool
    let terminalInfo: VPTerminalSessionInfo?
    let terminalSnapshot: TerminalSessionSnapshot?
    let isClosing: Bool
    let badgeCount: Int
    let reduceMotion: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onMention: (VPBrowserPage) -> Void

    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var isIncognito: Bool {
        if let page { return page.incognito }
        if tab.isOpeningIncognito { return true }
        return isPendingIncognito
    }

    private var browserDisplayTitle: String? {
        switch tab.content {
        case let .browserOpening(url, _):
            if !url.isEmpty, url != "about:blank" {
                return cleanedURL(url)
            }
            return nil
        case .browser:
            if let page {
                if !page.title.isEmpty { return page.title }
                if !page.url.isEmpty, page.url != "about:blank" {
                    return cleanedURL(page.url)
                }
            } else if let pendingURL, !pendingURL.isEmpty, pendingURL != "about:blank" {
                return cleanedURL(pendingURL)
            }
            return nil
        default:
            return nil
        }
    }

    private var terminalDisplayTitle: String? {
        if let title = terminalSnapshot?.title, !title.isEmpty {
            return title
        }
        if let title = terminalInfo?.title, !title.isEmpty {
            return title
        }
        return nil
    }

    var accessibilityText: Text { Text(verbatim: title) }

    private var title: String {
        switch tab.content {
        case .newTab:
            String(localized: "inspector.tab.new_tab")
        case let .tool(tool):
            tool.localizedTitle
        case .browserOpening, .browser:
            if let title = browserDisplayTitle {
                title
            } else if isIncognito {
                String(localized: "browser.incognito")
            } else {
                String(localized: "inspector.tab.browser")
            }
        case .browserUnavailable:
            String(localized: "inspector.tab.browser")
        case .terminalOpening:
            String(localized: "inspector.tab.terminal")
        case .terminal:
            terminalDisplayTitle ?? String(localized: "inspector.tab.terminal")
        }
    }

    private var tooltip: Text {
        let name = title
        guard let details = tooltipDetails, !details.isEmpty, details != name else { return Text(verbatim: name) }
        return Text(verbatim: "\(name)\n\(details)")
    }

    private var tooltipDetails: String? {
        switch tab.content {
        case let .browserOpening(url, _):
            return url == "about:blank" || url.isEmpty ? nil : url
        case .browser:
            guard let page else { return pendingURL }
            if page.label.isEmpty { return page.url.isEmpty ? nil : page.url }
            return page.url.isEmpty ? page.label : "\(page.label) · \(page.url)"
        case .terminal:
            if let dir = terminalSnapshot?.currentDirectory, !dir.isEmpty {
                return dir
            }
            if let cwd = terminalInfo?.cwd, !cwd.isEmpty {
                return cwd
            }
            return nil
        default:
            return nil
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    iconView
                        .frame(width: 14, height: 14)

                    accessibilityText
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(active || hovering ? VeilTheme.primaryText : VeilTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isRecording {
                        let anchor = recordingStartedAtMs > 0
                            ? Date(timeIntervalSince1970: Double(recordingStartedAtMs) / 1000)
                            : .now
                        TimelineView(.periodic(from: anchor, by: 1)) { context in
                            let clock = VeilLabels.recordingClock(startedAtMs: recordingStartedAtMs, now: context.date)
                            Text(verbatim: clock)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.danger)
                        }
                    } else if badgeCount > 0 {
                        Text(badgeCount, format: .number)
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.link)
                    }

                    Spacer(minLength: 0)
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltip)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(RoundToolbarButtonStyle())
            .disabled(isClosing)
            .opacity(active || hovering ? 1 : 0)
            .help(Text("inspector.tab.close"))
            .accessibilityLabel(Text("inspector.tab.close"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(minWidth: InspectorTabLayout.minimumWidth, maxWidth: 200)
        .frame(height: 28)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? VeilTheme.link.opacity(hovering ? 0.15 : 0.11) : (hovering ? VeilTheme.surface : .clear))
        }
        .overlay {
            if active && colorSchemeContrast == .increased {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(VeilTheme.link, lineWidth: 1)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("inspector.tab.\(tab.accessibilityKey)")
        .contextMenu {
            if case .browser = tab.content, let page {
                Button("browser.mention_in_chat") { onMention(page) }
                Divider()
            }
            Button("inspector.tab.close", action: onClose)
        }
    }

    @ViewBuilder private var iconView: some View {
        let iconColor = active ? VeilTheme.link : VeilTheme.secondaryText
        switch tab.content {
        case .newTab:
            Image(systemName: "plus")
                .font(.system(size: 11.5))
                .foregroundStyle(iconColor)
        case let .tool(tool):
            Image(systemName: tool.icon)
                .font(.system(size: 11.5))
                .foregroundStyle(iconColor)
        case .browserOpening:
            ProgressView().controlSize(.mini)
        case .browser:
            if isRecording {
                RecordingPulseDot(size: 11, animated: !reduceMotion)
            } else if page?.loading == true || (page == nil && isPendingOpen) {
                ProgressView().controlSize(.mini)
            } else if agentControlling {
                AgentActivityPulseDot(size: 11, animated: !reduceMotion)
            } else {
                Image(systemName: isIncognito ? "eye.slash" : "globe")
                    .font(.system(size: 11.5))
                    .foregroundStyle(iconColor)
            }
        case .browserUnavailable:
            Image(systemName: "globe")
                .font(.system(size: 11.5))
                .foregroundStyle(iconColor)
        case .terminalOpening:
            ProgressView().controlSize(.mini)
        case .terminal:
            Image(systemName: "terminal")
                .font(.system(size: 11.5))
                .foregroundStyle(iconColor)
        }
    }

    private func cleanedURL(_ raw: String) -> String {
        raw.replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
    }
}
