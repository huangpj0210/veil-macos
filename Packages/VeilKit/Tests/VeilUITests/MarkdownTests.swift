import Observation
import os
import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct MarkdownParserTests {
    @Test func paragraphsHeadingsAndRules() {
        let blocks = MarkdownParser.blocks("# Title\n\nFirst line\nsecond line\n\n---\nAfter ## not a heading")
        #expect(blocks == [.heading(level: 1, text: "Title"), .paragraph("First line\nsecond line"), .rule, .paragraph("After ## not a heading")])
    }

    @Test func fencedCodeKeepsContentAndLanguage() {
        let blocks = MarkdownParser.blocks("Run:\n\n```bash\nsudo tailscale up\n  tailscale ip -4\n```\nDone")
        #expect(blocks == [.paragraph("Run:"), .code(language: "bash", code: "sudo tailscale up\n  tailscale ip -4"), .paragraph("Done")])
    }

    @Test func unterminatedFenceRunsToTheEndWhileStreaming() {
        #expect(MarkdownParser.blocks("```json\n{\"a\": 1,") == [.code(language: "json", code: "{\"a\": 1,")])
    }

    @Test func fenceInsideAListItemIsDedented() {
        let blocks = MarkdownParser.blocks("1. Copy this:\n   ```\n   make test\n   ```\n2. Then push")
        #expect(blocks == [
            .list([MarkdownListItem(marker: "1.", text: "Copy this:", depth: 0)]),
            .code(language: nil, code: "make test"),
            .list([MarkdownListItem(marker: "2.", text: "Then push", depth: 0)]),
        ])
    }

    @Test func listsKeepNumbersNestingContinuationsAndTasks() {
        let blocks = MarkdownParser.blocks("3. three\n   still three\n4. four\n  - nested\n- [x] done\n* [ ] open")
        #expect(blocks == [.list([
            MarkdownListItem(marker: "3.", text: "three\nstill three", depth: 0),
            MarkdownListItem(marker: "4.", text: "four", depth: 0),
            MarkdownListItem(marker: "-", text: "nested", depth: 1),
            MarkdownListItem(marker: "-", text: "done", depth: 0, checked: true),
            MarkdownListItem(marker: "-", text: "open", depth: 0, checked: false),
        ])])
    }

    @Test func blankLineEndsAListUnlessItContinues() {
        #expect(MarkdownParser.blocks("- a\n\n- b\n\nafter") == [
            .list([MarkdownListItem(marker: "-", text: "a", depth: 0), MarkdownListItem(marker: "-", text: "b", depth: 0)]),
            .paragraph("after"),
        ])
    }

    @Test func emphasisIsNotAListMarker() {
        #expect(MarkdownParser.blocks("**Bold** start\n*italic* too") == [.paragraph("**Bold** start\n*italic* too")])
    }

    @Test func quotesNestBlocks() {
        #expect(MarkdownParser.blocks("> note\n> - item") == [.quote([.paragraph("note"), .list([MarkdownListItem(marker: "-", text: "item", depth: 0)])])])
    }

    @Test func deeplyNestedQuotesCapRecursion() {
        let deep = String(repeating: "> ", count: 500) + "leaf"
        let blocks = MarkdownParser.blocks(deep)
        #expect(!blocks.isEmpty)
    }

    @Test func pipeTables() {
        let blocks = MarkdownParser.blocks("| Mode | Access |\n| --- | :---: |\n| Full | all |\n| Default \\| safe |")
        #expect(blocks == [.table(header: ["Mode", "Access"], rows: [["Full", "all"], ["Default | safe", ""]])])
    }

    @Test func languageNames() {
        #expect(CodeLanguage.displayName("bash") == "Bash")
        #expect(CodeLanguage.displayName("JSON") == "JSON")
        #expect(CodeLanguage.displayName("elixir") == "elixir")
        #expect(CodeLanguage.displayName(nil) == nil)
    }

    @Test func highlightingKeepsTheTextIntact() {
        let code = "let x = \"a # b\" // note\nlet y = 42"
        #expect(String(CodeHighlighter.highlight(code, language: "swift").characters) == code)
        #expect(String(CodeHighlighter.highlight("+a\n-b\n c", language: "diff").characters) == "+a\n-b\n c")
    }
}

@Suite struct TimelineLayoutTests {
    private func item(_ id: String, _ kind: VPItemKind, turn: String = "t1", status: VPItemStatus = .completed,
                      files: [String] = [], exit: Int32? = nil) -> VPItem {
        .with {
            $0.id = id
            $0.turnID = turn
            $0.kind = kind
            $0.status = status
            $0.fileChanges = files.map { path in .with { $0.path = path } }
            if let exit { $0.command = .with { $0.exitCode = exit } }
        }
    }

    @Test @MainActor func chatKeepsBackgroundCommandAcrossReplies() {
        var first = item("first", .command, status: .inProgress)
        first.ordinal = 1
        var reply = item("reply", .assistantMessage)
        reply.ordinal = 2
        reply.text = "Update"
        var last = item("last", .command, status: .inProgress)
        last.ordinal = 3
        let view = TimelinePresentation([first, reply, last], activeTurnID: "t1", chat: .init())
        #expect(view.chatActivity(in: "t1")?.status == .runningCommands(2))
        #expect(view.chatActivity(in: "t2") == nil)
        last.status = .completed
        #expect(view.patch(.with { $0.items = [last] }, items: [last.id: last]))
        #expect(view.chatActivity(in: "t1")?.rowID == first.id)
        #expect(view.chatActivity(in: "t1")?.status == .runningCommands(1))
        first.status = .completed
        #expect(view.patch(.with { $0.items = [first] }, items: [first.id: first]))
        #expect(view.chatActivity(in: "t1") == nil)
    }

    @Test @MainActor func streamingPatchesOnlyExistingRowsAndRejectsStructuralChanges() {
        var message = item("message", .assistantMessage, turn: "t2", status: .inProgress)
        message.text = "ans"
        let thought = item("thought", .reasoning, turn: "t1", status: .inProgress)
        var child = item("agent", .toolCall, turn: "t1", status: .inProgress)
        child.toolCall.subagent.driver = "kiro"
        let history = [item("user", .userMessage, turn: "t1"), thought, child, item("u2", .userMessage, turn: "t2"), message]
        let view = TimelinePresentation(history)
        let rows = view.rows
        #expect(rows.map(\.id) == ["user", "thought", "u2", "message"])
        #expect(view.runningTurns == ["t1"] && view.streamingReplyTurns == ["t2"] && view.sources.isEmpty)
        var current = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        current["message"]?.text = "answer"
        current["thought"]?.text = "step"
        let delta = VPThreadDelta.with {
            $0.appends = [.with { $0.itemID = "message" }, .with { $0.itemID = "thought" }]
        }
        #expect(view.patch(delta, items: current))
        #expect(view.rows[0] === rows[0] && view.rows[1] === rows[1] && view.rows[3] === rows[3])
        #expect(view.rows.map(\.value) == TimelineLayout.rows(["user", "thought", "u2", "message"].compactMap { current[$0] }))
        current["thought"]?.status = .completed
        #expect(!view.patch(delta, items: current))
        #expect(!view.patch(.with { $0.items = [item("new", .assistantMessage)] }, items: current))

        var emptyReply = item("empty", .assistantMessage, turn: "t3", status: .inProgress)
        let emptyView = TimelinePresentation([emptyReply])
        #expect(emptyView.streamingReplyTurns.isEmpty)
        emptyReply.text = "first"
        #expect(!emptyView.patch(.with { $0.appends = [.with { $0.itemID = "empty" }] }, items: ["empty": emptyReply]))
    }

    @Test func activityBetweenMessagesFoldsPerTurn() {
        let rows = TimelineLayout.rows([
            item("u1", .userMessage), item("r1", .reasoning), item("c1", .command, exit: 0), item("f1", .fileChange, files: ["a", "b"]),
            item("f2", .fileChange, files: ["a"]), item("m1", .assistantMessage), item("c2", .command, exit: 1),
            item("u2", .userMessage, turn: "t2"), item("c3", .command, turn: "t2", status: .inProgress),
        ])
        #expect(rows.map(\.id) == ["u1", "r1", "m1", "c2", "u2", "c3"])
        guard case let .activity(first) = rows[1], case let .activity(second) = rows[3], case let .activity(third) = rows[5] else {
            Issue.record("expected activity rows")
            return
        }
        #expect(first.items.map(\.id) == ["r1", "c1", "f1", "f2"])
        #expect(first.commandCount == 1)
        #expect(first.editedPaths == ["a", "b"])
        #expect(!first.hasFailure)
        #expect(second.hasFailure)
        #expect(third.isInProgress)
        #expect(third.current?.id == "c3")
    }

    @Test @MainActor func webToolsWithoutQueriesDoNotProduceEmptyRowsOrInflateSearchCounts() {
        let first = item("w1", .webSearch)
        var second = item("w2", .webSearch)
        second.text = " \n\t"
        var search = item("w3", .webSearch)
        search.text = " 深圳天气 今天 2026年12月9日 \n"

        let group = ActivityGroup(items: [first, second, search])
        #expect(group.id == "w1")
        #expect(group.webActionCount == 3)
        #expect(group.searchCount == 1)
        #expect(group.detailItems.map(\.id) == ["w3"])
        #expect(group.detailItems.first?.webSearchDetail == "深圳天气 今天 2026年12月9日")
        #expect(group.hasDetails)
        #expect(!ActivityGroup(items: [first, second]).hasDetails)
        #expect(ActivityGroupView.summary(group).lowercased() == VeilLabels.string("activity.web \(3)"))
        #expect(ActivityGroupView.summary(ActivityGroup(items: [search])).lowercased() == VeilLabels.string("activity.searches \(1)"))
    }

    @Test @MainActor func webToolsKeepLiveAndUnsuccessfulStepsVisible() {
        var live = item("live", .webSearch, status: .inProgress)
        let failed = item("fail", .webSearch, status: .failed)
        let command = item("command", .command)
        let group = ActivityGroup(items: [item("hidden", .webSearch), live, failed, command])
        #expect(group.detailItems.map(\.id) == ["live", "fail", "command"])
        #expect(ActivityGroupView.running(live) == VeilLabels.string("activity.running.web"))
        live.text = "天气"
        #expect(ActivityGroupView.running(live).contains("天气"))

        let reasoning = item("r-live", .reasoning, status: .inProgress)
        #expect(ActivityGroupView.running(reasoning) == VeilLabels.string("activity.running.reasoning"))

        let settledGroup = ActivityGroup(items: [item("done-cmd", .command)])
        let processingLabel = VeilLabels.string("activity.running.processing")
        #expect(processingLabel != "activity.running.processing")
        #expect(processingLabel != VeilLabels.string("activity.running.reasoning"))
        #expect(ActivityGroupView.liveHeadline(for: settledGroup) == processingLabel)
    }

    @Test func activityDoesNotJoinAcrossTurns() {
        let rows = TimelineLayout.rows([item("c1", .command), item("c2", .command, turn: "t2")])
        #expect(rows.count == 2)
    }

    @Test func plansAreOmittedByDefaultWithoutSplittingActivity() {
        let items = [item("c1", .command), item("p1", .plan), item("c2", .command), item("n1", .notice)]
        let defaultRows = TimelineLayout.rows(items)
        #expect(defaultRows.map(\.id) == ["c1", "n1"])
        if case let .activity(group) = defaultRows.first {
            #expect(group.items.map(\.id) == ["c1", "c2"])
        } else {
            Issue.record("expected merged activity group")
        }

        let crossTurn = TimelineLayout.rows([
            item("c1", .command, turn: "t1"),
            item("p1", .plan, turn: "t2"),
            item("c2", .command, turn: "t2"),
        ])
        #expect(crossTurn.map(\.id) == ["c1", "c2"])

        let explicitRows = TimelineLayout.rows(items, includePlans: true)
        #expect(explicitRows.map(\.id) == ["c1", "p1", "c2", "n1"])
    }

    @Test @MainActor func supersededReasoningIsSettledAndEmptyReasoningIsFiltered() {
        var thought = item("r1", .reasoning, status: .inProgress)
        thought.text = "thinking"
        let command = item("c1", .command, status: .inProgress)
        let view = TimelinePresentation([thought, command])
        guard case let .activity(group) = view.rows.first?.value else {
            Issue.record("expected activity group")
            return
        }
        #expect(group.items.first?.status == .completed)
        #expect(group.current?.id == "c1")

        var silentThought = item("r2", .reasoning, status: .inProgress)
        silentThought.text = "steps"
        let reply = item("m1", .assistantMessage, status: .inProgress)
        let replyView = TimelinePresentation([silentThought, reply])
        #expect(replyView.runningTurns.isEmpty)

        var emptyCompleted = item("r3", .reasoning, status: .completed)
        emptyCompleted.text = "  \n\t "
        #expect(TimelineLayout.rows([emptyCompleted]).isEmpty)

        let mixed = ActivityGroup(items: [emptyCompleted, item("c2", .command)])
        #expect(mixed.detailItems.map(\.id) == ["c2"])
        #expect(mixed.omittedWebCount == 0)

        var textThought = item("r4", .reasoning, status: .completed)
        textThought.text = "reason"
        #expect(ActivityGroup(items: [textThought]).summaryIcon == "brain")
        #expect(ActivityGroup(items: [item("w1", .webSearch)]).summaryIcon == "globe")
        #expect(ActivityGroup(items: [textThought, item("c3", .command)]).summaryIcon == "hammer")

        var compaction = item("n1", .notice, status: .inProgress)
        compaction.notice = .with { $0.code = "compaction" }
        let compactView = TimelinePresentation([compaction])
        #expect(compactView.runningTurns == ["t1"])
    }

    @Test func thoughtPreviewExtractsLatestBoldHeadingAndSentences() {
        #expect(ThoughtPreview.liveLine("  \n\t ") == nil)
        #expect(ThoughtPreview.liveLine("**Checking build**\n\nI will inspect `foo.swift`.") == "Checking build")
        #expect(ThoughtPreview.liveLine("**First section**\nDetails\n\n**Second section**\nMore details") == "Second section")
        #expect(ThoughtPreview.liveLine("See [Markdown](https://example.com) first. Then check other files.") == "See Markdown first.")
        #expect(ThoughtPreview.liveLine("- 检查测试文件。然后再修改配置") == "检查测试文件。")
        #expect(ThoughtPreview.liveLine("**Streaming heading without close") == "Streaming heading without close")
    }

    @Test @MainActor func turnFoldsCollapseCompletedWorkAndTrackActiveAnchors() {
        func turn(_ id: String, ordinal: UInt32, status: VPTurnStatus, start: Int64 = 1000, end: Int64 = 4000) -> VPTurn {
            .with {
                $0.id = id
                $0.ordinal = ordinal
                $0.status = status
                $0.startedAtMs = start
                $0.completedAtMs = end
            }
        }
        func msg(_ id: String, _ kind: VPItemKind, turn: String, status: VPItemStatus = .completed, text: String = "") -> VPItem {
            var entry = item(id, kind, turn: turn, status: status)
            entry.text = text
            return entry
        }

        // Completed turn with reasoning, command, commentary, final reply
        let t1 = turn("t1", ordinal: 1, status: .completed, start: 1_000, end: 6_000)
        // Simple Q&A turn -> no fold
        let t2 = turn("t2", ordinal: 2, status: .completed)
        // Older interrupted turn -> folded with stopped label
        let t3 = turn("t3", ordinal: 3, status: .interrupted, start: 2_000, end: 5_000)
        // Completed turn with failed activity -> ordinary tool failure folds into turn fold; top-level error stays visible
        let t4 = turn("t4", ordinal: 4, status: .completed)
        let t4Err = turn("t4e", ordinal: 5, status: .completed)
        // Active turn with completed trailing activity (no failure) -> liveTrailingActivityRowID set
        let t5 = turn("t5", ordinal: 6, status: .running, start: 10_000, end: 0)

        var errItem = item("e4", .error, turn: "t4e", status: .failed)
        errItem.error = .with { $0.code = "provider.failed" }

        let items = [
            msg("u1", .userMessage, turn: "t1", text: "go"),
            msg("r1", .reasoning, turn: "t1", text: "step"),
            item("c1", .command, turn: "t1", exit: 0),
            msg("m1a", .assistantMessage, turn: "t1", text: "Working on it..."),
            msg("m1b", .assistantMessage, turn: "t1", text: "Done."),
            msg("u2", .userMessage, turn: "t2", text: "hi"),
            msg("m2", .assistantMessage, turn: "t2", text: "hello"),
            msg("u3", .userMessage, turn: "t3", text: "stop me"),
            msg("r3", .reasoning, turn: "t3", text: "thinking"),
            msg("m3", .assistantMessage, turn: "t3", text: "partial"),
            msg("u4", .userMessage, turn: "t4", text: "fail"),
            item("c4", .command, turn: "t4", exit: 1),
            msg("m4", .assistantMessage, turn: "t4", text: "failed"),
            msg("u4e", .userMessage, turn: "t4e", text: "err"),
            item("c4e", .command, turn: "t4e", exit: 0),
            errItem,
            msg("u5", .userMessage, turn: "t5", text: "run"),
            item("c5", .command, turn: "t5", status: .completed, exit: 0),
        ]
        let turns = ["t1": t1, "t2": t2, "t3": t3, "t4": t4, "t4e": t4Err, "t5": t5]
        let view = TimelinePresentation(items, turns: turns, activeTurnID: "t5")

        let fold1 = view.turnFoldsByAnchor["r1"]
        #expect(fold1 != nil)
        #expect(fold1?.hiddenRowIDs == ["r1", "m1a"])
        #expect(fold1?.interrupted == false)
        #expect(view.isRowHidden("r1", expandedTurns: []))
        #expect(view.isRowHidden("m1a", expandedTurns: []))
        #expect(!view.isRowHidden("m1b", expandedTurns: []))
        #expect(!view.isRowHidden("r1", expandedTurns: ["t1"]))

        #expect(view.turnFoldsByAnchor["m2"] == nil)
        #expect(view.turnFoldsByAnchor["r3"]?.interrupted == true)
        #expect(view.turnFoldsByAnchor["c4"] != nil)
        #expect(view.isRowHidden("c4", expandedTurns: []))
        #expect(!view.isRowHidden("e4", expandedTurns: []))
        #expect(view.isRowHidden("c4e", expandedTurns: []))

        #expect(view.workingAnchorRowID == "c5")
        #expect(view.liveTrailingActivityRowID == "c5")

        // Latest interrupted turn stays unfolded
        let latestInterrupted = TimelinePresentation(
            [msg("u3", .userMessage, turn: "t3"), msg("r3", .reasoning, turn: "t3", text: "thinking")],
            turns: ["t3": t3],
            activeTurnID: nil
        )
        #expect(latestInterrupted.turnFoldsByAnchor.isEmpty)

        // Active compaction turn hides in-progress notice row and marks activeCompactionTurns
        var compact = item("nc", .notice, turn: "t6", status: .inProgress)
        compact.notice = .with { $0.code = "compaction" }
        let t6 = turn("t6", ordinal: 6, status: .running)
        let compactView = TimelinePresentation([compact], turns: ["t6": t6], activeTurnID: "t6")
        #expect(compactView.activeCompactionTurns == ["t6"])
        #expect(compactView.isRowHidden("nc", expandedTurns: []))

        // Delta carrying turns forces rebuild
        #expect(!view.patch(.with { $0.turns = [t5] }, items: [:]))
    }

    @Test func sameTurnAgentSwitchReordersBeforePrecedingUserMessageOnlyWithinTurn() {
        var u1 = item("u1", .userMessage, turn: "t1")
        u1.ordinal = 1
        var m1 = item("m1", .assistantMessage, turn: "t1")
        m1.ordinal = 2
        var u2 = item("u2", .userMessage, turn: "t2")
        u2.ordinal = 3
        var sync2 = item("s2", .agentSwitch, turn: "t2")
        sync2.ordinal = 4
        var m2 = item("m2", .assistantMessage, turn: "t2")
        m2.ordinal = 5
        var crossTurnSwitch = item("s3", .agentSwitch, turn: "t3")
        crossTurnSwitch.ordinal = 6

        let rows = TimelineLayout.rows([u1, m1, u2, sync2, m2, crossTurnSwitch])
        #expect(rows.map(\.id) == ["u1", "m1", "s2", "u2", "m2", "s3"])

        // An agentSwitch from a different turn must never jump ahead of the previous turn's userMessage.
        let crossRows = TimelineLayout.rows([u1, crossTurnSwitch])
        #expect(crossRows.map(\.id) == ["u1", "s3"])
    }

    @Test @MainActor func latestPlanTracksNewestNonEmptyPlanItem() {
        let empty = TimelinePresentation([item("p0", .plan, turn: "t1")])
        #expect(empty.latestPlan == nil)

        var first = item("p1", .plan, turn: "t1")
        first.plan = .with {
            $0.steps = [.with { $0.text = "First step"; $0.status = .completed }]
        }
        var second = item("p2", .plan, turn: "t2")
        second.plan = .with {
            $0.explanation = "Updated plan"
            $0.steps = [.with { $0.text = "Second step"; $0.status = .inProgress }]
        }
        let presentation = TimelinePresentation([first, item("m1", .assistantMessage, turn: "t2"), second])
        #expect(presentation.latestPlan?.id == "p2")
        #expect(!presentation.rows.contains {
            if case .plan = $0.value { true } else { false }
        })

        let clearedByEmpty = TimelinePresentation([first, item("p3", .plan, turn: "t2")])
        #expect(clearedByEmpty.latestPlan == nil)
    }

    @Test func interruptedQueuedUserMessagesAreHiddenFromTimeline() {
        let kept = item("u1", .userMessage, turn: "t1", status: .completed)
        let cancelled = item("u2", .userMessage, turn: "t2", status: .interrupted)
        let reply = item("a1", .assistantMessage, turn: "t1", status: .completed)
        let rows = TimelineLayout.rows([kept, reply, cancelled])
        #expect(rows.map(\.id) == ["u1", "a1"])
    }

    @Test @MainActor func settledWorkCountTracksCompletedEditsCommandsAndToolCalls() {
        func entry(_ id: String, _ kind: VPItemKind, _ status: VPItemStatus, subagent: Bool = false) -> VPItem {
            .with {
                $0.id = id
                $0.kind = kind
                $0.status = status
                $0.turnID = "t1"
                if subagent {
                    $0.toolCall = .with {
                        $0.tool = "spawn"
                        $0.subagent = .with {
                            $0.driver = "codex"
                            $0.name = "helper"
                        }
                    }
                }
            }
        }
        let items = [
            entry("u1", .userMessage, .completed),
            entry("r1", .reasoning, .completed),
            entry("a1", .assistantMessage, .completed),
            entry("f1", .fileChange, .completed),
            entry("f2", .fileChange, .inProgress),
            entry("c1", .command, .completed),
            entry("c2", .command, .failed),
            entry("c3", .command, .inProgress),
            entry("t1", .toolCall, .completed),
            entry("t2", .toolCall, .inProgress),
            entry("sub", .toolCall, .completed, subagent: true),
        ]
        let view = TimelinePresentation(items)
        #expect(view.settledWorkCount == 4)
    }

    @Test @MainActor func reusingPreviousPresentationPreservesUnchangedRowIdentitiesAndIsolatesMetadataObservation() {
        var u1 = item("u1", .userMessage, turn: "t1")
        u1.ordinal = 1
        var r1 = item("r1", .reasoning, turn: "t1")
        r1.ordinal = 2
        r1.text = "initial thought"
        var a1 = item("a1", .assistantMessage, turn: "t1")
        a1.ordinal = 3
        a1.text = "first turn reply"

        var u2 = item("u2", .userMessage, turn: "t2")
        u2.ordinal = 4
        var thought2 = item("r2", .reasoning, turn: "t2", status: .inProgress)
        thought2.ordinal = 5
        thought2.text = "streaming"

        let initial = TimelinePresentation([u1, r1, a1, u2, thought2], activeTurnID: "t2")
        #expect(initial.rows.count == 5)

        // Reading @ObservationIgnored metadata must NOT subscribe parent containers to row.value streaming mutations.
        let parentInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            for row in initial.rows {
                _ = row.turnID
                _ = row.isUserMessage
                _ = row.isActivity
                _ = row.messageOrdinal
                _ = row.tracksTurnActive
            }
        } onChange: {
            parentInvalidated.withLock { $0 = true }
        }

        var updatedThought2 = thought2
        updatedThought2.text = "streaming more tokens"
        let itemsMap = [
            "u1": u1, "r1": r1, "a1": a1, "u2": u2, "r2": updatedThought2,
        ]
        let patched = initial.patch(.with { $0.appends = [.with { $0.itemID = "r2" }] }, items: itemsMap)
        #expect(patched)
        #expect(!parentInvalidated.withLock { $0 })

        // Structural change in t2 (new tool call + assistant message) must preserve Row identity (===) of t1 and u2.
        let cmd2 = item("c2", .command, turn: "t2", status: .inProgress)
        var a2 = item("a2", .assistantMessage, turn: "t2", status: .inProgress)
        a2.ordinal = 7
        a2.text = "working"
        let rebuilt = TimelinePresentation(
            [u1, r1, a1, u2, updatedThought2, cmd2, a2],
            activeTurnID: "t2",
            reusing: initial
        )
        #expect(rebuilt.rows.count == 6)
        #expect(rebuilt.rows[0] === initial.rows[0])
        #expect(rebuilt.rows[1] === initial.rows[1])
        #expect(rebuilt.rows[2] === initial.rows[2])
        #expect(rebuilt.rows[3] === initial.rows[3])
        #expect(rebuilt.rows[4] === initial.rows[4])
        #expect(rebuilt.rows[0].isUserMessage && rebuilt.rows[0].messageOrdinal == 1)
        #expect(rebuilt.rows[1].isActivity && rebuilt.rows[1].tracksTurnActive)
        #expect(!rebuilt.rows[2].isUserMessage && rebuilt.rows[2].messageOrdinal == 3)
    }

    @Test @MainActor func environmentActionsWithStableIdentityCompareEqualAndInlineCacheAvoidsThrashing() {
        let token = "thread-viewport"
        let fileA = MarkdownFileLinkAction(id: token) { _ in }
        let fileB = MarkdownFileLinkAction(id: token) { _ in }
        let fileOther = MarkdownFileLinkAction { _ in }
        #expect(fileA == fileB)
        #expect(fileA != fileOther)

        let webA = MarkdownWebLinkAction(id: token) { _ in false }
        let webB = MarkdownWebLinkAction(id: token) { _ in true }
        #expect(webA == webB)

        let voidA = TimelineVoidAction(id: token) {}
        let voidB = TimelineVoidAction(id: token) {}
        #expect(voidA == voidB)

        // Plain text fast path and inline Markdown syntax parity.
        let plain = InlineText.attributed("纯文本段落，没有任何内联标记语法 12345", size: 14, enableFileLinks: true)
        #expect(String(plain.characters) == "纯文本段落，没有任何内联标记语法 12345")
        let styled = InlineText.attributed("Check `ConversationView.swift:42` and **bold** &amp; escaped \\*star", size: 14, enableFileLinks: true)
        #expect(String(styled.characters).contains("ConversationView.swift:42"))
        #expect(String(styled.characters).contains("&"))

        // Rendering > 1,500 distinct inline spans must not thrash the 8,192-entry inline cache.
        for index in 0..<1500 {
            _ = InlineText.attributed("Item **#\(index)** with `code_\(index)`", size: 14, enableFileLinks: false)
        }
        let cachedFirst = InlineText.attributed("Item **#0** with `code_0`", size: 14, enableFileLinks: false)
        #expect(String(cachedFirst.characters) == "Item #0 with code_0")
    }

    @Test @MainActor func incrementalBlockCacheMatchesFullParseAcrossStreamingPrefixes() {
        let document = """
        # Summary

        Intro paragraph with **bold** text.\r\n\r\nSetext Heading\r\n===\r\n\r\n- first item\r\n\r\n- second item
          continued line\r\n  ```swift\r\n  let x = 1\r\n  ```\r\n\r\n| Col1 | Col2 |\r\n| --- | --- |\r\n| a | b |\r\n\r\n> quote line
        > - quoted item

        ```json
        {"key": "streaming
        """
        let filler = String(repeating: "\n\nAnother paragraph of output with `inline.swift` references.\n", count: 8)
        let full = filler + "\n\n" + document
        var prefix = ""
        var step = 0
        for scalar in full.unicodeScalars {
            prefix.unicodeScalars.append(scalar)
            step += 1
            if step % 3 == 0 || step == full.unicodeScalars.count {
                #expect(
                    MarkdownRenderingCache.shared.blocks(for: prefix) == MarkdownParser.blocks(prefix),
                    "mismatch at scalar \(step)"
                )
            }
        }
        // Interleave a second streaming document to ensure multi-stream LRU does not corrupt state.
        let other = String(repeating: "Other paragraph block.\n\n", count: 30) + "Tail"
        #expect(MarkdownRenderingCache.shared.blocks(for: other) == MarkdownParser.blocks(other))
        #expect(MarkdownRenderingCache.shared.blocks(for: full + "\"}") == MarkdownParser.blocks(full + "\"}"))
    }

    @Test @MainActor func timelineFindControllerUpdatesIncrementallyWithoutObservingUnchangedRows() async throws {
        var initialItems: [VPItem] = (0..<20).map { index in
            var entry = item("m\(index)", .assistantMessage, turn: "t1", status: index == 5 ? .inProgress : .completed)
            entry.ordinal = UInt64(index + 10)
            entry.text = (index == 2 || index == 10) ? "Contains needle here" : "Ordinary line \(index)"
            return entry
        }
        let presentation = TimelinePresentation(initialItems, activeTurnID: "t1")
        let row0 = presentation.rows[0]
        let unchangedObserved = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = row0.value
            for row in presentation.rows {
                _ = row.version
                _ = row.unobservedValue
            }
        } onChange: {
            unchangedObserved.withLock { $0 = true }
        }

        let find = TimelineFindController()
        find.open(presentation: presentation, workspaceRoot: nil)
        find.setQuery("needle", presentation: presentation, workspaceRoot: nil)
        #expect(find.matches == ["m2", "m10"])
        #expect(find.step(1) == "m10")
        #expect(find.currentIndex == 1)

        // Streaming update to row m5 updates matches without touching row0's observation.
        initialItems[5].text = "Now includes NEEDLE"
        let itemsMap = Dictionary(uniqueKeysWithValues: initialItems.map { ($0.id, $0) })
        let patchedRows = try #require(presentation.patchRows(.with { $0.appends = [.with { $0.itemID = "m5" }] }, items: itemsMap))
        find.applyPatchedRows(patchedRows, workspaceRoot: nil)
        #expect(find.matches == ["m2", "m5", "m10"])
        #expect(find.matches[find.currentIndex] == "m10")
        #expect(!unchangedObserved.withLock { $0 })

        // Prepending earlier items keeps currentIndex anchored on m10.
        var old0 = item("old0", .assistantMessage, turn: "t0")
        old0.ordinal = 1
        old0.text = "Older ordinary text"
        var old1 = item("old1", .assistantMessage, turn: "t0")
        old1.ordinal = 2
        old1.text = "Older needle text"
        let rebuilt = TimelinePresentation([old0, old1] + initialItems, activeTurnID: "t1", reusing: presentation)
        find.applyRebuiltPresentation(rebuilt, workspaceRoot: nil)
        #expect(find.matches == ["old1", "m2", "m5", "m10"])
        #expect(find.matches[find.currentIndex] == "m10")

        // Large thread (> 128 rows) uses background scan and still applies pending streaming rows.
        var largeItems: [VPItem] = (0..<160).map { index in
            var entry = item("big-\(index)", .assistantMessage, turn: "t2", status: index == 159 ? .inProgress : .completed)
            entry.ordinal = UInt64(index + 1)
            entry.text = index == 10 ? "target alpha" : "plain row \(index)"
            return entry
        }
        let largePresentation = TimelinePresentation(largeItems, activeTurnID: "t2")
        find.setQuery("target", presentation: largePresentation, workspaceRoot: nil)
        largeItems[159].text = "target omega"
        let largeMap = Dictionary(uniqueKeysWithValues: largeItems.map { ($0.id, $0) })
        let dirty = try #require(largePresentation.patchRows(.with { $0.appends = [.with { $0.itemID = "big-159" }] }, items: largeMap))
        find.applyPatchedRows(dirty, workspaceRoot: nil)

        let deadline = ContinuousClock.now + .seconds(3)
        while find.matches != ["big-10", "big-159"], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(find.matches == ["big-10", "big-159"])
    }
}
