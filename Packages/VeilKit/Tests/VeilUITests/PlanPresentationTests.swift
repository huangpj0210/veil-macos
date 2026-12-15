import Foundation
import Testing
import VeilProtocol
@testable import VeilUI
import AppKit
import SwiftUI

@Suite struct PlanPresentationTests {
    private func makePlanItem(
        steps: [(String, VPPlanStepStatus)],
        itemStatus: VPItemStatus = .inProgress,
        explanation: String = ""
    ) -> VPItem {
        var plan = VPPlanInfo()
        plan.explanation = explanation
        plan.steps = steps.map { text, status in
            var step = VPPlanStep()
            step.text = text
            step.status = status
            return step
        }

        var item = VPItem()
        item.id = "plan-1"
        item.kind = .plan
        item.status = itemStatus
        item.plan = plan
        return item
    }

    @Test func derivesAllSixPlanPhases() {
        let pendingItem = makePlanItem(steps: [("Step 1", .pending), ("Step 2", .pending)])
        #expect(PlanPresentation(item: pendingItem, threadStatus: .idle).phase == .pending)
        #expect(PlanPresentation(item: pendingItem, threadStatus: .starting).phase == .pending)

        let runningItem = makePlanItem(steps: [("Step 1", .completed), ("Step 2", .inProgress), ("Step 3", .pending)])
        #expect(PlanPresentation(item: runningItem, threadStatus: .running).phase == .running)

        for waitingStatus: VPThreadStatus in [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback] {
            #expect(PlanPresentation(item: runningItem, threadStatus: waitingStatus).phase == .waiting)
        }

        for interruptedStatus: VPThreadStatus in [.interrupted, .failed, .limited, .cannotRun] {
            #expect(PlanPresentation(item: runningItem, threadStatus: interruptedStatus).phase == .interrupted)
        }
        let interruptedItem = makePlanItem(
            steps: [("Step 1", .completed), ("Step 2", .inProgress)],
            itemStatus: .interrupted
        )
        #expect(PlanPresentation(item: interruptedItem, threadStatus: .idle).phase == .interrupted)

        let failedItem = makePlanItem(
            steps: [("Step 1", .completed), ("Step 2", .pending)],
            itemStatus: .failed
        )
        #expect(PlanPresentation(item: failedItem, threadStatus: .idle).phase == .interrupted)

        #expect(PlanPresentation(item: runningItem, threadStatus: .idle).phase == .paused)

        let completedItem = makePlanItem(
            steps: [("Step 1", .completed), ("Step 2", .completed)],
            itemStatus: .completed
        )
        #expect(PlanPresentation(item: completedItem, threadStatus: .idle).phase == .completed)
        #expect(PlanPresentation(item: completedItem, threadStatus: .interrupted).phase == .completed)
    }

    @Test func focusesActiveStepAndKeepsPendingSeparate() {
        let explicit = makePlanItem(steps: [
            ("Step 1", .completed),
            ("Step 2", .inProgress),
            ("Step 3", .pending),
        ])
        let running = PlanPresentation(item: explicit, threadStatus: .running)
        #expect(running.focusStepIndex == 1)
        #expect(running.stepState(at: 0) == .completed)
        #expect(running.stepState(at: 1) == .active(.running))
        #expect(running.stepState(at: 2) == .pending)

        // Fallback to first unfinished step when running/waiting/interrupted without explicit inProgress
        let implicit = makePlanItem(steps: [
            ("Step 1", .completed),
            ("Step 2", .pending),
            ("Step 3", .pending),
        ])
        let waiting = PlanPresentation(item: implicit, threadStatus: .waitingApproval)
        #expect(waiting.phase == .waiting)
        #expect(waiting.focusStepIndex == 1)
        #expect(waiting.stepState(at: 1) == .active(.waiting))
        #expect(waiting.stepState(at: 2) == .pending)

        let pending = PlanPresentation(item: implicit, threadStatus: .idle)
        #expect(pending.phase == .paused)
        #expect(pending.focusStepIndex == nil)
        #expect(pending.stepState(at: 1) == .pending)
    }

    @Test func computesFoldingProgressAndPillPreview() {
        let twoDone = makePlanItem(
            steps: [
                ("Step 1", .completed),
                ("Step 2", .completed),
                ("Step 3", .inProgress),
                ("Step 4", .pending),
            ],
            explanation: "  Summary text  "
        )
        let presentation = PlanPresentation(item: twoDone, threadStatus: .running)
        #expect(presentation.explanation == "Summary text")
        #expect(presentation.completedCount == 2)
        #expect(presentation.totalCount == 4)
        #expect(presentation.canFoldCompleted == true)
        #expect(!presentation.foldsCompletedByDefault)
        #expect(presentation.progressFraction == 0.5)
        #expect(presentation.pillPreviewText == "Step 3")

        let allDone = makePlanItem(
            steps: [("Step 1", .completed), ("Step 2", .completed)],
            itemStatus: .completed
        )
        let completedPresentation = PlanPresentation(item: allDone, threadStatus: .idle)
        #expect(completedPresentation.canFoldCompleted == false)
        #expect(completedPresentation.progressFraction == 1.0)
        #expect(!completedPresentation.pillPreviewText.isEmpty)
        #expect(completedPresentation.focusStepIndex == nil)
    }

    @Test func summaryUsesExplanationWhenThePlanHasNoSteps() {
        let item = makePlanItem(steps: [], explanation: "  Check the sources\n")
        let plan = PlanPresentation(item: item, threadStatus: .running)
        #expect(plan.pillPreviewText == "Check the sources")
        #expect(plan.progressFraction == 0)
        #expect(plan.visibleStepIndices(folded: true).isEmpty)
    }

    @Test func foldingPreservesOriginalOrderAndTheActiveStep() {
        let item = makePlanItem(steps: [
            ("One", .completed), ("Two", .pending), ("Three", .completed),
            ("Four", .completed), ("Five", .inProgress), ("Six", .completed),
        ])
        let plan = PlanPresentation(item: item, threadStatus: .waitingApproval)
        #expect(plan.foldsCompletedByDefault)
        #expect(plan.visibleStepIndices(folded: true) == [1, 4])
        #expect(plan.visibleStepIndices(folded: false) == Array(0..<6))
        #expect(plan.stepState(at: 4) == .active(.waiting))
        #expect(plan.pillPreviewText == "Five")

        let finished = makePlanItem(steps: item.plan.steps.map { ($0.text, .completed) })
        let done = PlanPresentation(item: finished, threadStatus: .idle)
        #expect(!done.foldsCompletedByDefault)
        #expect(done.visibleStepIndices(folded: true) == Array(0..<6))
    }

    @MainActor @Test func summaryStaysOneLineAndExpandedListRespectsHeightBudget() {
        let labels = String(repeating: "核对资料与来源 Check sources\n", count: 8)
        let short = PlanPresentation(item: makePlanItem(steps: [("Check", .inProgress)]), threadStatus: .running)
        let long = PlanPresentation(item: makePlanItem(steps: [(labels, .inProgress)] +
            (1..<16).map { ("Step \($0)", .pending) }), threadStatus: .running)
        for width: CGFloat in [120, 260, 640] {
            func measure(_ plan: PlanPresentation) -> CGFloat {
                NSHostingView(rootView: PlanSummaryView(presentation: plan, expanded: false, compact: width < 160)
                    .frame(width: width)).fittingSize.height
            }
            #expect(measure(short) == measure(long))
        }
        func listHeight(_ plan: PlanPresentation) -> CGFloat {
            let view = CappedHeightLayout(maxHeight: 160) {
                PlanExpandedBody(presentation: plan, itemID: "test")
            }.frame(width: 260)
            return NSHostingView(rootView: view).fittingSize.height
        }
        #expect(listHeight(short) < 40)
        #expect(abs(listHeight(long) - 160) <= 1)
    }
}
