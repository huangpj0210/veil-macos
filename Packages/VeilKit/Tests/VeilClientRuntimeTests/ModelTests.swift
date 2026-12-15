import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct ThreadModelTests {
    @Test func subagentHistoryKeepsLoadedPagesAndReplacesTheStreamingTail() {
        func page(_ ids: [UInt64], _ more: Bool, _ text: String) -> VPItemBodyResponse {
            .with {
                $0.moreSteps = more
                $0.steps = ids.map { id in .with { $0.ordinal = id; $0.text = text } }
                $0.task = "review"
                $0.text = "result"
            }
        }
        var history = SubagentHistory()
        history.apply(page([3, 4], true, "a"))
        history.apply(page([1, 2], false, "b"), before: 3)
        history.apply(page([4, 5], true, "c"))
        #expect(history.steps.map(\.ordinal) == [1, 2, 3, 4, 5])
        #expect(history.steps.map(\.text) == ["b", "b", "a", "c", "c"])
        #expect(!history.hasEarlier && history.task == "review" && history.result == "result")
        history.apply(page([10, 11], true, "d"))
        history.apply(page([1, 2], false, "stale"), before: 3)
        #expect(history.hasEarlier && history.steps.map(\.ordinal) == [10, 11])
    }

    @Test func contextOccupancyFollowsTheThreadEvenWithoutATurnInThePage() throws {
        var model = ThreadModel()
        let thread = VPThreadSummary.with { $0.contextUsage = .with { $0.usedTokens = 250; $0.windowTokens = 1000 } }
        model.apply(.with { $0.snapshot = .with { $0.thread = thread } }, seq: 1)
        let context = try #require(model.thread?.contextUsage)
        #expect(context.fractionUsed == 0.25)
        #expect(context.remainingTokens == 750)
        model.apply(.with { $0.delta = .with { $0.thread = VPThreadSummary() } }, seq: 2)
        #expect(model.thread?.hasContextUsage == false)
        var reading = VPContextUsage()
        #expect(reading.fractionUsed == nil)
        #expect(reading.remainingTokens == nil)
        reading.windowTokens = 100
        #expect(reading.fractionUsed == 0)
        reading.usedTokens = 120
        #expect(reading.fractionUsed == 1.2)
        #expect(reading.remainingTokens == 0)
    }

    private func item(_ id: String, _ ordinal: UInt64, text: String = "", status: VPItemStatus = .inProgress) -> VPItem {
        .with {
            $0.id = id
            $0.ordinal = ordinal
            $0.kind = .assistantMessage
            $0.status = status
            $0.text = text
        }
    }

    @Test func deltasKeepTextAndOrder() {
        var model = ThreadModel()
        model.apply(.with { $0.snapshot = .with { $0.items = [item("b", 2, text: "Hel"), item("a", 1, text: "first")] } }, seq: 10)
        #expect(model.timeline.map(\.id) == ["a", "b"])

        // Metadata updates never carry text; appends extend it in order.
        model.apply(.with {
            $0.delta = .with {
                $0.items = [item("b", 2, status: .completed), item("c", 3)]
                $0.appends = [.with { $0.itemID = "b"; $0.text = "lo" }, .with { $0.itemID = "c"; $0.text = "new"; $0.replace = true }]
            }
        }, seq: 11)
        #expect(model.items["b"]?.text == "Hello")
        #expect(model.items["b"]?.status == .completed)
        #expect(model.items["c"]?.text == "new")
        #expect(model.timeline.map(\.id) == ["a", "b", "c"])
        #expect(model.cursor == 11)
    }

    @Test func resolvedRequestsLeaveTheModel() {
        var model = ThreadModel()
        let open = VPRuntimeRequest.with { $0.id = "r"; $0.status = .open }
        model.apply(.with { $0.snapshot = .with { $0.requests = [open] } }, seq: 1)
        #expect(model.openRequests.map(\.id) == ["r"])
        model.apply(.with { $0.delta = .with { $0.requests = [.with { $0.id = "r"; $0.status = .resolved }] } }, seq: 2)
        #expect(model.openRequests.isEmpty)
    }

    @Test func snapshotReplacesEverything() {
        var model = ThreadModel()
        model.apply(.with { $0.snapshot = .with { $0.items = [item("a", 1)] } }, seq: 1)
        model.apply(.with { $0.snapshot = .with { $0.items = [item("z", 9)] } }, seq: 5)
        #expect(model.timeline.map(\.id) == ["z"])
    }

    @Test func earlierSubagentsUpdateWithoutMovingThePagingCursor() throws {
        var model = ThreadModel()
        var first = item("a", 1)
        first.kind = .toolCall
        first.toolCall.subagent.driver = "kiro"
        var second = first
        second.id = "b"
        second.ordinal = 501
        model.apply(.with { $0.snapshot = .with { $0.earlierSubagents = [first]; $0.items = [item("m", 500), second] } }, seq: 10)
        #expect(model.nativeSubagents.map(\.id) == ["b", "a"])
        var result = first
        result.status = .failed
        result.toolCall.resultSummary = "failed"
        model.apply(.with { $0.delta = .with { $0.items = [result] } }, seq: 11)
        #expect(model.timeline.first?.ordinal == 500)
        #expect(model.nativeSubagents.last?.status == .failed)
        model.prepend(.with { $0.items = [first] })
        #expect(model.nativeSubagents.count == 2)
        #expect(model.timeline.first?.toolCall.resultSummary == "failed")
        model.apply(.with { $0.snapshot = .with { $0.items = [second] } }, seq: 12)
        #expect(model.nativeSubagents.map(\.id) == ["b"])
    }

    @Test func livePreviewDoesNotJoinDiscontinuousText() {
        var model = ThreadModel()
        var preview = item("m1", 1, text: "prefix", status: .inProgress)
        preview.textTruncated = true
        model.apply(.with { $0.snapshot = .with { $0.items = [preview] } }, seq: 1)
        let suffix = VPTextAppend.with { $0.itemID = "m1"; $0.text = "suffix" }
        model.apply(.with { $0.delta = .with { $0.appends = [suffix] } }, seq: 2)
        #expect(model.items["m1"] == preview)
        var replacement = suffix
        replacement.replace = true
        replacement.text = "prefix-middle-suffix"
        model.apply(.with { $0.delta = .with { $0.appends = [replacement] } }, seq: 3)
        #expect(model.items["m1"]?.text == replacement.text)
        #expect(model.items["m1"]?.textTruncated == false)
    }

    @Test func queuedTurnsAndFullTextReplacementUpdateModel() {
        var model = ThreadModel()
        var truncated = item("m1", 1, text: "partial", status: .completed)
        truncated.textTruncated = true
        let queued = VPTurn.with { $0.id = "t1"; $0.status = .queued }
        model.apply(.with { $0.snapshot = .with { $0.items = [truncated]; $0.turns = [queued] } }, seq: 1)
        #expect(model.hasQueuedTurns)
        #expect(model.items["m1"]?.textTruncated == true)

        model.setFullText("full body", for: "m1")
        #expect(model.items["m1"]?.text == "full body")
        #expect(model.items["m1"]?.textTruncated == false)

        model.apply(.with { $0.delta = .with { $0.turns = [.with { $0.id = "t1"; $0.status = .completed }] } }, seq: 2)
        #expect(!model.hasQueuedTurns)
        #expect(model.queuedTurns.isEmpty)
    }

    @Test func queuedTurnsOrderByOrdinalAndPairUserItems() {
        var model = ThreadModel()
        let running = VPTurn.with { $0.id = "t0"; $0.ordinal = 1; $0.status = .running }
        let q1 = VPTurn.with { $0.id = "t2"; $0.ordinal = 3; $0.status = .queued; $0.queuedAtMs = 200 }
        let q2 = VPTurn.with { $0.id = "t1"; $0.ordinal = 2; $0.status = .queued; $0.queuedAtMs = 100 }
        let u1 = item("u1", 2, text: "first queued", status: .completed)
        var u1Turn = u1; u1Turn.turnID = "t1"; u1Turn.kind = .userMessage
        var u2Turn = item("u2", 3, text: "second queued", status: .completed)
        u2Turn.turnID = "t2"; u2Turn.kind = .userMessage
        var cancelledTurn = item("u3", 4, text: "cancelled", status: .interrupted)
        cancelledTurn.turnID = "t3"; cancelledTurn.kind = .userMessage

        model.apply(.with {
            $0.snapshot = .with {
                $0.turns = [running, q1, q2]
                $0.items = [u1Turn, u2Turn, cancelledTurn]
            }
        }, seq: 1)

        #expect(model.queuedTurns.map(\.id) == ["t1", "t2"])
        #expect(model.queuedTurns.map { $0.item?.text } == ["first queued", "second queued"])
    }
}

@Suite struct ShellModelTests {
    @Test func inactiveThreadsLeaveTheSidebar() {
        var model = ShellModel()
        model.apply(.with {
            $0.snapshot = .with {
                $0.threads = [.with { $0.id = "t1"; $0.group = .needsYou; $0.updatedAtMs = 1 }, .with { $0.id = "t2"; $0.group = .inProgress }]
                $0.counts = .with { $0.needsYou = 1 }
            }
        }, seq: 3)
        #expect(model.threads(in: .needsYou).map(\.id) == ["t1"])
        model.apply(.with {
            $0.delta = .with {
                $0.inactiveThreadIds = ["t2"]
                $0.counts = .with { $0.needsYou = 0; $0.running = 2 }
            }
        }, seq: 4)
        #expect(model.threads["t2"] == nil)
        #expect(model.counts.running == 2)
        #expect(model.counts.needsYou == 0)
    }

    @Test func deltaWithoutCountsKeepsCounts() {
        var model = ShellModel()
        model.apply(.with { $0.snapshot = .with { $0.counts = .with { $0.needsYou = 2 } } }, seq: 1)
        model.apply(.with { $0.delta = .with { $0.projects = [.with { $0.id = "p" }] } }, seq: 2)
        #expect(model.counts.needsYou == 2)
        #expect(model.projects["p"] != nil)
    }

    @Test func deltaRemovesDeletedProviders() {
        var model = ShellModel()
        model.apply(.with {
            $0.snapshot = .with {
                $0.providers = [
                    .with { $0.id = "pin_a"; $0.driver = "codex"; $0.isDefault = true; $0.state = .ready },
                    .with { $0.id = "pin_b"; $0.driver = "codex"; $0.displayName = "Work"; $0.state = .ready },
                ]
            }
        }, seq: 1)
        #expect(model.readyProviders.map(\.id) == ["pin_a", "pin_b"])
        model.apply(.with {
            $0.delta = .with { $0.removedProviderIds = ["pin_b"] }
        }, seq: 2)
        #expect(model.providers["pin_b"] == nil)
        #expect(model.readyProviders.map(\.id) == ["pin_a"])
    }

    @Test func deltaRemovesDeletedProjectsAndUpdatesSetupState() {
        var model = ShellModel()
        model.apply(.with {
            $0.snapshot = .with {
                $0.projects = [.with { $0.id = "prj_a"; $0.name = "Alpha" }]
                $0.setup = .with { $0.hasProject_p = true }
            }
        }, seq: 1)
        #expect(model.projects["prj_a"] != nil)
        #expect(model.setup.hasProject_p)
        model.apply(.with {
            $0.delta = .with {
                $0.removedProjectIds = ["prj_a"]
                $0.setup = .with { $0.hasProject_p = false }
            }
        }, seq: 2)
        #expect(model.projects["prj_a"] == nil)
        #expect(!model.setup.hasProject_p)
    }

    @Test func threadModelAppliesBrowserSpaceFromSnapshotAndDeltas() {
        var model = ThreadModel()
        let initialSpace = VPBrowserSpace.with {
            $0.threadID = "t1"
            $0.presentRequested = true
            $0.presentSeq = 1
            $0.presentSurfaceID = "srf_1"
            $0.pages = [.with { $0.surfaceID = "srf_1" }]
        }
        model.apply(.with {
            $0.snapshot = .with {
                $0.thread = .with { $0.id = "t1" }
                $0.browserSpace = initialSpace
            }
        }, seq: 10)
        #expect(model.browserSpace == initialSpace)

        let textDeltaWithBrowser = VPThreadDelta.with {
            $0.appends = [.with { $0.itemID = "i1"; $0.text = "hi" }]
            $0.browserSpace = initialSpace
        }
        #expect(!model.isTextStream(textDeltaWithBrowser))

        // Out-of-band seq == 0 live browserSpace delta must apply after snapshot.
        let updatedSpace = VPBrowserSpace.with {
            $0.threadID = "t1"
            $0.presentRequested = false
            $0.presentSeq = 2
            $0.pages = [.with { $0.surfaceID = "srf_1" }]
        }
        model.apply(.with {
            $0.delta = .with { $0.browserSpace = updatedSpace }
        }, seq: 0)
        #expect(model.browserSpace == updatedSpace)
    }
}
