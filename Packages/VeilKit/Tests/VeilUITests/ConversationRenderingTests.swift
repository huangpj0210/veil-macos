import Foundation
import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct ConversationRenderingTests {
    @Test @MainActor func onlyCompletedEditsContributeChangedPathsAndLineCounts() throws {
        var proposal = VPItem.with {
            $0.id = "patch"; $0.turnID = "t"; $0.kind = .fileChange; $0.status = .inProgress
            $0.fileChanges = [.with { $0.kind = .add; $0.path = "proposed.txt"; $0.additions = 1 }]
        }
        let timeline = TimelinePresentation([proposal], activeTurnID: "t")
        let pending = ActivityGroup(items: [proposal])
        #expect(!proposal.isAppliedFileChange)
        #expect(pending.editedPaths.isEmpty)
        #expect(ActivityGroupView.liveHeadline(for: pending).contains("proposed.txt"))

        // Codex's cancel decision leaves the proposed patch on an interrupted item.
        proposal.status = .interrupted
        let delta = VPThreadDelta.with { $0.items = [proposal] }
        let rows = try #require(timeline.patchRows(delta, items: [proposal.id: proposal]))
        guard case let .activity(stopped) = rows.first?.value else {
            Issue.record("Expected the stopped edit to remain inspectable")
            return
        }
        #expect(stopped.editedPaths.isEmpty)
        #expect(stopped.detailItems == [proposal])
        #expect(ActivityGroupView.summary(stopped).lowercased() == VeilLabels.string("activity.edits_incomplete \(1)").lowercased())

        var applied = proposal
        applied.id = "applied"
        applied.status = .completed
        applied.fileChanges[0].path = "saved.txt"
        #expect(applied.isAppliedFileChange)
        for status: VPItemStatus in [.failed, .declined, .interrupted] {
            proposal.status = status
            #expect(!proposal.isAppliedFileChange)
            let group = ActivityGroup(items: [applied, proposal])
            #expect(group.detailItems.filter(\.isAppliedFileChange).flatMap(\.fileChanges).map(\.additions) == [1])
            #expect(group.editedPaths == ["saved.txt"])
            #expect(group.declinedCount == (status == .declined ? 1 : 0))
            #expect(group.incompleteEditCount == (status == .declined ? 0 : 1))
        }
    }

    @Test @MainActor func activityAndBodyUpdatesAgreeWithFreshLayout() throws {
        var items = [VPItemKind.userMessage, .command, .fileChange, .toolCall, .command].enumerated().map { index, kind in
            VPItem.with {
                $0.id = String(index); $0.turnID = "t"; $0.ordinal = UInt64(index + 1); $0.kind = kind
                $0.status = index == 0 ? .completed : .inProgress
                $0.textTruncated = index == 0
            }
        }
        let presentation = TimelinePresentation(items, activeTurnID: "t")
        let original = presentation.rows
        for index in items.indices {
            items[index].status = index == 4 ? .failed : .completed
            items[index].text = "full \(index)"
            items[index].textTruncated = false
            let delta = VPThreadDelta.with { $0.items = [items[index]] }
            let patch = presentation.patchRows(delta, items: [items[index].id: items[index]])
            #expect(patch?.count == 1)
            let expected = TimelinePresentation(items, activeTurnID: "t")
            #expect(presentation.rows.map(\.value) == expected.rows.map(\.value))
            #expect(presentation.runningTurns == expected.runningTurns)
            #expect(presentation.liveTrailingActivityRowID == expected.liveTrailingActivityRowID)
            #expect(presentation.settledWorkCount == expected.settledWorkCount)
            #expect(presentation.fileItems == expected.fileItems)
            #expect(presentation.sources == expected.sources)
            #expect(presentation.userMessages == expected.userMessages)
            #expect(presentation.rows[1] === original[1])
        }
        var turn = VPTurn.with { $0.id = "t"; $0.status = .running }
        let originalTurn = turn
        turn.usage.inputTokens = 200
        #expect(TimelinePresentation.sameLayout(originalTurn, turn))
        turn.status = .completed
        #expect(!TimelinePresentation.sameLayout(originalTurn, turn))
    }

    @Test @MainActor func earlierSearchFindsANewMatchAndIgnoresStaleQueries() async {
        let find = TimelineFindController()
        let items = (0..<175).map { i in
            VPItem.with {
                $0.id = String(i); $0.kind = .assistantMessage
                $0.text = i % 11 == 0 ? "needle" : "other"
            }
        }
        let current = TimelinePresentation(Array(items.suffix(12)))
        find.open(presentation: current, workspaceRoot: nil)
        find.setQuery("needle", presentation: current, workspaceRoot: nil)
        let known = Set(find.matches)
        find.applyRebuiltPresentation(TimelinePresentation(items, reusing: current), workspaceRoot: nil)
        let selected = await find.selectNewMatch(excluding: known, query: "needle")
        #expect(selected == "154")
        #expect(find.matches[find.currentIndex] == "154")
        find.close()
        #expect(await find.selectNewMatch(excluding: [], query: "needle") == nil)
    }

    @Test @MainActor func backgroundMarkdownMatchesSynchronousRendering() async {
        let source = String(repeating: "开头 **bold** [link](https://example.test) \u{60}App.swift:39\u{60} ", count: 60)
        let paragraph = await MarkdownRenderWorker.shared.inline(source, size: 14, fileLinks: true)
        #expect(paragraph == InlineText.attributed(source, size: 14, enableFileLinks: true))
        for tail in ["", "\n\n## Next\n\nx", "\n\n## Next\n\nxyz"] {
            let text = source + tail
            let blocks = await MarkdownRenderWorker.shared.blocks(text)
            #expect(blocks == MarkdownParser.blocks(text))
        }
    }

    @Test func terminalFramesKeepAllBytesAndFlushAtTheEnd() async throws {
        let input = AsyncStream<CommandOutputChunk>.makeStream()
        input.continuation.yield(.init(data: Data("discard".utf8)))
        input.continuation.yield(.init(data: Data(), reset: true))
        for byte in "进度 1\r进度 2\nfinished".utf8 {
            input.continuation.yield(.init(data: Data([byte])))
        }
        input.continuation.yield(.init(data: Data(), done: true, truncated: true))
        input.continuation.finish()
        var last: CommandOutputRenderer.Frame?
        for await frame in CommandOutputRenderer.frames(input.stream) { last = frame }
        #expect(last?.done == true && last?.truncated == true)
        #expect(last?.text == "进度 2\nfinished")
    }
}
