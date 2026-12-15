import SwiftUI
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@Suite struct ApprovalInteractionTests {
    @MainActor @Test func cancelledNoteCannotFollowAnOrdinaryChoice() {
        let drafts = RequestDraftStore()
        let draft = drafts.draft(for: "r")
        draft.writingNote = true
        draft.declineFeedback = "cancelled"
        let board = drafts.draft(for: "r")
        for kind in [VPDecisionKind.decline, .declineForSession, .cancel] {
            let option = VPDecisionOption.with { $0.kind = kind; $0.id = "native" }
            let request = VPRuntimeRequest.with { $0.options = [option] }
            #expect(ApprovalCardPresentation.declineOption(for: request) == option)
            let decision = ApprovalCardPresentation.decision(for: option)
            #expect(decision.feedback.isEmpty)
            #expect(decision.optionID == "native")
            #expect(ApprovalCardPresentation.declineDecision(for: request, feedback: "explicit").feedback == "explicit")
            #expect(ApprovalCardPresentation.compactChoiceEnabled(option, command: "first\nlast", expanded: false))
        }
        draft.cancelDeclineNote()
        #expect(!board.writingNote)
        #expect(board.declineFeedback.isEmpty)
    }

    @Test func digitsRequireCardFocusAndNoTextEditing() {
        for digit in 1...9 {
            let key = String(digit)
            #expect(ApprovalCardPresentation.shortcutIndex(key, modifiers: [], focused: true, writingNote: false) == digit - 1)
            #expect(ApprovalCardPresentation.shortcutIndex(key, modifiers: [], focused: false, writingNote: false) == nil)
            #expect(ApprovalCardPresentation.shortcutIndex(key, modifiers: [], focused: true, writingNote: true) == nil)
            #expect(ApprovalCardPresentation.shortcutIndex(key, modifiers: .command, focused: true, writingNote: false) == nil)
        }
        for key in ["0", "12", "a"] {
            #expect(ApprovalCardPresentation.shortcutIndex(key, modifiers: [], focused: true, writingNote: false) == nil)
        }
    }

    @Test func disclosureUsesRenderedCommandAndNotificationRequiresReview() {
        let hidden = String(repeating: "\u{200B}", count: 30)
        #expect(hidden.utf8.count < 160)
        #expect(!ApprovalCardPresentation.needsCommandDisclosure("\nls\n"))
        for command in [hidden, "one\ntwo", String(repeating: "x", count: 161)] {
            let request = VPRuntimeRequest.with { $0.kind = .commandApproval; $0.risk = .low; $0.command = command }
            #expect(AttentionRules.quickAction(for: request) == .open)
            #expect(ApprovalCardPresentation.needsCommandDisclosure(command))
            let allow = VPDecisionOption.with { $0.kind = .accept }
            #expect(!ApprovalCardPresentation.compactChoiceEnabled(allow, command: command, expanded: false))
            #expect(ApprovalCardPresentation.compactChoiceEnabled(allow, command: command, expanded: true))
        }
    }

    @MainActor @Test func narrowBoardCommandGrowsBeyondTheThreadViewport() {
        func height(_ length: Int, width: CGFloat) -> CGFloat {
            let request = VPRuntimeRequest.with {
                $0.kind = .commandApproval
                $0.command = String(repeating: "x", count: length)
            }
            let card = ApprovalCardView(request: request, draft: RequestDraftState(), compact: true, respond: { _ in false })
            return NSHostingView(rootView: card.frame(width: width).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        func textHeight(_ length: Int, width: CGFloat) -> CGFloat {
            let text = Text(verbatim: String(repeating: "x", count: length))
                .font(.system(size: 12.5, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: width - 2 * (12 + 10))
            return NSHostingView(rootView: text).fittingSize.height
        }
        for width: CGFloat in [144, 168, 192] {
            let expected = textHeight(160, width: width) - textHeight(5, width: width)
            let measured = height(160, width: width) - height(5, width: width)
            #expect(abs(measured - expected) <= 1)
            #expect(measured > 0)
        }
    }

    @Test func lateDeliveryProblemsDoNotReplaceTheLatestStatus() throws {
        var model = ThreadModel()
        func record(_ id: String, _ time: Int64, _ delivery: VPDecisionDelivery, seq: UInt64) {
            let receipt = VPDecisionReceipt.with { $0.requestID = id; $0.resolvedAtMs = time; $0.delivery = delivery }
            model.apply(.with {
                $0.delta.requests = [.with { $0.id = id; $0.status = .resolved; $0.resolution.receipt = receipt }]
            }, seq: seq)
        }
        #expect(ReceiptSummary(model.recentDecisions) == nil)
        record("a", 1, .pending, seq: 1)
        #expect(ReceiptSummary(model.recentDecisions)?.latest == .pending)
        record("a", 1, .failed, seq: 2)
        #expect(ReceiptSummary(model.recentDecisions)?.latest == .failed)
        record("b", 2, .uncertain, seq: 3)
        #expect(ReceiptSummary(model.recentDecisions)?.latest == .uncertain)
        record("c", 3, .confirmed, seq: 4)
        let summary = try #require(ReceiptSummary(model.recentDecisions))
        #expect(summary.latest == .confirmed)
        #expect(summary.earlierProblems == 2)
        #expect(summary.hasProblem)
        record("b", 2, .confirmed, seq: 5)
        #expect(ReceiptSummary(model.recentDecisions)?.earlierProblems == 1)
        #expect(model.openRequests.isEmpty)
    }
}
