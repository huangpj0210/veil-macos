import Testing
import VeilClientRuntime
import VeilProtocol

@Suite struct TimelinePreviewIndexTests {
    @Test func appendsTruncatedPreviewIDsAfterExistingPrefix() {
        var ids = ["latest", "second-latest"]
        let older = [
            item("user", 1, .userMessage),
            item("full-user", 2, .userMessage, truncated: false),
            item("assistant", 3, .assistantMessage),
            item("full-assistant", 4, .assistantMessage, truncated: false),
            item("reasoning", 5, .reasoning),
            item("full-reasoning", 6, .reasoning, truncated: false),
            item("search", 7, .webSearch),
            item("full-search", 8, .webSearch, truncated: false),
        ]

        TimelinePreviewIndex.appendOlder(older, to: &ids)

        #expect(ids == ["latest", "second-latest", "search", "reasoning", "assistant", "user"])
    }

    @Test(arguments: [
        VPItemKind.unspecified, .command, .fileChange, .toolCall, .plan,
        .notice, .error, .agentSwitch, .UNRECOGNIZED(999),
    ])
    func excludesTruncatedItemsOfOtherKinds(_ kind: VPItemKind) {
        var ids: [String] = []
        let older = [item("excluded", 1, kind), item("included", 2, .userMessage)]

        TimelinePreviewIndex.appendOlder(older, to: &ids)

        #expect(ids == ["included"])
    }

    @Test func emptyPageLeavesExistingIDsInOrder() {
        var ids = ["latest", "second-latest"]

        TimelinePreviewIndex.appendOlder([], to: &ids)

        #expect(ids == ["latest", "second-latest"])
    }

    @Test func appendingPagesMatchesIndexingTheFullTimeline() {
        let oldest = [
            item("old-search", 1, .webSearch),
            item("old-user", 2, .userMessage),
            item("old-command", 3, .command),
        ]
        let middle = [
            item("mid-user", 4, .userMessage),
            item("mid-full", 5, .assistantMessage, truncated: false),
            item("mid-reasoning", 6, .reasoning),
        ]
        let newest = [
            item("new-assistant", 7, .assistantMessage),
            item("new-search", 8, .webSearch),
        ]
        var pagedIDs = ["new-search", "new-assistant"]

        TimelinePreviewIndex.appendOlder(middle, to: &pagedIDs)
        #expect(pagedIDs == ["new-search", "new-assistant", "mid-reasoning", "mid-user"])

        TimelinePreviewIndex.appendOlder(oldest, to: &pagedIDs)
        #expect(pagedIDs == ["new-search", "new-assistant", "mid-reasoning", "mid-user", "old-user", "old-search"])

        var fullIDs: [String] = []
        TimelinePreviewIndex.appendOlder(oldest + middle + newest, to: &fullIDs)
        #expect(pagedIDs == fullIDs)
    }

    @Test func overlappingPageCannotRestoreAPreviewAfterFullTextArrives() {
        var model = ThreadModel()
        var ids: [String] = []
        let newest = item("reply", 3, .assistantMessage)
        let middle = item("query", 2, .userMessage)
        let oldest = item("reason", 1, .reasoning)
        model.prepend(.with { $0.items = [newest] })
        TimelinePreviewIndex.update(&ids, model: model, prepending: nil)
        #expect(ids == ["reply"])
        let prefix = model.prepend(.with { $0.items = [middle] })
        TimelinePreviewIndex.update(&ids, model: model, prepending: prefix)
        #expect(ids == ["reply", "query"])
        model.setFullText("full", for: "query")
        ids.removeAll { $0 == "query" }
        let overlap = model.prepend(.with { $0.items = [oldest, middle] })
        #expect(overlap == nil)
        TimelinePreviewIndex.update(&ids, model: model, prepending: overlap)
        #expect(ids == ["reply", "reason"])
        #expect(model.completeText(for: "query") == "full")
    }

    private func item(_ id: String, _ ordinal: UInt64, _ kind: VPItemKind, truncated: Bool = true) -> VPItem {
        .with {
            $0.id = id
            $0.ordinal = ordinal
            $0.kind = kind
            $0.text = "item text"
            $0.textTruncated = truncated
        }
    }
}
