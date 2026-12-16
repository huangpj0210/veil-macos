import AppKit
import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@MainActor
@Suite struct TimelineRowStackTests {
    init() {
        // Match VeilMacApp before AppKit caches the style for the first scroll view.
        VeilScrollbars.install()
        _ = NSApplication.shared
    }

    private func timeline(finished: Bool, earlierTurns: Int = 0) -> TimelinePresentation {
        let turn = VPTurn.with {
            $0.id = "turn"
            $0.status = finished ? .completed : .running
        }
        func item(_ id: String, _ kind: VPItemKind, in turnID: String = "turn") -> VPItem {
            VPItem.with {
                $0.id = id
                $0.kind = kind
                $0.turnID = turnID
                $0.status = .completed
                $0.text = id
            }
        }
        var turns = [turn.id: turn]
        var items: [VPItem] = []
        for i in 0..<earlierTurns {
            let id = "earlier-\(i)"
            turns[id] = .with { $0.id = id; $0.status = .completed }
            items.append(item(id, .userMessage, in: id))
            items.append(item("\(id)-tool", .command, in: id))
            items.append(item("\(id)-answer", .assistantMessage, in: id))
        }
        items.append(item("prompt", .userMessage))
        for i in 0..<16 {
            items.append(item("progress-\(i)", .assistantMessage))
            items.append(item("tool-\(i)", .command))
        }
        items.append(item("reply", .assistantMessage))
        if finished { items.append(item("trailing", .command)) }
        return TimelinePresentation(items, turns: turns, activeTurnID: finished ? nil : turn.id)
    }

    @Test func foldedResultsIncludeOnlyActivityInTurnOrder() throws {
        let view = timeline(finished: true, earlierTurns: 2)
        let fold = try #require(view.turnFoldsByAnchor.values.first { $0.turnID == "turn" })
        let rows = try #require(view.foldedActivityRows[fold.anchorRowID])
        #expect(rows.allSatisfy { $0.isActivity && fold.hiddenRowIDs.contains($0.id) })
        let commands = rows.flatMap { row -> [String] in
            guard case let .activity(group) = row.unobservedValue else { return [] }
            return group.items.map(\.id)
        }
        #expect(commands == (0..<16).map { "tool-\($0)" } + ["trailing"])
        #expect(timeline(finished: false).foldedActivityRows.isEmpty)
    }

    // A layout can report the right document height while leaving the entire
    // history blank. Check that the first prompt really has a mounted view.
    private struct PromptMarker: NSViewRepresentable {
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            view.identifier = .init("first-prompt")
            return view
        }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    private func conversation(_ timeline: TimelinePresentation, expanded: Bool, replyHeight: CGFloat) -> some View {
        let turns: Set<String> = expanded ? ["turn"] : []
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                TimelineRowStack(timeline, expandedTurns: turns, spacing: 18) { row in
                    if timeline.turnFoldsByAnchor[row.id] != nil {
                        Color.clear.frame(height: 26)
                    }
                    if !timeline.isRowHidden(row.id, expandedTurns: turns) {
                        Color.clear.frame(height: row.id == "reply" ? replyHeight : 34)
                            .background { if row.id == "earlier-0" { PromptMarker() } }
                            .id(row.id)
                    }
                }
                Color.clear.frame(height: 145).id("bottom")
            }
        }
    }

    private func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = findScrollView(child) { return scroll }
        }
        return nil
    }

    private func firstPromptVisible(in root: NSView) -> Bool {
        func visible(_ view: NSView) -> Bool {
            if view.identifier?.rawValue == "first-prompt" {
                return view.convert(view.bounds, to: root).intersects(root.bounds)
            }
            return view.subviews.contains { visible($0) }
        }
        return visible(root)
    }

    private func settle(at location: SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready(), sourceLocation: location)
    }

    @Test func foldingAtBottomRestoresPreviousTurnsInTheSameViewport() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let live = timeline(finished: false, earlierTurns: 2)
        let host = NSHostingView(rootView: conversation(live, expanded: false, replyHeight: 120))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        try await settle { document.frame.height > 2 * scroll.contentSize.height && firstPromptVisible(in: host) }
        document.scroll(NSPoint(x: 0, y: document.frame.height))
        try await settle { scroll.documentVisibleRect.minY > 0 && !firstPromptVisible(in: host) }

        let finished = timeline(finished: true, earlierTurns: 2)
        window.setContentSize(NSSize(width: 960, height: 900))
        host.rootView = conversation(finished, expanded: false, replyHeight: 64)
        // Three prompts, three folds and replies, the dock, and nine gaps.
        let expected: CGFloat = 3 * (34 + 26) + 2 * 34 + 64 + 145 + 9 * 18
        try await settle { document.frame.height == expected && firstPromptVisible(in: host) }
    }

    @Test func foldingWhileReadingAndResizingKeepsBothEndsReachable() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: conversation(timeline(finished: false), expanded: false, replyHeight: 900))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(findScrollView(host))
        let document = try #require(scroll.documentView)
        let readingOffset: CGFloat = 432
        try await settle { document.frame.height > readingOffset + scroll.contentSize.height }
        document.scroll(NSPoint(x: 0, y: readingOffset))
        try await settle { scroll.documentVisibleRect.minY == readingOffset }

        let finished = timeline(finished: true)
        window.setContentSize(NSSize(width: 760, height: 600))
        host.rootView = conversation(finished, expanded: false, replyHeight: 1400)
        // Prompt, fold, full reply, dock clearance, and three row gaps.
        let expected: CGFloat = 34 + 26 + 1400 + 145 + 3 * 18
        try await settle { document.frame.height == expected }
        document.scroll(NSPoint(x: 0, y: 0))
        try await settle { scroll.documentVisibleRect.minY == 0 }
        document.scroll(NSPoint(x: 0, y: expected))
        try await settle { scroll.documentVisibleRect.maxY == expected }
        host.rootView = conversation(finished, expanded: true, replyHeight: 1400)
        try await settle { document.frame.height > expected }
        host.rootView = conversation(finished, expanded: false, replyHeight: 1400)
        try await settle { document.frame.height == expected }
    }
}
