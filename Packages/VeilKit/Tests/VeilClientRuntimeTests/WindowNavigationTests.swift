import Testing
import VeilProtocol
@testable import VeilClientRuntime

private enum TestRoute: Hashable, Sendable, WindowNavigationRoute {
    case newThread(projectID: String?)
    case thread(String)
    case board

    var threadID: String? {
        if case let .thread(id) = self { id } else { nil }
    }

    var newThreadProjectID: String? {
        if case let .newThread(projectID) = self { projectID } else { nil }
    }

    var isConversation: Bool {
        switch self {
        case .newThread, .thread: true
        case .board: false
        }
    }

    static func threadRoute(_ id: String) -> TestRoute { .thread(id) }
    static var defaultConversationRoute: TestRoute { .newThread(projectID: nil) }
}

private func threadSummary(_ id: String, lifecycle: VPThreadLifecycle = .active) -> VPThreadSummary {
    .with {
        $0.id = id
        $0.lifecycle = lifecycle
    }
}

@Suite struct WindowNavigationTests {
    @Test func closingActiveThreadResetsToNewThreadAndScrubsHistory() {
        var nav = WindowNavigation<TestRoute>()
        nav.go(.thread("t1"))
        nav.go(.board)
        nav.go(.thread("t2"))
        nav.goBack() // board
        nav.goBack() // t1

        #expect(nav.route == .thread("t1"))
        #expect(nav.back == [.newThread(projectID: nil)])
        #expect(nav.forward == [.thread("t2"), .board])

        let changed = nav.closeThreads(["t1"])
        #expect(changed)
        #expect(nav.route == .newThread(projectID: nil))
        #expect(nav.back.isEmpty)
        #expect(nav.forward == [.thread("t2"), .board])
    }

    @Test func closingHistoryDeduplicatesAdjacentAndTrailingRoutes() {
        var nav = WindowNavigation<TestRoute>()
        nav.go(.thread("t1"))
        nav.go(.newThread(projectID: nil))
        nav.go(.thread("t1"))
        // Back stack is [.newThread(nil), .thread("t1"), .newThread(nil)], route is .thread("t1")
        let changed = nav.closeThreads(["t1"])
        #expect(changed)
        #expect(nav.route == .newThread(projectID: nil))
        #expect(nav.back.isEmpty)
        #expect(nav.forward.isEmpty)

        // Adjacent duplicates inside back/forward are also collapsed.
        var nav2 = WindowNavigation<TestRoute>()
        nav2.go(.board)
        nav2.go(.thread("t1"))
        nav2.go(.board)
        nav2.go(.thread("t2"))
        let changed2 = nav2.closeThreads(["t1"])
        #expect(!changed2)
        #expect(nav2.route == .thread("t2"))
        #expect(nav2.back == [.newThread(projectID: nil), .board])
    }

    @Test func closingNonActiveThreadPreservesRouteAndScrubsHistory() {
        var nav = WindowNavigation<TestRoute>()
        nav.go(.thread("t1"))
        nav.go(.thread("t2"))
        nav.go(.board)
        nav.go(.thread("t3"))

        let changed = nav.closeThreads(["t1"])
        #expect(!changed)
        #expect(nav.route == .thread("t3"))
        #expect(nav.back == [.newThread(projectID: nil), .thread("t2"), .board])
    }

    @Test func splitPaneDismissalHandlesSecondaryPrimaryAndBoth() {
        // Closing secondary split pane closes only the split pane.
        var nav = WindowNavigation<TestRoute>(route: .thread("t1"), splitThreadID: "t2")
        let changedSecondary = nav.closeThreads(["t2"])
        #expect(changedSecondary)
        #expect(nav.route == .thread("t1"))
        #expect(nav.splitThreadID == nil)

        // Closing primary pane promotes secondary split pane to primary.
        var navPromote = WindowNavigation<TestRoute>(route: .thread("t1"), splitThreadID: "t2")
        let changedPrimary = navPromote.closeThreads(["t1"])
        #expect(changedPrimary)
        #expect(navPromote.route == .thread("t2"))
        #expect(navPromote.splitThreadID == nil)

        // Closing both resets to default conversation route.
        var navBoth = WindowNavigation<TestRoute>(route: .thread("t1"), splitThreadID: "t2")
        let changedBoth = navBoth.closeThreads(["t1", "t2"])
        #expect(changedBoth)
        #expect(navBoth.route == .newThread(projectID: nil))
        #expect(navBoth.splitThreadID == nil)
    }

    @Test func showConversationsFallsBackToDefaultAfterClosedThread() {
        var nav = WindowNavigation<TestRoute>()
        nav.go(.thread("t1"))
        nav.go(.board)
        let changedClose = nav.closeThreads(["t1"])
        #expect(!changedClose)
        #expect(nav.route == .board)

        let changedShow = nav.showConversations()
        #expect(changedShow)
        #expect(nav.route == .newThread(projectID: nil))
    }

    @Test func closeProjectDismissesProjectThreadsAndNewThreadRoutes() {
        var nav = WindowNavigation<TestRoute>()
        nav.go(.newThread(projectID: "p1"))
        nav.go(.thread("t1"))
        nav.go(.board)
        nav.go(.newThread(projectID: "p1"))

        let changed = nav.closeProject("p1", threadIDs: ["t1"])
        #expect(changed)
        #expect(nav.route == .newThread(projectID: nil))
        #expect(nav.back == [.newThread(projectID: nil), .board])

        // Active thread belonging to project is closed too.
        var navThread = WindowNavigation<TestRoute>()
        navThread.go(.newThread(projectID: "p1"))
        navThread.go(.thread("t1"))
        let changedThread = navThread.closeProject("p1", threadIDs: ["t1"])
        #expect(changedThread)
        #expect(navThread.route == .newThread(projectID: nil))
        #expect(navThread.back.isEmpty)
    }

    @Test func shellDeactivatedThreadsDetectsOnlyActiveToInactiveDeltas() {
        var before = ShellModel()
        let snapshot = VPShellUpdate.with {
            $0.snapshot = .with {
                $0.threads = [threadSummary("t1", lifecycle: .active)]
            }
        }
        before.apply(snapshot, seq: 1)

        // Initial snapshot never triggers deactivation.
        #expect(ThreadDismissal.deactivatedThreads(from: ShellModel(), applying: snapshot, to: before).isEmpty)

        // Active -> inactive delta detects t1; done thread already absent from before.threads (e.g. pin toggle) is ignored.
        let delta = VPShellUpdate.with {
            $0.delta = .with {
                $0.inactiveThreadIds = ["t1", "done-thread"]
            }
        }
        var after = before
        after.apply(delta, seq: 2)
        #expect(ThreadDismissal.deactivatedThreads(from: before, applying: delta, to: after) == ["t1"])
    }

    @Test func threadUpdateDidDeactivateRespectsSnapshotsAndTransitions() {
        let doneSnapshot = VPThreadUpdate.with {
            $0.snapshot = .with {
                $0.thread = threadSummary("done-1", lifecycle: .done)
            }
        }
        // Opening a .done thread from the Board sends a snapshot -> must NOT dismiss.
        #expect(!ThreadDismissal.didDeactivate(previousLifecycle: nil, update: doneSnapshot, currentLifecycle: .done))

        // Pin toggle on an already-.done thread keeps lifecycle == .done -> must NOT dismiss.
        let pinDelta = VPThreadUpdate.with {
            $0.delta = .with {
                $0.thread = threadSummary("done-1", lifecycle: .done)
            }
        }
        #expect(!ThreadDismissal.didDeactivate(previousLifecycle: .done, update: pinDelta, currentLifecycle: .done))

        // Active -> archived / done / later triggers dismissal.
        for target in [VPThreadLifecycle.archived, .done, .later] {
            let delta = VPThreadUpdate.with {
                $0.delta = .with {
                    $0.thread = threadSummary("t1", lifecycle: target)
                }
            }
            #expect(ThreadDismissal.didDeactivate(previousLifecycle: .active, update: delta, currentLifecycle: target))
        }

        // Done -> archived or later also triggers dismissal.
        for target in [VPThreadLifecycle.archived, .later] {
            let delta = VPThreadUpdate.with {
                $0.delta = .with {
                    $0.thread = threadSummary("done-1", lifecycle: target)
                }
            }
            #expect(ThreadDismissal.didDeactivate(previousLifecycle: .done, update: delta, currentLifecycle: target))
        }
    }
}

@Suite struct ThreadRightPanesTests {
    @Test func unseenAndNilThreadsDefaultToClosed() {
        let panes = ThreadRightPanes()
        #expect(panes.state(for: nil) == .closed)
        #expect(panes.pane(for: nil) == nil)
        #expect(!panes.isExpanded(for: nil))
        #expect(panes.state(for: "t1") == .closed)
        #expect(panes.pane(for: "t1") == nil)
        #expect(!panes.isExpanded(for: "t1"))
    }

    @Test func openingPaneIsScopedPerThreadAndPreservedAcrossSwitches() {
        var panes = ThreadRightPanes()
        panes.setPane(.tools, for: "t1")
        panes.toggleExpanded(for: "t1")

        #expect(panes.pane(for: "t1") == .tools)
        #expect(panes.isExpanded(for: "t1"))

        // Switching to a new/untouched thread shows closed.
        #expect(panes.pane(for: "t2") == nil)
        #expect(!panes.isExpanded(for: "t2"))

        // Opening overview on t2 does not disturb t1.
        panes.setPane(.overview, for: "t2")
        #expect(panes.pane(for: "t2") == .overview)
        #expect(!panes.isExpanded(for: "t2"))
        #expect(panes.pane(for: "t1") == .tools)
        #expect(panes.isExpanded(for: "t1"))
    }

    @Test func closingOneThreadDoesNotAffectOthers() {
        var panes = ThreadRightPanes()
        panes.setPane(.tools, for: "t1")
        panes.setPane(.tools, for: "t2")

        panes.setPane(nil, for: "t1")
        #expect(panes.pane(for: "t1") == nil)
        #expect(panes.pane(for: "t2") == .tools)
    }

    @Test func switchingFromExpandedToolsToOverviewOrNilResetsExpandedWhileReassertingToolsPreservesIt() {
        var panes = ThreadRightPanes()
        panes.setPane(.tools, for: "t1")
        panes.toggleExpanded(for: "t1")
        #expect(panes.isExpanded(for: "t1"))

        // Setting .tools again preserves expansion.
        panes.setPane(.tools, for: "t1")
        #expect(panes.pane(for: "t1") == .tools)
        #expect(panes.isExpanded(for: "t1"))

        // Switching to .overview resets expansion.
        panes.setPane(.overview, for: "t1")
        #expect(panes.pane(for: "t1") == .overview)
        #expect(!panes.isExpanded(for: "t1"))

        // Re-expanding and then closing with nil resets expansion.
        panes.setPane(.tools, for: "t1")
        panes.toggleExpanded(for: "t1")
        #expect(panes.isExpanded(for: "t1"))
        panes.setPane(nil, for: "t1")
        #expect(panes.pane(for: "t1") == nil)
        #expect(!panes.isExpanded(for: "t1"))
        panes.setPane(.tools, for: "t1")
        #expect(!panes.isExpanded(for: "t1"))
    }

    @Test func togglePaneTogglesAndSwitchesBetweenDestinationsPerThread() {
        var panes = ThreadRightPanes()
        panes.togglePane(.tools, for: "t1")
        #expect(panes.pane(for: "t1") == .tools)
        #expect(panes.pane(for: "t2") == nil)

        panes.togglePane(.overview, for: "t1")
        #expect(panes.pane(for: "t1") == .overview)

        panes.togglePane(.overview, for: "t1")
        #expect(panes.pane(for: "t1") == nil)
    }

    @Test func toggleExpandedRequiresToolsAndCollapseKeepsToolsOpen() {
        var panes = ThreadRightPanes()
        // Closed -> no-op
        panes.toggleExpanded(for: "t1")
        #expect(!panes.isExpanded(for: "t1"))
        #expect(panes.pane(for: "t1") == nil)

        // Overview -> no-op
        panes.setPane(.overview, for: "t1")
        panes.toggleExpanded(for: "t1")
        #expect(!panes.isExpanded(for: "t1"))
        #expect(panes.pane(for: "t1") == .overview)

        // Tools -> toggles, collapse keeps .tools open
        panes.setPane(.tools, for: "t1")
        panes.toggleExpanded(for: "t1")
        #expect(panes.isExpanded(for: "t1"))
        panes.collapseInspector(for: "t1")
        #expect(panes.pane(for: "t1") == .tools)
        #expect(!panes.isExpanded(for: "t1"))
    }

    @Test func discardClearsRemovedThreads() {
        var panes = ThreadRightPanes()
        panes.setPane(.tools, for: "t1")
        panes.toggleExpanded(for: "t1")
        panes.setPane(.overview, for: "t2")

        panes.discard(["t1"])
        #expect(panes.state(for: "t1") == .closed)
        #expect(panes.pane(for: "t2") == .overview)
    }

    @Test func lruCapEvictsLeastRecentlyUsedThread() {
        var panes = ThreadRightPanes(maxEntries: 2)
        panes.setPane(.tools, for: "t1")
        panes.setPane(.overview, for: "t2")
        // Touch t1 so t2 becomes the least recently used.
        panes.toggleExpanded(for: "t1")
        // Adding t3 should evict t2 while keeping t1 and t3.
        panes.setPane(.tools, for: "t3")

        #expect(panes.pane(for: "t2") == nil)
        #expect(panes.pane(for: "t1") == .tools)
        #expect(panes.isExpanded(for: "t1"))
        #expect(panes.pane(for: "t3") == .tools)
    }

    @Test func browserPresentationTrackerDeduplicatesResetsOnRestartAndFallbacks() {
        var tracker = BrowserPresentationTracker()
        let empty = VPBrowserSpace()
        #expect(tracker.decide(for: "t1", space: nil, hostStartedAtMs: 100) == .none)
        #expect(tracker.decide(for: "t1", space: empty, hostStartedAtMs: 100) == .none)

        let openWithEmptyPages = VPBrowserSpace.with {
            $0.threadID = "t1"
            $0.presentRequested = true
            $0.presentSeq = 1
            $0.presentSurfaceID = "srf_missing"
        }
        // Empty pages must not pop open an empty sidebar, yet seq 1 is consumed.
        #expect(tracker.decide(for: "t1", space: openWithEmptyPages, hostStartedAtMs: 100) == .none)
        #expect(tracker.decide(for: "t1", space: openWithEmptyPages, hostStartedAtMs: 100) == .none)

        // Next seq with a valid page presents and falls back to the last open page when presentSurfaceID is absent.
        let openWithPages = VPBrowserSpace.with {
            $0.threadID = "t1"
            $0.presentRequested = true
            $0.presentSeq = 2
            $0.presentSurfaceID = "srf_missing"
            $0.pages = [.with { $0.surfaceID = "srf_1" }, .with { $0.surfaceID = "srf_2" }]
        }
        #expect(tracker.decide(for: "t1", space: openWithPages, hostStartedAtMs: 100) == .present(surfaceID: "srf_2", pageIDs: ["srf_1", "srf_2"]))
        // Duplicate or out-of-order seq on same host is ignored.
        #expect(tracker.decide(for: "t1", space: openWithPages, hostStartedAtMs: 100) == .none)
        var stale = openWithPages
        stale.presentSeq = 1
        #expect(tracker.decide(for: "t1", space: stale, hostStartedAtMs: 100) == .none)

        // Exact match on presentSurfaceID is preserved.
        let exact = VPBrowserSpace.with {
            $0.threadID = "t1"
            $0.presentRequested = true
            $0.presentSeq = 3
            $0.presentSurfaceID = "srf_1"
            $0.pages = [.with { $0.surfaceID = "srf_1" }, .with { $0.surfaceID = "srf_2" }]
        }
        #expect(tracker.decide(for: "t1", space: exact, hostStartedAtMs: 100) == .present(surfaceID: "srf_1", pageIDs: ["srf_1", "srf_2"]))

        // Hide emits .hideIfShowingBrowser.
        let hidden = VPBrowserSpace.with {
            $0.threadID = "t1"
            $0.presentRequested = false
            $0.presentSeq = 4
        }
        #expect(tracker.decide(for: "t1", space: hidden, hostStartedAtMs: 100) == .hideIfShowingBrowser)

        // Host restart resets monotonicity for lower seq numbers.
        #expect(tracker.decide(for: "t1", space: openWithPages, hostStartedAtMs: 200) == .present(surfaceID: "srf_2", pageIDs: ["srf_1", "srf_2"]))

        // Discard clears per-thread tracking.
        tracker.discard(["t1"])
        #expect(tracker.decide(for: "t1", space: openWithPages, hostStartedAtMs: 200) == .present(surfaceID: "srf_2", pageIDs: ["srf_1", "srf_2"]))
    }
}
