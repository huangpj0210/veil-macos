import Testing
import VeilProtocol
@testable import VeilClientRuntime

@MainActor @Suite struct BoardRequestInteractionTests {
    private func request(_ child: String, _ kind: VPRequestKind) -> VPRuntimeRequest {
        .with {
            $0.id = "r-" + child
            $0.threadID = child
            $0.presentThreadID = "parent"
            $0.status = .open
            $0.kind = kind
        }
    }

    @Test func originSelectionAndGuideFollowTheActiveCard() {
        let drafts = RequestDraftStore()
        let queue = [request("first", .question), request("second", .commandApproval), request("third", .browserHandoff)]
        drafts.reconcile(threadID: "parent", openRequests: queue, resolvedQuestions: [])
        #expect(!drafts.activeApproval(in: "parent", among: queue))
        drafts.selectRequest(from: "second", in: "parent", among: queue)
        #expect(drafts.activeRequestID(for: "parent", among: queue) == "r-second")
        #expect(drafts.activeApproval(in: "parent", among: queue))
        drafts.selectRequest(from: "missing", in: "parent", among: queue)
        #expect(drafts.activeRequestID(for: "parent", among: queue) == "r-second")
        drafts.selectRequest(from: "third", in: "parent", among: queue)
        #expect(!drafts.activeApproval(in: "parent", among: queue))
        #expect(!drafts.activeApproval(in: "parent", among: []))
    }

    @Test func boardRetainsLateProblemsAndClearsRecoveredOrRemovedThreads() {
        var board = BoardReceipts()
        for delivery: VPDecisionDelivery in [.pending, .failed, .uncertain] {
            let issue = VPDecisionReceipt.with { $0.requestID = "earlier"; $0.delivery = delivery }
            let success = VPDecisionReceipt.with { $0.requestID = "later"; $0.delivery = .confirmed }
            board.update(threadID: "t", recent: [success, issue])
            #expect(board["t"] == [success, issue])
            board.update(threadID: "t", recent: [success])
            #expect(board["t"] == nil)
            board.update(threadID: "t", recent: [issue])
            board.retainThreads(["other"])
            #expect(board["t"] == nil)
        }
    }

    @Test func notesAndLocksAreSharedUntilTheRequestCloses() {
        for kind: VPRequestKind in [.commandApproval, .browserHandoff, .question] {
            let drafts = RequestDraftStore()
            let item = request("child", kind)
            drafts.reconcile(threadID: "parent", openRequests: [item], resolvedQuestions: [])
            let original = drafts.draft(for: item)
            original.writingNote = true
            original.declineFeedback = "discard"
            drafts.draft(for: item.id).cancelDeclineNote()
            #expect(original.declineFeedback.isEmpty && !original.writingNote)
            #expect(original.beginSubmission())
            #expect(!drafts.draft(for: item).beginSubmission())
            original.finishSubmission(.decline, accepted: false)
            #expect(drafts.draft(for: item).deliveryError)
            #expect(!original.failedAnswer)
            #expect(original.beginSubmission())
            #expect(!original.deliveryError)
            original.finishSubmission(.answer, accepted: false)
            #expect(original.failedAnswer)
            drafts.reconcile(threadID: "parent", openRequests: [], resolvedQuestions: [])
            #expect(!drafts.draft(for: item).deliveryError)
        }
    }
}
