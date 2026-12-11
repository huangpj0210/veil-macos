import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Unified top tab bar for the right-hand inspector sidebar.
/// Displays New Tab, open tool tabs, and thread browser pages in a single row.
struct InspectorTabBar: View {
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
                        ChromeButton("sidebar.left", help: "sidebar.toggle") {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { window.sidebarVisible = true }
                        }
                    }
                    ChromeButton("chevron.left", help: "nav.back") { window.goBack() }.disabled(!window.canGoBack)
                    ChromeButton("chevron.right", help: "nav.forward") { window.goForward() }.disabled(!window.canGoForward)
                }
                .padding(.trailing, 4)
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(deck.tabs) { tab in
                            let rec = tab.surfaceID.map { browser.recordingState(for: $0) } ?? (false, 0)
                            InspectorTabPill(
                                tab: tab,
                                active: tab.id == deck.activeTab?.id,
                                page: tab.surfaceID.flatMap { browser.page(for: $0) },
                                pendingURL: tab.surfaceID.flatMap { browser.pendingOpenURLs[$0] },
                                isPendingOpen: tab.surfaceID.map { browser.pendingOpenSurfaces.contains($0) } ?? false,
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
                            .id(tab.id)
                        }
                        if deck.showsAddTabButton {
                            addTabButton
                        }
                    }
                    .padding(.vertical, 1)
                }
                .scrollIndicators(.never)
                .onChange(of: deck.activeTabID) { _, activeID in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        proxy.scrollTo(activeID)
                    }
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                ChromeButton(
                    window.isInspectorExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: window.isInspectorExpanded ? "inspector.restore" : "inspector.expand"
                ) {
                    let shouldAnimate = !reduceMotion && deck.activeTab?.isBrowser != true
                    withAnimation(shouldAnimate ? .easeOut(duration: 0.18) : nil) {
                        window.toggleExpandInspector()
                    }
                }
                .accessibilityIdentifier("inspector.expand")

                ChromeButton("sidebar.right", help: "menu.toggle_panel", active: true) {
                    onToggleSidebar()
                }
                .accessibilityAddTraits(.isSelected)
                .accessibilityIdentifier("thread.tools")
            }
        }
        .padding(.leading, leadingPadding)
        .padding(.trailing, 16)
        .frame(maxWidth: .infinity)
        .frame(height: chrome.barHeight)
        .background(WindowDragArea())
    }

    private func badgeCount(for tab: InspectorTab) -> Int {
        switch tab.content {
        case .tool(.changes): changedFiles
        case .tool(.subagents): runningSubagents
        default: 0
        }
    }

    private var addTabButton: some View {
        Button(action: onAddNewTab) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text("inspector.tab.new_tab"))
        .accessibilityLabel(Text("inspector.tab.new_tab"))
        .accessibilityIdentifier("inspector.tab.add")
    }
}

private struct InspectorTabPill: View {
    let tab: InspectorTab
    let active: Bool
    let page: VPBrowserPage?
    let pendingURL: String?
    let isPendingOpen: Bool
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
    @State private var hoveringClose = false

    private var browserDisplayTitle: String? {
        switch tab.content {
        case let .browserOpening(url):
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

    private var accessibilityText: Text {
        switch tab.content {
        case .newTab:
            Text("inspector.tab.new_tab")
        case let .tool(tool):
            Text(tool.title)
        case .browserOpening, .browser:
            if let title = browserDisplayTitle {
                Text(verbatim: title)
            } else {
                Text("inspector.tab.browser")
            }
        case .browserUnavailable:
            Text("inspector.tab.browser")
        case .terminalOpening:
            Text("inspector.tab.terminal")
        case .terminal:
            if let title = terminalDisplayTitle {
                Text(verbatim: title)
            } else {
                Text("inspector.tab.terminal")
            }
        }
    }

    private var tooltipText: String? {
        switch tab.content {
        case let .browserOpening(url):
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

                    titleView
                        .font(.system(size: 12, weight: active ? .medium : .regular))
                        .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.secondaryText)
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
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 18, height: 18)
                    .background(hoveringClose ? VeilTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isClosing)
            .opacity(active || hovering ? 1 : 0)
            .onHover { hoveringClose = $0 }
            .help(Text("inspector.tab.close"))
            .accessibilityLabel(Text("inspector.tab.close"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(minWidth: 96, maxWidth: 200)
        .frame(height: 28)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? VeilTheme.surface : (hovering ? VeilTheme.rowHover : Color.clear))
        }
        .overlay {
            if active {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(VeilTheme.border.opacity(0.6), lineWidth: 1)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = $0 }
        .help(tooltipText.map { Text(verbatim: $0) } ?? accessibilityText)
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
        let iconColor = active ? VeilTheme.primaryText : VeilTheme.secondaryText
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
                Image(systemName: "globe")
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

    @ViewBuilder private var titleView: some View {
        switch tab.content {
        case .newTab:
            Text("inspector.tab.new_tab")
        case let .tool(tool):
            Text(tool.title)
        case .browserOpening, .browser:
            if let title = browserDisplayTitle {
                Text(verbatim: title)
            } else {
                Text("inspector.tab.browser")
            }
        case .browserUnavailable:
            Text("inspector.tab.browser")
        case .terminalOpening:
            Text("inspector.tab.terminal")
        case .terminal:
            if let title = terminalDisplayTitle {
                Text(verbatim: title)
            } else {
                Text("inspector.tab.terminal")
            }
        }
    }

    private func cleanedURL(_ raw: String) -> String {
        raw.replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
    }
}
