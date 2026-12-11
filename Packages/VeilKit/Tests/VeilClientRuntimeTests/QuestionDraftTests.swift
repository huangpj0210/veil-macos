import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct QuestionDraftTests {
    @MainActor
    @Test func singleSelectPreservesOtherDraftWhenSwitchingBackToPreset() {
        let question = VPQuestion.with {
            $0.id = "q1"
            $0.text = "Pick storage"
            $0.options = [.with { $0.label = "SQLite" }, .with { $0.label = "Memory" }]
            $0.allowOther = true
        }
        let state = RequestDraftState()

        state.toggleOther(for: question)
        state.setOtherText("CustomStore", for: "q1")
        #expect(state.draft(for: "q1").values(for: question) == ["CustomStore"])

        state.selectPreset("SQLite", for: question)
        #expect(state.draft(for: "q1").values(for: question) == ["SQLite"])
        #expect(state.draft(for: "q1").otherText == "CustomStore")

        state.toggleOther(for: question)
        #expect(state.draft(for: "q1").values(for: question) == ["CustomStore"])
    }

    @MainActor
    @Test func multiSelectCombinesPresetsAndOtherWithoutDuplicates() {
        let question = VPQuestion.with {
            $0.id = "scopes"
            $0.text = "Pick events"
            $0.multiSelect = true
            $0.allowOther = true
            $0.options = [.with { $0.label = "opened" }, .with { $0.label = "resolved" }]
        }
        let state = RequestDraftState()

        state.selectPreset("opened", for: question)
        state.selectPreset("resolved", for: question)
        state.toggleOther(for: question)
        state.setOtherText("custom.event", for: "scopes")
        #expect(state.draft(for: "scopes").values(for: question) == ["opened", "resolved", "custom.event"])

        state.selectPreset("resolved", for: question)
        #expect(state.draft(for: "scopes").values(for: question) == ["opened", "custom.event"])
    }

    @MainActor
    @Test func prefillSeedsOnceAndUnansweredIndexLocatesFirstGap() {
        let request = VPRuntimeRequest.with {
            $0.id = "req-1"
            $0.kind = .question
            $0.questions = [
                .with { $0.id = "q1"; $0.text = "A?"; $0.options = [.with { $0.label = "One" }] },
                .with { $0.id = "q2"; $0.text = "B?"; $0.multiline = true; $0.prefill = "Initial line" },
                .with { $0.id = "q3"; $0.text = "C?"; $0.secret = true }
            ]
        }
        let state = RequestDraftState()
        state.seedPrefills(from: request)

        #expect(state.draft(for: "q2").freeText == "Initial line")
        #expect(state.answeredCount(in: request) == 1)
        #expect(state.firstUnansweredIndex(in: request) == 0)

        state.selectPreset("One", for: request.questions[0])
        #expect(state.firstUnansweredIndex(in: request) == 2)

        state.setFreeText("secret-token", for: "q3")
        #expect(state.firstUnansweredIndex(in: request) == nil)
        let decision = state.buildAnswerDecision(for: request)
        #expect(decision.kind == .answer)
        #expect(decision.answers.map(\.values) == [["One"], ["Initial line"], ["secret-token"]])
    }

    @MainActor
    @Test func reconcileRescuesNonSecretWithdrawnDraftAndScrubsSecrets() {
        let req = VPRuntimeRequest.with {
            $0.id = "req-withdrawn"
            $0.kind = .question
            $0.sourceLabel = "Subagent"
            $0.status = .open
            $0.questions = [
                .with { $0.id = "note"; $0.header = "Note"; $0.text = "Details?"; $0.allowOther = true },
                .with { $0.id = "tok"; $0.header = "Token"; $0.text = "Secret?"; $0.secret = true }
            ]
        }
        let store = RequestDraftStore()
        store.reconcile(threadID: "t1", openRequests: [req], resolvedQuestions: [])
        let draft = store.draft(for: req)
        draft.setFreeText("Draft explanation", for: "note")
        draft.setFreeText("top-secret-value", for: "tok")

        var cancelled = req
        cancelled.status = .cancelled
        store.reconcile(threadID: "t1", openRequests: [], resolvedQuestions: [cancelled])

        let notices = store.withdrawnNotices(for: "t1")
        #expect(notices.count == 1)
        #expect(notices[0].sourceLabel == "Subagent")
        #expect(notices[0].summaryText.contains("Draft explanation"))
        #expect(!notices[0].summaryText.contains("top-secret-value"))

        store.dismissWithdrawnNotice("req-withdrawn", in: "t1")
        #expect(store.withdrawnNotices(for: "t1").isEmpty)
    }

    @Test func threadModelTracksResolvedQuestionsAndRemovesClosedFromOpenRequests() {
        var model = ThreadModel()
        let q1 = VPRuntimeRequest.with { $0.id = "q1"; $0.kind = .question; $0.status = .open; $0.createdAtMs = 100 }
        let a1 = VPRuntimeRequest.with { $0.id = "a1"; $0.kind = .commandApproval; $0.status = .open; $0.createdAtMs = 101 }
        model.apply(.with { $0.snapshot = .with { $0.requests = [q1, a1] } }, seq: 1)
        #expect(model.openRequests.map(\.id) == ["q1", "a1"])
        #expect(model.resolvedQuestions.isEmpty)

        var q1Resolved = q1
        q1Resolved.status = .resolved
        var a1Resolved = a1
        a1Resolved.status = .resolved
        model.apply(.with { $0.delta = .with { $0.requests = [q1Resolved, a1Resolved] } }, seq: 2)

        #expect(model.openRequests.isEmpty)
        #expect(model.resolvedQuestions.map(\.id) == ["q1"])
    }
}
