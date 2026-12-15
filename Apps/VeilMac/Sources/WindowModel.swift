import AppKit
import Foundation
import Observation
import VeilClientRuntime
import VeilProtocol

/// What the main area shows.
enum Route: Hashable, Sendable, WindowNavigationRoute {
    case newThread(projectID: String?)
    case thread(String)
    case board
    case scheduled
    case agents
    case usage
    case library(AgentLibrarySection)
    /// MA-50. Both destinations are gated by the host’s team.v1 capability.
    case chats(chatID: String?)
    case members

    var threadID: String? {
        if case let .thread(id) = self { id } else { nil }
    }

    var newThreadProjectID: String? {
        if case let .newThread(projectID) = self { projectID } else { nil }
    }

    var isConversation: Bool {
        switch self {
        case .newThread, .thread: true
        case .board, .scheduled, .agents, .usage, .library, .chats, .members: false
        }
    }

    var isChats: Bool {
        if case .chats = self { true } else { false }
    }

    static func threadRoute(_ id: String) -> Route { .thread(id) }
    static var defaultConversationRoute: Route { .newThread(projectID: nil) }
}

/// The open main windows, in creation order (MAC-01). Menu commands act on
/// the key window; notification clicks on the frontmost one.
@MainActor
enum WindowRegistry {
    private struct Entry { weak var model: WindowModel? }
    private static var entries: [Entry] = []

    static func register(_ model: WindowModel) {
        entries.removeAll { $0.model == nil }
        if !entries.contains(where: { $0.model === model }) { entries.append(Entry(model: model)) }
    }

    /// The window keyboard input and menu commands belong to.
    static var key: WindowModel? { all().first { $0.nsWindow?.isKeyWindow == true } }

    /// Side-effect-free owner for global alerts and onboarding across multi-window sessions.
    static var preferredOwner: WindowModel? {
        key ?? all().first { $0.nsWindow?.isVisible == true } ?? all().first
    }

    /// The window a notification click belongs to: the key window, else the
    /// frontmost visible one, brought forward.
    static var frontmost: WindowModel? {
        if let key { return key }
        guard let model = all().first(where: { $0.nsWindow?.isVisible == true || $0.nsWindow?.isMiniaturized == true }) else { return nil }
        model.nsWindow?.deminiaturize(nil)
        model.nsWindow?.makeKeyAndOrderFront(nil)
        return model
    }

    static func closeThreads(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for model in all() {
            model.closeThreads(ids)
        }
    }

    static func closeProject(_ projectID: String, threadIDs: Set<String> = []) {
        for model in all() {
            model.closeProject(projectID, threadIDs: threadIDs)
        }
    }

    private static func all() -> [WindowModel] {
        entries.removeAll { $0.model == nil }
        return entries.compactMap(\.model)
    }
}

/// MAC-01. Only one title bar destination can be active at a time: overview
/// floats over the conversation while tools (including changes) dock as a right sidebar.
typealias RightPane = ThreadRightPane

typealias Inspector = InspectorTool

/// Per-window navigation and layout state. Layout choices are device
/// preferences and persist locally (OPS-01).
@MainActor @Observable
final class WindowModel {
    @ObservationIgnored let fileDrafts = FileEditDraftStore()

    /// Per-thread timeline disclosures and scroll position remembered across tab switches.
    struct ThreadViewMemory {
        var expandedTurns: Set<String> = []
        var expandedActivityGroups: Set<String> = []
        var atBottom: Bool = true
        var anchorRowID: String?
    }

    struct PendingBrowserURL: Equatable {
        let id = UUID()
        let threadID: String
        let url: String
    }

    var providerSetup: ProviderSetupSheet?
    var scheduledTaskEditor: ScheduledTaskEditorTarget?
    var pendingPromptLink: PromptLink?
    var pendingBrowserURL: PendingBrowserURL?
    @ObservationIgnored var threadViewStates: [String: ThreadViewMemory] = [:]
    var showingCommands = false
    var showingWhatsNew = false
    /// Return to the same conversation and profile when switching rail destinations.
    var lastChatID: String?
    // Navigation state belongs to this window; never persist message contents here.
    var chatPanels: [String: Bool] = [:]
    var chatTasks: [String: String] = [:]
    var selectedMemberID: String?
    private var navigation = WindowNavigation<Route>()
    var splitThreadID: String? {
        get { navigation.splitThreadID }
        set { navigation.splitThreadID = newValue }
    }
    var route: Route { navigation.route }
    var back: [Route] { navigation.back }
    var forward: [Route] { navigation.forward }
    /// Bumped to ask the visible composer for keyboard focus.
    private(set) var focusRequest = 0
    /// Bumped by `⌘F` to open the in-thread timeline find bar.
    private(set) var findRequest = 0
    /// Per-thread unified right-sidebar tab deck, remembered across thread switches.
    var inspectorDecks: [String: InspectorTabDeck] = [:]
    private var rightPanes = ThreadRightPanes()
    @ObservationIgnored private var initialInspectorTabIDs: [String: UUID] = [:]
    private var browserPresentation = BrowserPresentationTracker()
    /// The window this model belongs to; captured once the view is in it.
    let surfaceWindows = SurfaceWindows()
    @ObservationIgnored weak var nsWindow: NSWindow?

    var sidebarVisible: Bool { didSet { defaults.set(sidebarVisible, forKey: Keys.sidebar) } }
    /// Whether the thread/project sidebar list is currently shown.
    /// Global pages (board, agents, usage, library) hide it and keep only the icon rail.
    var showsSidebarList: Bool { route.isConversation && sidebarVisible }
    var rightPane: RightPane? { rightPanes.pane(for: selectedThread) }
    var isInspectorExpanded: Bool { rightPanes.isExpanded(for: selectedThread) }
    var sidebarWidth: Double { didSet { defaults.set(sidebarWidth, forKey: Keys.width) } }
    var reviewWidth: Double { didSet { defaults.set(reviewWidth, forKey: Keys.reviewWidth) } }

    @ObservationIgnored private let defaults = UserDefaults.standard
    private enum Keys {
        static let sidebar = "layout.sidebar.visible"
        static let width = "layout.sidebar.width"
        static let reviewWidth = "layout.review.width"
    }

    init() {
        sidebarVisible = defaults.object(forKey: Keys.sidebar) as? Bool ?? true
        sidebarWidth = defaults.object(forKey: Keys.width) as? Double ?? 264
        reviewWidth = defaults.object(forKey: Keys.reviewWidth) as? Double ?? 560
    }

    func rightPane(for threadID: String) -> RightPane? {
        rightPanes.pane(for: threadID)
    }

    func isInspectorExpanded(for threadID: String) -> Bool {
        rightPanes.isExpanded(for: threadID)
    }

    func setRightPane(_ pane: RightPane?, for threadID: String) {
        rightPanes.setPane(pane, for: threadID)
    }

    func togglePane(_ pane: RightPane, for threadID: String? = nil) {
        guard let target = threadID ?? selectedThread else { return }
        rightPanes.togglePane(pane, for: target)
    }

    func toggleExpandInspector(for threadID: String? = nil) {
        guard let target = threadID ?? selectedThread else { return }
        rightPanes.toggleExpanded(for: target)
    }

    func revealConversation() {
        if let id = selectedThread {
            rightPanes.collapseInspector(for: id)
        }
    }

    func consumeBrowserPresentation(space: VPBrowserSpace?, hostStartedAtMs: Int64, for threadID: String) -> BrowserPresentationDecision {
        browserPresentation.decide(for: threadID, space: space, hostStartedAtMs: hostStartedAtMs)
    }

    private func initialTabID(for threadID: String) -> UUID {
        if let existing = initialInspectorTabIDs[threadID] {
            return existing
        }
        let created = UUID()
        initialInspectorTabIDs[threadID] = created
        return created
    }

    func inspectorDeck(for threadID: String) -> InspectorTabDeck {
        inspectorDecks[threadID] ?? InspectorTabDeck(initialTabID: initialTabID(for: threadID))
    }

    func updateInspectorDeck(for threadID: String, _ mutate: (inout InspectorTabDeck) -> Void) {
        let base = inspectorDecks[threadID] ?? InspectorTabDeck(initialTabID: initialTabID(for: threadID))
        var updated = base
        mutate(&updated)
        guard updated != base else { return }
        inspectorDecks[threadID] = updated
        if inspectorDecks.count > 64,
           let oldest = inspectorDecks.keys.first(where: { $0 != threadID }) {
            inspectorDecks.removeValue(forKey: oldest)
            initialInspectorTabIDs.removeValue(forKey: oldest)
        }
    }

    func openTool(_ tool: InspectorTool, for threadID: String, fileQuery: String? = nil, filePath: String? = nil) {
        updateInspectorDeck(for: threadID) { deck in
            deck.openTool(tool, replacingTabID: deck.activeTab?.isNewTab == true ? deck.activeTab?.id : nil, fileQuery: fileQuery, filePath: filePath)
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func openNewTab(for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            deck.openNewTab()
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func presentBrowser(surfaceID: String?, pages: [String]? = nil, for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            let replacing = deck.activeTab?.isNewTab == true ? deck.activeTab?.id : nil
            deck.requestBrowserFocus(surfaceID: surfaceID, replacingTabID: replacing)
            if let pages, !pages.isEmpty {
                deck.syncBrowserPages(surfaceIDs: pages, pendingOpenSurfaces: [], closingSurfaces: [])
            }
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func openBrowserURL(_ url: String, for threadID: String) {
        rightPanes.setPane(.tools, for: threadID)
        pendingBrowserURL = PendingBrowserURL(threadID: threadID, url: url)
    }

    func presentTerminal(_ id: String, for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            let placeholder = deck.openTerminalPlaceholder()
            _ = deck.completeTerminalOpen(inTabID: placeholder, terminalID: id)
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func presentTerminal(for threadID: String) {
        updateInspectorDeck(for: threadID) { deck in
            let replacing = deck.activeTab?.isNewTab == true ? deck.activeTab?.id : nil
            deck.requestTerminalFocus(replacingTabID: replacing)
        }
        rightPanes.setPane(.tools, for: threadID)
    }

    func isShowingBrowser(for threadID: String) -> Bool {
        inspectorDeck(for: threadID).activeTab?.isBrowser == true
    }

    func toggleSplit(fallbackThreadID: String?) {
        guard let current = selectedThread else { return }
        if splitThreadID != nil {
            splitThreadID = nil
        } else if let fallbackThreadID, fallbackThreadID != current {
            rightPanes.collapseInspector(for: current)
            splitThreadID = fallbackThreadID
        }
    }

    func closeSplit() {
        splitThreadID = nil
    }

    var selectedThread: String? { navigation.selectedThread }
    var canGoBack: Bool { navigation.canGoBack }
    var canGoForward: Bool { navigation.canGoForward }

    func go(_ next: Route) {
        if navigation.go(next) {
            focusComposer()
        }
    }

    func goBack() {
        navigation.goBack()
    }

    func goForward() {
        navigation.goForward()
    }

    /// Leaves any global page for the most recent conversation view.
    func showConversations() {
        if navigation.showConversations() {
            focusComposer()
        }
    }

    func closeThreads(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let previousRoute = route
        let changed = navigation.closeThreads(ids)
        discardThreadState(for: ids)
        if changed, route != previousRoute {
            focusComposer()
        }
    }

    func closeProject(_ projectID: String, threadIDs: Set<String> = []) {
        let previousRoute = route
        let changed = navigation.closeProject(projectID, threadIDs: threadIDs)
        discardThreadState(for: threadIDs)
        if changed, route != previousRoute {
            focusComposer()
        }
    }

    private func discardThreadState(for ids: Set<String>) {
        surfaceWindows.discard(ids)
        rightPanes.discard(ids)
        browserPresentation.discard(ids)
        for id in ids {
            threadViewStates.removeValue(forKey: id)
            inspectorDecks.removeValue(forKey: id)
            initialInspectorTabIDs.removeValue(forKey: id)
        }
    }

    func focusComposer() { focusRequest += 1 }
    func openFind() {
        revealConversation()
        findRequest += 1
    }
}
