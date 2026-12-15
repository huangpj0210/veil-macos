import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Test func decisionReceiptsAreBoundedDeduplicatedAndSeparateFromAttention() {
    var model = ThreadModel()
    let history = (1...24).map { i in
        VPDecisionReceipt.with { $0.requestID = String(i); $0.delivery = .sent; $0.resolvedAtMs = Int64(i) }
    }
    model.apply(.with { $0.snapshot.recentDecisions = history }, seq: 1)
    #expect(model.recentDecisions.count == 20)
    #expect(model.recentDecisions.first?.requestID == "24")
    var receipt = history[23]
    receipt.delivery = .confirmed
    model.apply(.with {
        $0.delta.requests = [.with {
            $0.id = receipt.requestID
            $0.status = .resolved
            $0.resolution.receipt = receipt
        }]
    }, seq: 2)
    #expect(model.recentDecisions.first?.delivery == .confirmed)
    #expect(model.recentDecisions.count == 20)
    #expect(model.openRequests.isEmpty)
    model.apply(.with { $0.snapshot = .init() }, seq: 3)
    #expect(model.recentDecisions.isEmpty)
}
