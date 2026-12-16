import Foundation
import VeilProtocol

/// Route abstraction so window history and thread-dismissal rules stay pure and testable in `VeilClientRuntime`.
public protocol WindowNavigationRoute: Hashable, Sendable {
    var threadID: String? { get }
    var newThreadProjectID: String? { get }
    var isConversation: Bool { get }
    static func threadRoute(_ id: String) -> Self
    static var defaultConversationRoute: Self { get }
    /// Initial route when opening a new window (RT-08). Defaults to `defaultConversationRoute`.
    static var initialRoute: Self { get }
}

public extension WindowNavigationRoute {
    static var initialRoute: Self { defaultConversationRoute }
}

/// Pure navigation stack and split-pane state for a main window.
public struct WindowNavigation<Route: WindowNavigationRoute>: Sendable, Equatable {
    public private(set) var route: Route {
        didSet {
            if let id = route.threadID, splitThreadID == id {
                splitThreadID = nil
            }
        }
    }
    public var splitThreadID: String?
    public private(set) var back: [Route]
    public private(set) var forward: [Route]

    public init(
        route: Route = .defaultConversationRoute,
        splitThreadID: String? = nil,
        back: [Route] = [],
        forward: [Route] = []
    ) {
        self.route = route
        self.splitThreadID = route.threadID == splitThreadID && splitThreadID != nil ? nil : splitThreadID
        self.back = back
        self.forward = forward
    }

    public var selectedThread: String? { route.threadID }
    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }

    @discardableResult
    public mutating func go(_ next: Route) -> Bool {
        guard next != route else { return false }
        back.append(route)
        if back.count > 100 { back.removeFirst() }
        forward = []
        route = next
        return true
    }

    @discardableResult
    public mutating func goBack() -> Bool {
        guard let previous = back.popLast() else { return false }
        forward.append(route)
        route = previous
        return true
    }

    @discardableResult
    public mutating func goForward() -> Bool {
        guard let next = forward.popLast() else { return false }
        back.append(route)
        route = next
        return true
    }

    /// Leaves any global page for the most recent conversation view.
    @discardableResult
    public mutating func showConversations() -> Bool {
        guard !route.isConversation else { return false }
        return go(back.last(where: \.isConversation) ?? .defaultConversationRoute)
    }

    /// Dismisses closed/deactivated threads from the primary pane, split pane, and navigation history.
    @discardableResult
    public mutating func closeThreads(_ ids: Set<String>) -> Bool {
        guard !ids.isEmpty else { return false }
        let oldRoute = route
        let oldSplit = splitThreadID

        back = Self.compacting(back.filter { $0.threadID.map { !ids.contains($0) } ?? true })
        forward = Self.compacting(forward.filter { $0.threadID.map { !ids.contains($0) } ?? true })

        if let split = splitThreadID, ids.contains(split) {
            splitThreadID = nil
        }

        if let current = route.threadID, ids.contains(current) {
            if let remainingSplit = splitThreadID {
                splitThreadID = nil
                route = .threadRoute(remainingSplit)
            } else {
                route = .defaultConversationRoute
            }
        }

        while back.last == route { back.removeLast() }
        while forward.last == route { forward.removeLast() }
        return route != oldRoute || splitThreadID != oldSplit
    }

    /// Dismisses a removed project's threads and new-thread drafts from the window and navigation history.
    @discardableResult
    public mutating func closeProject(_ projectID: String, threadIDs: Set<String> = []) -> Bool {
        let oldRoute = route
        let oldSplit = splitThreadID

        _ = closeThreads(threadIDs)
        back = Self.compacting(back.filter { $0.newThreadProjectID != projectID })
        forward = Self.compacting(forward.filter { $0.newThreadProjectID != projectID })

        if route.newThreadProjectID == projectID {
            route = .defaultConversationRoute
        }

        while back.last == route { back.removeLast() }
        while forward.last == route { forward.removeLast() }
        return route != oldRoute || splitThreadID != oldSplit
    }

    private static func compacting(_ routes: [Route]) -> [Route] {
        var result: [Route] = []
        result.reserveCapacity(routes.count)
        for item in routes where result.last != item {
            result.append(item)
        }
        return result
    }
}

public extension VPThreadLifecycle {
    /// Whether setting this lifecycle moves a thread out of active display and should close open panes.
    var dismissesDisplayedThread: Bool {
        switch self {
        case .done, .later, .archived: true
        case .unspecified, .active, .UNRECOGNIZED: false
        }
    }
}

/// Rules deciding when host updates mean an open thread left the active set or transitioned into a closed lifecycle.
public enum ThreadDismissal {
    /// Threads that were previously in `previous.threads` (active shell set) and left in a shell delta.
    /// Checking `previous.threads[id] != nil` avoids closing a `.done` thread opened from the Board when
    /// a non-dismissing update (like toggling pin) arrives via `inactiveThreadIds`.
    /// Bound task threads are excluded here because completing a task via acceptance (`done`) must keep
    /// the thread open so the user sees the completed task bar and integration outlet (THR-20, §6.4);
    /// archiving a task thread is handled via `didDeactivate` (lifecycle `.archived`) and explicit close.
    public static func deactivatedThreads(
        from previous: ShellModel,
        applying update: VPShellUpdate,
        to current: ShellModel
    ) -> Set<String> {
        guard previous.hasSnapshot, case let .delta(delta) = update.kind else { return [] }
        return Set(delta.inactiveThreadIds.filter { id in
            guard let prev = previous.threads[id], current.threads[id] == nil else { return false }
            return prev.taskID.isEmpty
        })
    }

    /// Whether an open `ThreadStore` transitioned into a dismissing lifecycle via a live delta.
    /// Snapshots return `false` so opening a `.done` thread from the Board or reconnecting never dismisses it.
    /// Task threads transitioning to `.done` (via acceptance) also return `false` (THR-20).
    public static func didDeactivate(
        previousLifecycle: VPThreadLifecycle?,
        update: VPThreadUpdate,
        currentLifecycle: VPThreadLifecycle?
    ) -> Bool {
        guard case let .delta(delta) = update.kind,
              delta.hasThread,
              let current = currentLifecycle,
              current.dismissesDisplayedThread else {
            return false
        }
        if !delta.thread.taskID.isEmpty, current == .done {
            return false
        }
        return previousLifecycle != current
    }
}

/// Right-hand destination active for a single thread: floating overview or docked tools sidebar.
public enum ThreadRightPane: String, Hashable, Sendable {
    case overview
    case tools
}

/// Per-thread right-pane visibility and full-width inspector expansion state.
public struct ThreadRightPaneState: Equatable, Sendable {
    public var pane: ThreadRightPane?
    public var isExpanded: Bool

    public init(pane: ThreadRightPane? = nil, isExpanded: Bool = false) {
        self.pane = pane
        self.isExpanded = pane == .tools ? isExpanded : false
    }

    public static let closed = Self()
}

/// Tracks per-thread right-pane state so each thread starts closed and remembers
/// its own open/expanded state across thread switches, bounded by an LRU cap.
public struct ThreadRightPanes: Equatable, Sendable {
    private var states: [String: ThreadRightPaneState] = [:]
    private var order: [String] = []
    private let maxEntries: Int

    public init(maxEntries: Int = 128) {
        self.maxEntries = max(1, maxEntries)
    }

    public func state(for threadID: String?) -> ThreadRightPaneState {
        guard let threadID, let state = states[threadID] else { return .closed }
        return state
    }

    public func pane(for threadID: String?) -> ThreadRightPane? {
        state(for: threadID).pane
    }

    public func isExpanded(for threadID: String?) -> Bool {
        state(for: threadID).isExpanded
    }

    public mutating func setPane(_ pane: ThreadRightPane?, for threadID: String) {
        guard let pane else {
            states.removeValue(forKey: threadID)
            order.removeAll { $0 == threadID }
            return
        }
        switch pane {
        case .overview:
            states[threadID] = ThreadRightPaneState(pane: .overview, isExpanded: false)
        case .tools:
            let expanded = states[threadID]?.pane == .tools ? (states[threadID]?.isExpanded ?? false) : false
            states[threadID] = ThreadRightPaneState(pane: .tools, isExpanded: expanded)
        }
        touch(threadID)
    }

    public mutating func togglePane(_ pane: ThreadRightPane, for threadID: String) {
        setPane(self.pane(for: threadID) == pane ? nil : pane, for: threadID)
    }

    public mutating func toggleExpanded(for threadID: String) {
        guard var entry = states[threadID], entry.pane == .tools else { return }
        entry.isExpanded.toggle()
        states[threadID] = entry
        touch(threadID)
    }

    public mutating func collapseInspector(for threadID: String) {
        guard var entry = states[threadID], entry.isExpanded else { return }
        entry.isExpanded = false
        states[threadID] = entry
    }

    public mutating func discard(_ threadIDs: Set<String>) {
        guard !threadIDs.isEmpty else { return }
        for id in threadIDs {
            states.removeValue(forKey: id)
        }
        order.removeAll { threadIDs.contains($0) }
    }

    private mutating func touch(_ threadID: String) {
        order.removeAll { $0 == threadID }
        order.append(threadID)
        while order.count > maxEntries {
            let evicted = order.removeFirst()
            states.removeValue(forKey: evicted)
        }
    }
}

/// Action derived from a thread's `VPBrowserSpace` presentation signal.
public enum BrowserPresentationDecision: Equatable, Sendable {
    case none
    case present(surfaceID: String?, pageIDs: [String])
    case hideIfShowingBrowser
}

/// Deduplicates per-thread `present_seq` presentation triggers across snapshot/delta updates
/// while automatically resetting monotonicity when the host restarts (`hostStartedAtMs` changes).
public struct BrowserPresentationTracker: Equatable, Sendable {
    public struct Stamp: Equatable, Sendable {
        public let hostStartedAtMs: Int64
        public let seq: UInt64

        public init(hostStartedAtMs: Int64, seq: UInt64) {
            self.hostStartedAtMs = hostStartedAtMs
            self.seq = seq
        }
    }

    private var handled: [String: Stamp] = [:]

    public init() {}

    public mutating func decide(
        for threadID: String,
        space: VPBrowserSpace?,
        hostStartedAtMs: Int64
    ) -> BrowserPresentationDecision {
        guard let space, space.presentSeq > 0 else { return .none }
        if let previous = handled[threadID],
           previous.hostStartedAtMs == hostStartedAtMs,
           space.presentSeq <= previous.seq {
            return .none
        }
        handled[threadID] = Stamp(hostStartedAtMs: hostStartedAtMs, seq: space.presentSeq)

        if space.presentRequested {
            let pageIDs = space.pages.map(\.surfaceID)
            guard !pageIDs.isEmpty else { return .none }
            let target = !space.presentSurfaceID.isEmpty && pageIDs.contains(space.presentSurfaceID)
                ? space.presentSurfaceID
                : pageIDs.last
            return .present(surfaceID: target, pageIDs: pageIDs)
        }
        return .hideIfShowingBrowser
    }

    public mutating func discard(_ threadIDs: Set<String>) {
        guard !threadIDs.isEmpty else { return }
        for id in threadIDs {
            handled.removeValue(forKey: id)
        }
    }
}
