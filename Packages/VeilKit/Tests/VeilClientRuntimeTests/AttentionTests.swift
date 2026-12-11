import Testing
import VeilProtocol
@testable import VeilClientRuntime

private func request(_ kind: VPRequestKind, risk: VPRisk = .low, options: [VPDecisionOption] = []) -> VPRuntimeRequest {
    .with {
        $0.id = "req_1"
        $0.kind = kind
        $0.risk = risk
        $0.options = options
    }
}

@Suite struct AttentionTests {
    @Test func highRiskOnlyOpensTheApp() {
        #expect(AttentionRules.quickAction(for: request(.commandApproval, risk: .low)) == .approve)
        #expect(AttentionRules.quickAction(for: request(.commandApproval, risk: .medium)) == .approve)
        #expect(AttentionRules.quickAction(for: request(.commandApproval, risk: .high)) == .open)
        #expect(AttentionRules.quickAction(for: request(.commandApproval, risk: .unspecified)) == .open)
        #expect(AttentionRules.quickAction(for: request(.gate)) == .open)
        // Without a native "accept", the full card decides.
        #expect(AttentionRules.quickAction(for: request(.commandApproval, options: [.with { $0.id = "cancel"; $0.kind = .cancel }])) == .open)
    }

    @Test func onlySimpleQuestionsTakeAReply() {
        var question = request(.question)
        question.questions = [.with { $0.id = "q"; $0.text = "Which port?"; $0.allowOther = true }]
        #expect(AttentionRules.quickAction(for: question) == .reply)
        question.questions[0].secret = true
        #expect(AttentionRules.quickAction(for: question) == .open)
        question.questions[0].secret = false
        question.questions[0].multiSelect = true
        #expect(AttentionRules.quickAction(for: question) == .open)
        question.questions[0].multiSelect = false
        question.questions[0].multiline = true
        #expect(AttentionRules.quickAction(for: question) == .open)
        question.questions = [.with { $0.id = "a"; $0.text = "A?" }, .with { $0.id = "b"; $0.text = "B?" }]
        #expect(AttentionRules.quickAction(for: question) == .open)
    }

    @Test func decisionsUseTheAgentsOwnOptions() {
        let codex = request(.commandApproval, options: [.with { $0.id = "accept"; $0.kind = .accept }, .with { $0.id = "cancel"; $0.kind = .cancel }])
        let (accept, decline) = AttentionRules.decisions(for: codex)
        #expect(accept.optionID == "accept" && accept.kind == .accept)
        #expect(decline.optionID == "cancel" && decline.kind == .cancel)
        let bare = AttentionRules.decisions(for: request(.fileChangeApproval))
        #expect(bare.decline.kind == .decline && bare.decline.optionID.isEmpty)
    }

    @Test func finishedTurnsAreTheOnesThatJustCompleted() {
        var old = ShellModel()
        old.threads = ["thr_a": .with { $0.id = "thr_a"; $0.turnStartedAtMs = 10 },
                       "thr_b": .with { $0.id = "thr_b"; $0.turnCompletedAtMs = 5 }]
        var new = old
        new.threads["thr_a"]?.turnCompletedAtMs = 20
        new.threads["thr_c"] = .with { $0.id = "thr_c"; $0.turnCompletedAtMs = 30 }
        #expect(AttentionRules.finishedTurns(from: old, to: new).map(\.id) == ["thr_a"])
        #expect(AttentionRules.finishedTurns(from: new, to: new).isEmpty)
    }

    @Test func browserHandoffSummaryPrefersInstructionReasonOverEnumTag() {
        var req = request(.browserHandoff, risk: .medium)
        req.paths = ["two_factor"]
        req.reason = "Complete signup verification"
        #expect(AttentionRules.summary(req) == "Complete signup verification")

        req.reason = ""
        #expect(AttentionRules.summary(req) == "two_factor")
    }
}
