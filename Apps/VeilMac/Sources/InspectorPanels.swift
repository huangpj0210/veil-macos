import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension Inspector {
    var title: LocalizedStringKey {
        switch self {
        case .changes: "inspector.tab.changes"
        case .files: "inspector.tab.files"
        case .browser: "inspector.tab.browser"
        case .subagents: "inspector.tab.subagents"
        case .terminal: "inspector.tab.terminal"
        case .devices: "inspector.tab.devices"
        case .pipelines: "inspector.tab.pipelines"
        }
    }

    var icon: String {
        switch self {
        case .changes: "plus.forwardslash.minus"
        case .files: "folder"
        case .browser: "globe"
        case .subagents: "person.2"
        case .terminal: "terminal"
        case .devices: "iphone"
        case .pipelines: "arrow.triangle.branch"
        }
    }

    var localizedTitle: String {
        switch self {
        case .changes: String(localized: "inspector.tab.changes")
        case .files: String(localized: "inspector.tab.files")
        case .browser: String(localized: "inspector.tab.browser")
        case .subagents: String(localized: "inspector.tab.subagents")
        case .terminal: String(localized: "inspector.tab.terminal")
        case .devices: String(localized: "inspector.tab.devices")
        case .pipelines: String(localized: "inspector.tab.pipelines")
        }
    }
}

/// MAC-01. The title bar owns the floating overview; this right sidebar manages
/// a unified tab bar for New Tab, workspace tools, and browser pages.
struct InspectorPanel: View {
    @Environment(WindowModel.self) private var window
    @Environment(HostStore.self) private var host
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let thread: VPThreadSummary
    let turns: [VPTurn]
    let isGit: Bool
    let settledEdits: Int
    let reportedChanges: [ReportedFileChange]
    let nativeChildren: [VPItem]
    let browserSpace: VPBrowserSpace?
    let isFullWidth: Bool
    let onToggleSidebar: () -> Void
    @Binding var reviewComments: [ReviewComment]
    @Binding var focusFilePath: String?
    @Binding var focusTurnID: String?

    @State private var browser = ThreadBrowserStore()
    @State private var terminal = ThreadTerminalStore()

    var body: some View {
        let children = sortedChildren()
        let running = runningSubagentCount(children: children)
        let changedFiles = isGit ? Int(thread.changeStats.files) : reportedChanges.count
        let deck = window.inspectorDeck(for: thread.id)
        let activeTabID = deck.activeTab?.id
        VStack(spacing: 0) {
            InspectorTabBar(
                deck: deck,
                browser: browser,
                terminal: terminal,
                changedFiles: changedFiles,
                runningSubagents: running,
                isFullWidth: isFullWidth,
                onSelectTab: { tab in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        window.updateInspectorDeck(for: thread.id) { $0.activeTabID = tab.id }
                    }
                },
                onCloseTab: closeTab,
                onAddNewTab: {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        window.updateInspectorDeck(for: thread.id) { $0.openNewTab() }
                    }
                },
                onAddNewIncognitoTab: {
                    openIncognitoBrowserInInspector("about:blank")
                },
                onMentionPage: { page in
                    browser.mention(page, threadID: thread.id, host: host, window: window)
                },
                onToggleSidebar: onToggleSidebar
            )
            .guide(GuideTopic.inspector(deck.activeTab?.content))
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
            tabsBody(children: children, changedFiles: changedFiles, running: running, deck: deck, activeTabID: activeTabID)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if size.width >= 200, size.height >= 200 {
                        browser.lastViewportSize = size
                    }
                }
        }
        .background(VeilTheme.background)
        .task(id: thread.id) {
            browser.reset()
            terminal.reset()
            if let browserSpace {
                browser.applySpace(browserSpace, client: host.surfaceClient)
                syncBrowserPages(browserSpace.pages)
            }
            if let pending = window.pendingBrowserURL, pending.threadID == thread.id {
                window.pendingBrowserURL = nil
                openBrowserURLInInspector(pending.url)
            }
            async let terminalBoot: Void = { @MainActor in
                await terminal.sync(threadID: thread.id, host: host) { list in
                    syncTerminals(list)
                }
                fulfillPendingTerminalFocusIfNeeded()
            }()
            async let browserBoot: Void = browser.poll(threadID: thread.id, host: host) { pages in
                syncBrowserPages(pages)
            }
            _ = await (terminalBoot, browserBoot)
        }
        .onChange(of: browserSpace) { _, nextSpace in
            guard let nextSpace else { return }
            browser.applySpace(nextSpace, client: host.surfaceClient)
            syncBrowserPages(nextSpace.pages)
        }
        .onChange(of: window.pendingBrowserURL) { _, pending in
            guard let pending, pending.threadID == thread.id else { return }
            window.pendingBrowserURL = nil
            openBrowserURLInInspector(pending.url)
        }
        .onChange(of: deck.pendingBrowserFocus) { _, pending in
            guard pending else { return }
            Task {
                await browser.refresh(threadID: thread.id, host: host) { pages in
                    syncBrowserPages(pages)
                }
            }
        }
        .onChange(of: deck.pendingBrowserSurfaceID) { _, _ in
            guard deck.pendingBrowserFocus else { return }
            Task {
                await browser.refresh(threadID: thread.id, host: host) { pages in
                    syncBrowserPages(pages)
                }
            }
        }
        .onChange(of: deck.pendingTerminalFocus) { _, pending in
            guard pending else { return }
            Task {
                await terminal.sync(threadID: thread.id, host: host) { list in
                    syncTerminals(list)
                }
                fulfillPendingTerminalFocusIfNeeded()
            }
        }
        .onChange(of: host.connection) { _, status in
            if status == .connected {
                Task {
                    await terminal.sync(threadID: thread.id, host: host) { list in
                        syncTerminals(list)
                    }
                    fulfillPendingTerminalFocusIfNeeded()
                }
            } else {
                browser.stopAll()
                terminal.detachAll()
            }
        }
        .onDisappear {
            browser.stopAll()
            terminal.detachAll()
        }
    }

    private func sortedChildren() -> [VPThreadSummary] {
        var children = host.shell.threads.values.filter { $0.parentThreadID == thread.id }
        if children.count > 1 {
            children.sort { $0.createdAtMs > $1.createdAtMs }
        }
        return children
    }

    private func runningSubagentCount(children: [VPThreadSummary]) -> Int {
        var count = 0
        for item in nativeChildren where item.status == .inProgress { count += 1 }
        for child in children where child.status == .running { count += 1 }
        return count
    }

    @ViewBuilder
    private func tabsBody(
        children: [VPThreadSummary],
        changedFiles: Int,
        running: Int,
        deck: InspectorTabDeck,
        activeTabID: UUID?
    ) -> some View {
        let openTools = Set(deck.tabs.compactMap { tab -> InspectorTool? in
            switch tab.content {
            case let .tool(tool): tool
            case .browserOpening, .browser, .browserUnavailable: .browser
            case .terminalOpening, .terminal: .terminal
            case .newTab: nil
            }
        })
        ZStack {
            ForEach(deck.tabs) { tab in
                let isActive = tab.id == activeTabID
                tabContent(
                    for: tab,
                    isActive: isActive,
                    children: children,
                    changedFiles: changedFiles,
                    running: running,
                    deck: deck,
                    openTools: openTools
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(isActive ? 1 : 0)
                .allowsHitTesting(isActive)
                .accessibilityHidden(!isActive)
                .zIndex(isActive ? 1 : 0)
            }
        }
    }

    @ViewBuilder
    private func tabContent(
        for tab: InspectorTab,
        isActive: Bool,
        children: [VPThreadSummary],
        changedFiles: Int,
        running: Int,
        deck: InspectorTabDeck,
        openTools: Set<InspectorTool>
    ) -> some View {
        switch tab.content {
        case .newTab:
            InspectorNewTabView(
                thread: thread,
                changedFiles: changedFiles,
                runningSubagents: running,
                openTools: openTools,
                focusRequest: deck.focusNewTabSearchCount,
                isActive: isActive,
                onOpenTool: { tool in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        window.updateInspectorDeck(for: thread.id) { $0.openTool(tool, replacingTabID: tab.id) }
                    }
                },
                onOpenURL: { url in
                    openBrowser(url: url, replacing: tab.id)
                },
                onOpenURLIncognito: { url in
                    openBrowser(url: url, incognito: true, replacing: tab.id)
                },
                onOpenBrowser: {
                    openBrowser(url: "about:blank", replacing: tab.id)
                },
                onOpenBrowserIncognito: {
                    openBrowser(url: "about:blank", incognito: true, replacing: tab.id)
                },
                onOpenTerminal: {
                    openTerminal(replacing: tab.id)
                },
                onOpenFilesWithQuery: { query in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        window.updateInspectorDeck(for: thread.id) {
                            $0.openTool(.files, replacingTabID: tab.id, fileQuery: query)
                        }
                    }
                },
                onOpenFilePath: { path in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        window.updateInspectorDeck(for: thread.id) {
                            $0.openTool(.files, replacingTabID: tab.id, filePath: path)
                        }
                    }
                }
            )
        case .tool(.changes):
            if isGit {
                ReviewPanel(thread: thread, turns: turns, fileChanges: settledEdits,
                            reviewComments: $reviewComments, focusFilePath: $focusFilePath,
                            focusTurnID: $focusTurnID, isActive: isActive)
            } else if !reportedChanges.isEmpty {
                ReportedChanges(thread: thread, files: reportedChanges)
            } else {
                InspectorMessage(icon: "plus.forwardslash.minus", title: "inspector.changes.empty.title", message: "inspector.changes.empty.message")
            }
        case .tool(.files):
            FilesPanel(
                thread: thread,
                reviewComments: $reviewComments,
                isActive: isActive,
                initialQuery: deck.pendingFileQuery,
                initialFilePath: deck.pendingFilePath,
                onConsumeInitialQuery: {
                    window.updateInspectorDeck(for: thread.id) { $0.pendingFileQuery = "" }
                },
                onConsumeInitialFilePath: {
                    window.updateInspectorDeck(for: thread.id) { $0.pendingFilePath = "" }
                }
            )
            .id(thread.id)
        case let .browserOpening(url, incognito):
            BrowserPanel(
                threadID: thread.id,
                surfaceID: nil,
                openingURL: url,
                openingIncognito: incognito,
                agentName: VeilLabels.driver(thread.driver),
                browser: browser,
                isActive: isActive,
                onClose: { closeTab(tab) },
                onOpenIncognito: { openIncognitoBrowserInInspector($0) },
                onOpenWithProfile: { url, profile in openBrowserURLInInspector(url, profile: profile) },
                onRefresh: {
                    await browser.refresh(threadID: thread.id, host: host) { pages in
                        syncBrowserPages(pages)
                    }
                }
            )
        case let .browser(surfaceID) where window.surfaceWindows.contains(.browser(thread.id, surfaceID)):
            DetachedSurface(target: .browser(thread.id, surfaceID))
        case let .browser(surfaceID):
            BrowserPanel(
                threadID: thread.id,
                surfaceID: surfaceID,
                agentName: VeilLabels.driver(thread.driver),
                browser: browser,
                isActive: isActive,
                onClose: { closeTab(tab) },
                onDetach: {
                    window.surfaceWindows.browser(surfaceID, space: browser.space, thread: thread, host: host, owner: window)
                },
                onOpenIncognito: { openIncognitoBrowserInInspector($0) },
                onOpenWithProfile: { url, profile in openBrowserURLInInspector(url, profile: profile) },
                onRefresh: {
                    await browser.refresh(threadID: thread.id, host: host) { pages in
                        syncBrowserPages(pages)
                    }
                }
            )
        case .tool(.browser), .browserUnavailable:
            ContentUnavailableView {
                Label("browser.unavailable.title", systemImage: "globe")
            } description: {
                Text("browser.unavailable.message")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .tool(.subagents):
            SubagentsPanel(children: children, nativeChildren: nativeChildren, turns: turns, isActive: isActive)
        case .terminalOpening, .tool(.terminal):
            TerminalPanel(
                thread: thread,
                tabID: tab.id,
                terminalID: nil,
                isActive: isActive,
                store: terminal,
                onRestart: {},
                onRetryOpen: { openTerminal(replacing: tab.id) },
                onOpenURL: { url in
                    openTerminalURL(url)
                }
            )
        case let .terminal(terminalID):
            TerminalPanel(
                thread: thread,
                tabID: tab.id,
                terminalID: terminalID,
                isActive: isActive,
                store: terminal,
                onRestart: {
                    await restartTerminal(tabID: tab.id, terminalID: terminalID)
                },
                onRetryOpen: { openTerminal(replacing: tab.id) },
                onOpenURL: { url in
                    openTerminalURL(url)
                }
            )
        case .tool(.devices):
            if host.isConnected {
                MobilePanel(threadID: thread.id, isActive: isActive).id(thread.id)
            } else {
                InspectorMessage(icon: "iphone", title: "inspector.devices.unavailable.title", message: "inspector.devices.unavailable.message")
            }
        case .tool(.pipelines):
            if host.isConnected {
                PipelineInspector(thread: thread, isGit: isGit).id(thread.id)
            } else {
                InspectorMessage(icon: "arrow.triangle.branch", title: "inspector.pipelines.unavailable.title", message: "inspector.pipelines.unavailable.message")
            }
        }
    }

    private func syncBrowserPages(_ pages: [VPBrowserPage]) {
        let surfaceIDs = pages.map(\.surfaceID)
        let pending = browser.pendingOpenSurfaces
        let closing = browser.closingSurfaces
        let deferNew = browser.openingCount > 0
        window.updateInspectorDeck(for: thread.id) { deck in
            deck.syncBrowserPages(
                surfaceIDs: surfaceIDs,
                pendingOpenSurfaces: pending,
                closingSurfaces: closing,
                deferNewSurfaces: deferNew
            )
        }
    }

    private func openTerminalURL(_ raw: String) {
        guard let url = URL(string: raw) else {
            openBrowserURLInInspector(raw)
            return
        }
        if BrowserPreferences.shouldOpenInBuiltInBrowser(url) {
            openBrowserURLInInspector(raw)
        } else {
            SafeExternalOpen.open(url)
        }
    }

    private func openBrowserURLInInspector(_ url: String, profile: String = "") {
        if !browser.available {
            SafeExternalOpen.open(URL(string: url) ?? URL(fileURLWithPath: "/"))
            return
        }
        var targetTabID: UUID?
        window.updateInspectorDeck(for: thread.id) { deck in
            if let existingNewTab = deck.tabs.first(where: \.isNewTab) {
                targetTabID = existingNewTab.id
            } else {
                deck.openNewTab()
                targetTabID = deck.activeTab?.id
            }
        }
        if let targetTabID {
            openBrowser(url: url, profile: profile, replacing: targetTabID)
        }
    }

    private func openIncognitoBrowserInInspector(_ url: String) {
        var targetTabID: UUID?
        window.updateInspectorDeck(for: thread.id) { deck in
            if let existingNewTab = deck.tabs.first(where: \.isNewTab) {
                targetTabID = existingNewTab.id
            } else {
                deck.openNewTab()
                targetTabID = deck.activeTab?.id
            }
        }
        if let targetTabID {
            openBrowser(url: url, incognito: true, replacing: targetTabID)
        }
    }

    private func openBrowser(url: String, incognito: Bool = false, profile: String = "", replacing tabID: UUID) {
        if !browser.available {
            window.updateInspectorDeck(for: thread.id) { $0.replaceTabWithBrowserUnavailable(tabID) }
            return
        }
        let resolvedProfile = incognito
            ? "default"
            : (profile.isEmpty ? (UserDefaults.standard.string(forKey: BrowserPreferences.selectedProfileKey) ?? "default") : profile)
        var began = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
            window.updateInspectorDeck(for: thread.id) { deck in
                began = deck.beginBrowserOpen(inTabID: tabID, url: url, incognito: incognito)
            }
        }
        guard began else { return }
        browser.beginOpening()
        let threadID = thread.id
        let size = browser.lastViewportSize
        let viewport = (size.width > 0 && size.height > 0)
            ? CGSize(width: size.width, height: max(240, size.height - 47))
            : .zero
        Task {
            let surfaceID = await browser.openPage(
                threadID: threadID,
                url: url,
                incognito: incognito,
                profile: resolvedProfile,
                viewportSize: viewport,
                displayScale: displayScale,
                host: host
            )
            if let surfaceID {
                var attached = false
                window.updateInspectorDeck(for: threadID) { deck in
                    attached = deck.completeBrowserOpen(inTabID: tabID, surfaceID: surfaceID)
                }
                browser.endOpening()
                if !attached {
                    await browser.closePage(surfaceID: surfaceID, threadID: threadID, host: host) { pages in
                        syncBrowserPages(pages)
                    }
                } else {
                    await browser.refresh(threadID: threadID, host: host) { pages in
                        syncBrowserPages(pages)
                    }
                }
            } else {
                browser.endOpening()
                window.updateInspectorDeck(for: threadID) { deck in
                    if !browser.available {
                        deck.replaceTabWithBrowserUnavailable(tabID)
                    } else {
                        deck.revertBrowserOpen(inTabID: tabID)
                    }
                }
            }
        }
    }

    private func closeTab(_ tab: InspectorTab) {
        var result = InspectorTabDeck.CloseTabResult(closedSurfaceID: nil, closedTerminalID: nil, shouldHideSidebar: false)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
            window.updateInspectorDeck(for: thread.id) { deck in
                result = deck.closeTab(tab.id)
            }
            if result.shouldHideSidebar {
                window.setRightPane(nil, for: thread.id)
            }
        }
        terminal.openErrors.removeValue(forKey: tab.id)
        if let surfaceID = result.closedSurfaceID {
            window.surfaceWindows.close(.browser(thread.id, surfaceID))
            Task {
                await browser.closePage(surfaceID: surfaceID, threadID: thread.id, host: host) { pages in
                    syncBrowserPages(pages)
                }
            }
        }
        if let terminalID = result.closedTerminalID {
            Task {
                await terminal.close(terminalID: terminalID, threadID: thread.id, host: host) { list in
                    syncTerminals(list)
                }
            }
        }
    }

    private func syncTerminals(_ list: [VPTerminalSessionInfo]) {
        let terminalIDs = list.map(\.terminalID)
        let pending = terminal.pendingOpenTerminals
        let closing = terminal.closingTerminals
        let deferNew = terminal.openingCount > 0
        window.updateInspectorDeck(for: thread.id) { deck in
            deck.syncTerminals(
                terminalIDs: terminalIDs,
                pendingOpenTerminals: pending,
                closingTerminals: closing,
                deferNewTerminals: deferNew
            )
        }
    }

    private func fulfillPendingTerminalFocusIfNeeded() {
        guard host.connection == .connected,
              window.inspectorDeck(for: thread.id).pendingTerminalFocus else {
            return
        }
        var tabID: UUID?
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
            window.updateInspectorDeck(for: thread.id) { deck in
                guard deck.pendingTerminalFocus else { return }
                tabID = deck.openTerminalPlaceholder()
            }
        }
        if let tabID {
            launchTerminal(inTabID: tabID)
        }
    }

    private func openTerminal(replacing tabID: UUID) {
        var began = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
            window.updateInspectorDeck(for: thread.id) { deck in
                began = deck.beginTerminalOpen(inTabID: tabID)
            }
        }
        guard began else { return }
        launchTerminal(inTabID: tabID)
    }

    private func launchTerminal(inTabID tabID: UUID) {
        terminal.beginOpening()
        let threadID = thread.id
        let cwd = thread.workspacePath
        Task {
            let info = await terminal.openNew(threadID: threadID, cwd: cwd, tabID: tabID, host: host)
            if let info {
                var attached = false
                window.updateInspectorDeck(for: threadID) { deck in
                    attached = deck.completeTerminalOpen(inTabID: tabID, terminalID: info.terminalID)
                }
                terminal.endOpening()
                if !attached {
                    await terminal.close(terminalID: info.terminalID, threadID: threadID, host: host) { list in
                        syncTerminals(list)
                    }
                } else {
                    await terminal.sync(threadID: threadID, host: host) { list in
                        syncTerminals(list)
                    }
                }
            } else {
                terminal.endOpening()
            }
        }
    }

    private func restartTerminal(tabID: UUID, terminalID: String) async {
        terminal.beginOpening()
        let threadID = thread.id
        let cwd = thread.workspacePath
        let info = await terminal.restart(terminalID: terminalID, threadID: threadID, cwd: cwd, tabID: tabID, host: host)
        if let info {
            var attached = false
            window.updateInspectorDeck(for: threadID) { deck in
                attached = deck.replaceTerminal(inTabID: tabID, with: info.terminalID)
            }
            terminal.endOpening()
            if !attached {
                await terminal.close(terminalID: info.terminalID, threadID: threadID, host: host) { list in
                    syncTerminals(list)
                }
            } else {
                await terminal.sync(threadID: threadID, host: host) { list in
                    syncTerminals(list)
                }
            }
        } else {
            terminal.endOpening()
        }
    }
}

/// Centered, truthful empty/unavailable state for tabs whose backing feature
/// has not landed yet. These never pretend that an unsupported capability exists.
struct InspectorMessage: View {
    let icon: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(message)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(18)
    }
}

/// Native children report to their parent. Only Veil child threads can be opened.
struct NativeSubagentRow: View {
    let item: VPItem
    let band: SubagentBand?
    let read: @MainActor (UInt64) async throws -> VPItemBodyResponse
    @State private var expanded = false

    private var child: VPNativeSubagent { item.toolCall.subagent }
    private var running: Bool { item.status == .inProgress }
    private var title: String {
        child.name.isEmpty ? VeilLabels.driver(child.driver) : child.name
    }

    private var status: (LocalizedStringKey, String, Color) {
        switch item.status {
        case .inProgress: ("inspector.subagents.running", "circle.dotted", VeilTheme.link)
        case .completed where child.reportedOutcome: ("inspector.subagents.completed", "checkmark.circle", VeilTheme.added)
        case .failed: ("inspector.subagents.failed", "exclamationmark.circle", VeilTheme.danger)
        case .interrupted, .declined: ("inspector.subagents.stopped", "stop.circle", VeilTheme.secondaryText)
        default: ("inspector.subagents.unconfirmed", "questionmark.circle", VeilTheme.secondaryText)
        }
    }

    private var preview: String {
        let tool = item.toolCall
        if !running, !tool.resultSummary.isEmpty { return tool.resultSummary }
        return child.progress.isEmpty ? tool.argumentsSummary : child.progress
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        AgentLogo(child.driver, size: 16)
                        Text(verbatim: title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        Text("inspector.subagents.number \(Int(clamping: item.ordinal))")
                            .foregroundStyle(VeilTheme.secondaryText).monospacedDigit()
                        Spacer(minLength: 0)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(VeilTheme.secondaryText)
                    }
                    HStack(spacing: 5) {
                        if running {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: status.1).foregroundStyle(status.2)
                        }
                        Text(status.0)
                        if child.toolCount > 0 {
                            Text("inspector.subagents.tools \(Int(child.toolCount))").lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if item.createdAtMs > 0 {
                            if running {
                                Text(Date(timeIntervalSince1970: Double(item.createdAtMs) / 1000), style: .timer)
                                    .monospacedDigit().fixedSize()
                            } else {
                                Text(Duration.milliseconds(max(0, item.updatedAtMs - item.createdAtMs)), format: .time(pattern: .minuteSecond))
                                    .monospacedDigit()
                            }
                        }
                    }
                    .foregroundStyle(VeilTheme.secondaryText)
                    if let band {
                        band.tintColor(status.2)
                    }
                    if child.hasReportedTokens || (band != nil && !child.model.isEmpty) {
                        HStack(spacing: 4) {
                            if band != nil && !child.model.isEmpty {
                                Text(verbatim: child.model).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 2)
                            if child.hasReportedTokens {
                                Text("subagents.timeline.tokens \(TokenFormat.compact(child.reportedTokens))")
                                    .monospacedDigit().fixedSize()
                            }
                        }
                        .foregroundStyle(VeilTheme.secondaryText)
                    }
                    if !expanded, !preview.isEmpty, band == nil {
                        Text(verbatim: preview).lineLimit(2).multilineTextAlignment(.leading)
                            .font(.system(size: 12)).foregroundStyle(VeilTheme.primaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("inspector.subagent.\(item.id)")
            if expanded {
                NativeSubagentContext(item: item, read: read)
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(VeilTheme.primaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

}

/// The subscription only carries a bounded preview. Fetch original context for
/// visible, expanded rows, coalescing streaming refreshes within a time slice.
private struct NativeSubagentContext: View {
    let item: VPItem
    let read: @MainActor (UInt64) async throws -> VPItemBodyResponse
    @State private var history = SubagentHistory()
    @State private var loadingEarlier = false
    @State private var retryBefore: UInt64?

    private var child: VPNativeSubagent { item.toolCall.subagent }
    private var revision: String {
        "\(item.id)-\(item.status.rawValue)-\(child.stepCount)-\(item.updatedAtMs / 400)"
    }

    var body: some View {
        let task = history.task.isEmpty ? item.toolCall.argumentsSummary : history.task
        let result = history.result.isEmpty ? item.toolCall.resultSummary : history.result
        VStack(alignment: .leading, spacing: 9) {
            if !child.name.isEmpty || !child.model.isEmpty {
                Text(verbatim: [VeilLabels.driver(child.driver), child.model].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            detail("inspector.subagents.task", task)
            if !history.steps.isEmpty {
                Text("inspector.subagents.progress").foregroundStyle(VeilTheme.secondaryText)
                if history.hasEarlier, let before = history.steps.first?.ordinal {
                    Button("inspector.subagents.earlier") { Task { await load(before) } }
                        .buttonStyle(.link).disabled(loadingEarlier)
                }
                ForEach(history.steps, id: \.ordinal) { step in
                    if !(step.isMessage && step.ordinal == history.steps.last?.ordinal && step.text == result) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: step.isMessage ? "text.bubble" : "wrench.and.screwdriver")
                                .frame(width: 13).foregroundStyle(VeilTheme.secondaryText)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Date(timeIntervalSince1970: Double(step.createdAtMs) / 1000), format: .dateTime.hour().minute().second())
                                    .monospacedDigit().foregroundStyle(VeilTheme.secondaryText)
                                selectable(step.text)
                            }
                        }
                    }
                }
            } else if !child.progress.isEmpty && child.progress != result {
                detail("inspector.subagents.progress", child.progress)
            }
            detail("inspector.subagents.result", result)
            if let retryBefore {
                Button("inspector.subagents.retry") { Task { await load(retryBefore) } }.buttonStyle(.link)
            } else if !history.loaded {
                ProgressView().controlSize(.mini)
            } else if item.status != .inProgress && result.isEmpty {
                Text("inspector.subagents.missingResult").foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: revision) { await load(0) }
    }

    private func load(_ before: UInt64) async {
        if before != 0 { loadingEarlier = true }
        defer { if before != 0 { loadingEarlier = false } }
        do {
            let page = try await read(before)
            guard !Task.isCancelled else { return }
            history.apply(page, before: before)
            if retryBefore == before { retryBefore = nil }
        } catch {
            if !Task.isCancelled { retryBefore = before }
        }
    }

    private func selectable(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12.5)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func detail(_ label: LocalizedStringKey, _ text: String) -> some View {
        if !text.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).foregroundStyle(VeilTheme.secondaryText)
                selectable(text)
            }
        }
    }
}
