import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@Suite @MainActor struct TimelinePagingTests {
    private func makePage(_ index: Int) -> VPThreadPageResponse {
        let kinds: [VPItemKind] = [.userMessage, .agentSwitch, .command, .fileChange, .webSearch,
                                   .toolCall, .notice, .reasoning, .plan, .assistantMessage]
        let id = "turn-\(index)"
        return .with { page in
            page.turns = [.with { $0.id = id; $0.ordinal = UInt32(index); $0.status = .completed }]
            page.items = kinds.enumerated().map { offset, kind in
                .with {
                    $0.id = "\(id)-\(offset)"
                    $0.ordinal = UInt64(10 * index + offset + 1)
                    $0.turnID = id
                    $0.kind = kind
                    $0.status = .completed
                    $0.text = "body"
                    if kind == .agentSwitch { $0.notice.code = index.isMultiple(of: 2) ? "context.sync" : "agent.switched" }
                    if kind == .notice { $0.notice.code = "compaction" }
                    if kind == .plan && index.isMultiple(of: 2) { $0.plan.explanation = "plan" }
                    if kind == .toolCall { $0.toolCall.subagent = .init() }
                }
            }
        }
    }

    @Test func independentTurnsMatchFreshLayoutAndKeepLiveRows() throws {
        for chat: ChatTimelineRules? in [nil, .init(resetOrdinal: 12)] {
            var model = ThreadModel()
            var last = makePage(5)
            last.turns[0].status = .running
            last.items[9].status = .inProgress
            model.prepend(last)
            let active = last.turns[0].id
            var view = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: active, chat: chat)
            let anchor = try #require(view.rows.last)
            for index in (0..<5).reversed() {
                let inserted = model.prepend(makePage(index))
                let older = try #require(inserted)
                view = try #require(view.prepending(older, turns: model.turns, activeTurnID: active, chat: chat))
                let fresh = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: active, chat: chat)
                #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
                #expect(view.rows.last === anchor)
                #expect(view.userMessages == fresh.userMessages)
                #expect(view.fileItems == fresh.fileItems)
                #expect(view.sources == fresh.sources)
                #expect(view.settledWorkCount == fresh.settledWorkCount)
                #expect(view.turnFoldsByAnchor == fresh.turnFoldsByAnchor)
                #expect(view.sessionBoundaryTurnIDs == fresh.sessionBoundaryTurnIDs)
                #expect(view.latestPlan == fresh.latestPlan)
                #expect(view.terminalAssistantItemIDs == fresh.terminalAssistantItemIDs)
                #expect(view.streamingReplyTurns == fresh.streamingReplyTurns)
                #expect(view.workingAnchorRowID == fresh.workingAnchorRowID)
            }
            for id in ["turn-5-9", "turn-5-0", "turn-3-3", "turn-4-4"] {
                var item = try #require(model.items[id])
                item.text += " updated"
                model.items[id] = item
                let delta = VPThreadDelta.with { $0.items = [item] }
                #expect(view.patchRows(delta, items: model.items) != nil)
            }
            let fresh = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: active, chat: chat)
            #expect(view.rows.map(\.value) == fresh.rows.map(\.value))
            #expect(view.userMessages == fresh.userMessages)
            #expect(view.fileItems == fresh.fileItems)
            #expect(view.sources == fresh.sources)
        }
    }

    @Test func changedRulesAndInterruptedTurnsRequireRegrouping() {
        let previous = makePage(2)
        let view = TimelinePresentation(previous.items, activeTurnID: "turn-2", chat: .init())
        var page = makePage(1)
        #expect(view.prepending(page.items, turns: [:], activeTurnID: nil, chat: .init()) == nil)
        #expect(view.prepending(page.items, turns: [:], activeTurnID: "turn-2", chat: .init(resetOrdinal: 10)) == nil)
        page.turns[0].status = .interrupted
        #expect(view.prepending(page.items, turns: ["turn-1": page.turns[0]], activeTurnID: "turn-2", chat: .init()) == nil)
    }

    @Test func sharedTurnsAndReorderedPagesRequireRegrouping() throws {
        var model = ThreadModel()
        let page = makePage(1)
        model.prepend(.with { $0.items = Array(page.items.suffix(7)) })
        let view = TimelinePresentation(model.timeline)
        let inserted = model.prepend(.with { $0.items = Array(page.items.prefix(3)) })
        let prefix = try #require(inserted)
        #expect(view.prepending(prefix, turns: [:], activeTurnID: nil, chat: nil) == nil)
        #expect(model.prepend(page) == nil)
        #expect(model.prepend(.with { $0.items = makePage(0).items.reversed() }) == nil)
        #expect(model.timeline.map(\.ordinal) == Array(1...20).map(UInt64.init))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"))
    func compareTenThousandItems() throws {
        let pages = stride(from: 990, through: 0, by: -10).map { start in
            let batch = (start..<(start + 10)).map(makePage)
            return VPThreadPageResponse.with { $0.items = batch.flatMap(\.items); $0.turns = batch.flatMap(\.turns) }
        }
        for incremental in [false, true] {
            var model = ThreadModel()
            var view = TimelinePresentation()
            var times: [Duration] = []
            for page in pages {
                let start = ContinuousClock.now
                let prefix = model.prepend(page)
                if incremental, let prefix, let merged = view.prepending(prefix, turns: model.turns, activeTurnID: nil, chat: nil) {
                    view = merged
                } else {
                    view = TimelinePresentation(model.timeline, turns: model.turns, reusing: view)
                }
                times.append(start.duration(to: .now))
            }
            #expect(view.userMessages.count == 1000)
            print("THR-02 incremental=\(incremental) p50=\(times.sorted()[49]) p95=\(times.sorted()[94])")
        }
    }
}
