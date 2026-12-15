import Foundation
import Testing
@testable import VeilClientRuntime

@Suite struct InspectorTabsTests {
    @Test func startsOnSingleNewTabWithoutAddButton() {
        let deck = InspectorTabDeck()
        #expect(deck.tabs.count == 1)
        #expect(deck.activeTab?.isNewTab == true)
        #expect(deck.showsAddTabButton == false)
    }

    @Test func openToolReplacesNewTabInPlaceWithSameIDAndReusesExistingToolTab() {
        var deck = InspectorTabDeck()
        guard let initialID = deck.activeTab?.id else {
            Issue.record("Expected initial new tab")
            return
        }

        deck.openTool(.changes, replacingTabID: initialID)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == initialID)
        #expect(deck.tabs[0].content == .tool(.changes))
        #expect(deck.activeTab?.id == initialID)
        #expect(deck.showsAddTabButton == true)

        deck.openNewTab()
        #expect(deck.tabs.count == 2)
        #expect(deck.activeTab?.isNewTab == true)
        #expect(deck.focusNewTabSearchCount == 1)
        let newTabID = deck.activeTabID

        // Selecting an already-open tool focuses it and removes the redundant new tab.
        deck.openTool(.changes, replacingTabID: newTabID)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == initialID)
        #expect(deck.tabs[0].content == .tool(.changes))
        #expect(deck.activeTab?.id == initialID)
    }

    @Test func openNewTabReusesExistingNewTabAndBumpsFocus() {
        var deck = InspectorTabDeck()
        deck.openTool(.files, replacingTabID: deck.activeTabID, fileQuery: "MainView")
        #expect(deck.pendingFileQuery == "MainView")

        deck.openNewTab()
        let firstNewID = deck.activeTabID
        #expect(deck.tabs.count == 2)
        #expect(deck.focusNewTabSearchCount == 1)

        deck.openTool(.subagents)
        #expect(deck.tabs.count == 3)
        #expect(deck.activeTab?.content == .tool(.subagents))

        deck.openNewTab()
        #expect(deck.tabs.count == 3)
        #expect(deck.activeTabID == firstNewID)
        #expect(deck.focusNewTabSearchCount == 2)
    }

    @Test func replaceTabWithBrowserSurfacePreservesPositionAndID() {
        var deck = InspectorTabDeck()
        deck.openTool(.changes, replacingTabID: deck.activeTabID)
        deck.openNewTab()
        let newTabID = deck.activeTabID
        deck.openTool(.subagents)
        deck.openNewTab()

        deck.replaceTab(newTabID, withBrowserSurface: "surf_1")
        #expect(deck.tabs.map(\.content) == [.tool(.changes), .browser(surfaceID: "surf_1"), .tool(.subagents)])
        #expect(deck.activeTab?.id == newTabID)
        #expect(deck.activeTab?.content == .browser(surfaceID: "surf_1"))
    }

    @Test func beginAndCompleteBrowserOpenReplacesNewTabInPlaceWithoutPollDuplicates() {
        var deck = InspectorTabDeck()
        deck.syncBrowserPages(surfaceIDs: [], pendingOpenSurfaces: [], closingSurfaces: [])
        let tabID = deck.activeTabID

        #expect(deck.beginBrowserOpen(inTabID: tabID, url: "https://example.com") == true)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == tabID)
        #expect(deck.tabs[0].content == .browserOpening(url: "https://example.com", incognito: false))
        #expect(deck.tabs[0].isOpeningIncognito == false)
        #expect(deck.activeTabID == tabID)

        // Concurrent poll while open is in flight defers appending surf_1 as a second tab.
        deck.syncBrowserPages(surfaceIDs: ["surf_1"], pendingOpenSurfaces: [], closingSurfaces: [], deferNewSurfaces: true)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].content == .browserOpening(url: "https://example.com", incognito: false))

        #expect(deck.completeBrowserOpen(inTabID: tabID, surfaceID: "surf_1") == true)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == tabID)
        #expect(deck.tabs[0].content == .browser(surfaceID: "surf_1"))
        #expect(deck.activeTabID == tabID)
    }

    @Test func closingBrowserOpeningTabMidFlightDoesNotCreateZombieTab() {
        var deck = InspectorTabDeck()
        let tabID = deck.activeTabID
        #expect(deck.beginBrowserOpen(inTabID: tabID, url: "https://example.com") == true)

        let closeResult = deck.closeTab(tabID)
        #expect(closeResult.shouldHideSidebar == false)
        #expect(closeResult.closedSurfaceID == nil)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].isNewTab)
        #expect(deck.tabs[0].id != tabID)

        // Completing the canceled open must report false and leave no zombie browser tab.
        #expect(deck.completeBrowserOpen(inTabID: tabID, surfaceID: "surf_canceled") == false)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].isNewTab)
    }

    @Test func revertBrowserOpenRestoresNewTabWithSameID() {
        var deck = InspectorTabDeck()
        let tabID = deck.activeTabID
        #expect(deck.beginBrowserOpen(inTabID: tabID, url: "https://example.com") == true)
        deck.revertBrowserOpen(inTabID: tabID)

        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == tabID)
        #expect(deck.tabs[0].isNewTab == true)
        #expect(deck.activeTabID == tabID)
    }

    @Test func beginBrowserOpenTracksIncognitoFlag() {
        var deck = InspectorTabDeck()
        let tabID = deck.activeTabID
        #expect(deck.beginBrowserOpen(inTabID: tabID, url: "about:blank", incognito: true) == true)
        #expect(deck.tabs[0].content == .browserOpening(url: "about:blank", incognito: true))
        #expect(deck.tabs[0].isOpeningIncognito == true)
        #expect(deck.completeBrowserOpen(inTabID: tabID, surfaceID: "surf_incog") == true)
        #expect(deck.tabs[0].content == .browser(surfaceID: "surf_incog"))
        #expect(deck.tabs[0].isOpeningIncognito == false)
    }

    @Test func closeTabBehavior() {
        var deck = InspectorTabDeck()
        let soleClose = deck.closeTab(deck.activeTabID)
        #expect(soleClose.shouldHideSidebar == true)
        #expect(soleClose.closedSurfaceID == nil)
        #expect(deck.tabs.count == 1)
        #expect(deck.activeTab?.isNewTab == true)

        deck.replaceTab(deck.activeTabID, withBrowserSurface: "surf_a")
        deck.openTool(.files)
        #expect(deck.tabs.map(\.content) == [.browser(surfaceID: "surf_a"), .tool(.files)])

        guard let browserTab = deck.tabs.first(where: { $0.surfaceID == "surf_a" }),
              let filesTab = deck.tabs.first(where: { $0.tool == .files }) else {
            Issue.record("Expected browser and files tabs")
            return
        }

        let closeBrowser = deck.closeTab(browserTab.id)
        #expect(closeBrowser.shouldHideSidebar == false)
        #expect(closeBrowser.closedSurfaceID == "surf_a")
        #expect(deck.tabs.map(\.content) == [.tool(.files)])
        #expect(deck.activeTab?.id == filesTab.id)

        let closeLast = deck.closeTab(filesTab.id)
        #expect(closeLast.shouldHideSidebar == false)
        #expect(closeLast.closedSurfaceID == nil)
        #expect(deck.tabs.count == 1)
        #expect(deck.activeTab?.isNewTab == true)
    }

    @Test func syncBrowserPagesPreservesInitialNewTabAndReplacesActiveNewTabOnLaterAgentPages() {
        var deck = InspectorTabDeck()
        let initialNewTabID = deck.activeTabID

        // First sync appends existing surfaces without stealing focus from New Tab.
        deck.syncBrowserPages(surfaceIDs: ["surf_1"], pendingOpenSurfaces: [], closingSurfaces: [])
        #expect(deck.activeTabID == initialNewTabID)
        #expect(deck.tabs.contains { $0.content == .browser(surfaceID: "surf_1") })

        // Subsequent sync picks up a newly created surface (e.g. agent opened a page)
        // and replaces the active New Tab in place preserving its tab ID.
        deck.syncBrowserPages(surfaceIDs: ["surf_1", "surf_2"], pendingOpenSurfaces: [], closingSurfaces: [])
        #expect(deck.activeTabID == initialNewTabID)
        #expect(deck.activeTab?.content == .browser(surfaceID: "surf_2"))
        #expect(deck.tabs.filter(\.isNewTab).isEmpty)

        // Pending open surface stays even if an in-flight poll didn't list it yet;
        // closing surface is not resurrected by an in-flight poll.
        deck.openNewTab()
        let newTabID = deck.activeTabID
        deck.replaceTab(newTabID, withBrowserSurface: "surf_3")
        deck.syncBrowserPages(surfaceIDs: ["surf_1", "surf_2"], pendingOpenSurfaces: ["surf_3"], closingSurfaces: ["surf_2"])
        #expect(deck.tabs.contains { $0.content == .browser(surfaceID: "surf_3") })
        #expect(!deck.tabs.contains { $0.content == .browser(surfaceID: "surf_2") })
    }

    @Test func requestBrowserFocusSelectsRequestedSurfaceAndRemovesActiveNewTab() {
        var deck = InspectorTabDeck()
        let initialID = deck.activeTabID
        deck.syncBrowserPages(surfaceIDs: [], pendingOpenSurfaces: [], closingSurfaces: [])
        deck.requestBrowserFocus(surfaceID: "surf_agent", replacingTabID: initialID)
        #expect(deck.pendingBrowserFocus == true)

        deck.syncBrowserPages(surfaceIDs: ["surf_agent"], pendingOpenSurfaces: [], closingSurfaces: [])
        #expect(deck.activeTab?.content == .browser(surfaceID: "surf_agent"))
        #expect(deck.activeTabID == initialID)
        #expect(deck.pendingBrowserFocus == false)
        #expect(deck.tabs.map(\.content) == [.browser(surfaceID: "surf_agent")])

        // Opening a New Tab and then focusing an existing browser surface removes the New Tab.
        deck.openNewTab()
        let tempNewID = deck.activeTabID
        #expect(deck.tabs.count == 2)
        deck.requestBrowserFocus(surfaceID: "surf_agent", replacingTabID: tempNewID)
        #expect(deck.tabs.count == 1)
        #expect(deck.activeTab?.content == .browser(surfaceID: "surf_agent"))
    }

    @Test func urlParserDistinguishesUrlsFromFilenamesAndQueries() {
        #expect(InspectorURLParser.normalize("https://example.com") == "https://example.com")
        #expect(InspectorURLParser.normalize("http://localhost:5173/app") == "http://localhost:5173/app")
        #expect(InspectorURLParser.normalize("about:blank") == "about:blank")
        #expect(InspectorURLParser.normalize("localhost:3000") == "http://localhost:3000")
        #expect(InspectorURLParser.normalize("127.0.0.1:8080/api") == "http://127.0.0.1:8080/api")
        #expect(InspectorURLParser.normalize("example.com") == "https://example.com")
        #expect(InspectorURLParser.normalize("github.com/org/repo") == "https://github.com/org/repo")
        #expect(InspectorURLParser.normalize("devbox:3000") == "http://devbox:3000")

        #expect(InspectorURLParser.normalize("") == nil)
        #expect(InspectorURLParser.normalize("   ") == nil)
        #expect(InspectorURLParser.normalize("https://") == nil)
        #expect(InspectorURLParser.normalize("search query") == nil)
        #expect(InspectorURLParser.normalize("MainView.swift") == nil)
        #expect(InspectorURLParser.normalize("package.json") == nil)
        #expect(InspectorURLParser.normalize("README.md") == nil)
        #expect(InspectorURLParser.normalize("Localizable.xcstrings") == nil)
    }

    @Test func beginAndCompleteTerminalOpenReplacesNewTabInPlaceAndSupportsMultipleTabs() {
        var deck = InspectorTabDeck()
        let firstID = deck.activeTabID

        #expect(deck.beginTerminalOpen(inTabID: firstID) == true)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == firstID)
        #expect(deck.tabs[0].content == .terminalOpening)
        #expect(deck.activeTabID == firstID)

        // Concurrent sync while open is in flight defers appending trm_1 as a duplicate.
        deck.syncTerminals(terminalIDs: ["trm_1"], pendingOpenTerminals: [], closingTerminals: [], deferNewTerminals: true)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].content == .terminalOpening)

        #expect(deck.completeTerminalOpen(inTabID: firstID, terminalID: "trm_1") == true)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == firstID)
        #expect(deck.tabs[0].content == .terminal(terminalID: "trm_1"))
        #expect(deck.activeTabID == firstID)

        // Opening another New Tab and launching Terminal creates a second independent terminal tab.
        deck.openNewTab()
        let secondID = deck.activeTabID
        #expect(deck.beginTerminalOpen(inTabID: secondID) == true)
        #expect(deck.completeTerminalOpen(inTabID: secondID, terminalID: "trm_2") == true)
        #expect(deck.tabs.map(\.content) == [.terminal(terminalID: "trm_1"), .terminal(terminalID: "trm_2")])
        #expect(deck.activeTabID == secondID)

        let closeFirst = deck.closeTab(firstID)
        #expect(closeFirst.closedTerminalID == "trm_1")
        #expect(closeFirst.closedSurfaceID == nil)
        #expect(closeFirst.shouldHideSidebar == false)
        #expect(deck.tabs.map(\.content) == [.terminal(terminalID: "trm_2")])
    }

    @Test func closingTerminalOpeningTabMidFlightPreventsZombieAndRevertRestoresNewTab() {
        var deck = InspectorTabDeck()
        let tabID = deck.activeTabID
        #expect(deck.beginTerminalOpen(inTabID: tabID) == true)

        let closeResult = deck.closeTab(tabID)
        #expect(closeResult.shouldHideSidebar == false)
        #expect(closeResult.closedTerminalID == nil)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].isNewTab)
        #expect(deck.tabs[0].id != tabID)

        #expect(deck.completeTerminalOpen(inTabID: tabID, terminalID: "trm_canceled") == false)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].isNewTab)

        let retryID = deck.activeTabID
        #expect(deck.beginTerminalOpen(inTabID: retryID) == true)
        deck.revertTerminalOpen(inTabID: retryID)
        #expect(deck.tabs.count == 1)
        #expect(deck.tabs[0].id == retryID)
        #expect(deck.tabs[0].isNewTab)
    }

    @Test func requestTerminalFocusAndSyncTerminalsAdoptHostSessionsAndReplaceOnRestart() {
        var deck = InspectorTabDeck()
        let initialID = deck.activeTabID

        // First sync with an existing host terminal appends it without stealing focus from New Tab.
        deck.syncTerminals(terminalIDs: ["trm_host"], pendingOpenTerminals: [], closingTerminals: [])
        #expect(deck.activeTabID == initialID)
        #expect(deck.tabs.map(\.content) == [.newTab, .terminal(terminalID: "trm_host")])

        // Requesting terminal focus switches to existing terminal and removes redundant New Tab.
        deck.requestTerminalFocus(replacingTabID: initialID)
        #expect(deck.pendingTerminalFocus == false)
        #expect(deck.tabs.map(\.content) == [.terminal(terminalID: "trm_host")])
        let hostTabID = deck.activeTabID

        // Restart replaces the terminal in place preserving tab ID and order.
        deck.openTool(.files)
        #expect(deck.replaceTerminal(inTabID: hostTabID, with: "trm_restarted") == true)
        #expect(deck.tabs.map(\.content) == [.terminal(terminalID: "trm_restarted"), .tool(.files)])
        #expect(deck.tabs[0].id == hostTabID)
        #expect(deck.activeTabID == hostTabID)

        // Requesting terminal focus when none exist sets pendingTerminalFocus, resolved on next sync.
        _ = deck.closeTab(hostTabID)
        deck.openNewTab()
        let freshNewID = deck.activeTabID
        deck.requestTerminalFocus(replacingTabID: freshNewID)
        #expect(deck.pendingTerminalFocus == true)
        deck.syncTerminals(terminalIDs: ["trm_adopted"], pendingOpenTerminals: [], closingTerminals: [])
        #expect(deck.pendingTerminalFocus == false)
        #expect(deck.activeTabID == freshNewID)
        #expect(deck.activeTab?.content == .terminal(terminalID: "trm_adopted"))
    }
}
