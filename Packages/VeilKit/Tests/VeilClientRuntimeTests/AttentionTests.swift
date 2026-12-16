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

    @Test func taskThreadsDoNotEmitDuplicateTurnFinishedNotifications() {
        var old = ShellModel()
        old.hasSnapshot = true
        old.threads = [
            "thr_plain": .with { $0.id = "thr_plain"; $0.turnStartedAtMs = 10 },
            "thr_task": .with { $0.id = "thr_task"; $0.taskID = "tsk_1"; $0.turnStartedAtMs = 10 },
        ]
        var new = old
        new.threads["thr_plain"]?.turnCompletedAtMs = 20
        new.threads["thr_task"]?.turnCompletedAtMs = 20
        #expect(AttentionRules.finishedTurns(from: old, to: new).map(\.id) == ["thr_plain"])
    }

    @Test func taskAlertsDeduplicateDeliveriesByIDAndAlertOnceOnFailure() {
        var notified = Set<String>()
        var empty = ShellModel()
        empty.hasSnapshot = false

        var boot = ShellModel()
        boot.apply(.with {
            $0.snapshot = .with {
                $0.tasks = [
                    .with {
                        $0.id = "tsk_existing"
                        $0.title = "Existing"
                        $0.stage = .awaitingReview
                        $0.currentDelivery = .with { $0.id = "del_old" }
                    },
                    .with {
                        $0.id = "tsk_run"
                        $0.title = "Build feature"
                        $0.stage = .inProgress
                    },
                ]
            }
        }, seq: 1)

        // Initial cold snapshot seeds existing deliveries without spamming alerts.
        #expect(AttentionRules.taskAlerts(from: empty, to: boot, notifiedDeliveryIDs: &notified).isEmpty)
        #expect(notified.contains("del_old"))

        // Round 1 delivery arrives -> exactly one delivered alert.
        var delivered1 = boot
        delivered1.apply(.with {
            $0.delta = .with {
                $0.tasks = [.with {
                    $0.id = "tsk_run"
                    $0.title = "Build feature"
                    $0.stage = .awaitingReview
                    $0.currentDelivery = .with { $0.id = "del_r1" }
                }]
            }
        }, seq: 2)
        let alerts1 = AttentionRules.taskAlerts(from: boot, to: delivered1, notifiedDeliveryIDs: &notified)
        #expect(alerts1.count == 1)
        #expect(alerts1[0].kind == .delivered(deliveryID: "del_r1"))
        #expect(alerts1[0].task.id == "tsk_run")

        // Re-receiving the same delivery (e.g. reconnect or metadata update) produces zero duplicates.
        #expect(AttentionRules.taskAlerts(from: delivered1, to: delivered1, notifiedDeliveryIDs: &notified).isEmpty)

        // Round 2 new delivery -> fires once for del_r2.
        var delivered2 = delivered1
        delivered2.apply(.with {
            $0.delta = .with {
                $0.tasks = [.with {
                    $0.id = "tsk_run"
                    $0.title = "Build feature"
                    $0.stage = .awaitingReview
                    $0.currentDelivery = .with { $0.id = "del_r2" }
                }]
            }
        }, seq: 3)
        let alerts2 = AttentionRules.taskAlerts(from: delivered1, to: delivered2, notifiedDeliveryIDs: &notified)
        #expect(alerts2.count == 1)
        #expect(alerts2[0].kind == .delivered(deliveryID: "del_r2"))

        // Task failure -> fires once, not repeated while staying failed.
        var failed = delivered2
        failed.apply(.with {
            $0.delta = .with {
                $0.tasks = [.with {
                    $0.id = "tsk_run"
                    $0.title = "Build feature"
                    $0.stage = .needsYou
                    $0.substate = .failed
                }]
            }
        }, seq: 4)
        let failAlerts = AttentionRules.taskAlerts(from: delivered2, to: failed, notifiedDeliveryIDs: &notified)
        #expect(failAlerts.count == 1)
        #expect(failAlerts[0].kind == .failed)
        #expect(AttentionRules.taskAlerts(from: failed, to: failed, notifiedDeliveryIDs: &notified).isEmpty)
    }
}
