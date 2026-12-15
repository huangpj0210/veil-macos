import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct AttentionOverlayTests {
    @Test func forwardedBudgetDecisionShowsOnlyTheChatAndDoesNotAnnounceCompletion() {
        var shell = ShellModel()
        shell.threads["group"] = .with { $0.id = "group"; $0.chatKind = .group }
        shell.threads["child"] = .with {
            $0.id = "child"
            $0.parentThreadID = "group"
            $0.status = .running
        }
        let before = shell
        shell.threads["group"]?.pendingRequests = 1
        shell.threads["group"]?.status = .waitingApproval
        shell.threads["child"]?.weakAttention = true
        shell.threads["child"]?.status = .waitingApproval
        shell.threads["child"]?.turnCompletedAtMs = 123
        let plan = AttentionOverlayPlan.build(shell: shell, activeThreadID: nil)
        #expect(plan.needsAttention.map(\.threadID) == ["group"])
        #expect(plan.recentFinished.isEmpty)
        #expect(AttentionRules.finishedTurns(from: before, to: shell).isEmpty)
        #expect(AttentionOverlayPlan.build(shell: shell, activeThreadID: "group").isEmpty)
        shell.threads["child"]?.status = .idle
        #expect(AttentionRules.finishedTurns(from: before, to: shell).map(\.id) == ["child"])
    }

    @Test func buildExcludesActiveAndDismissedThreadsAndPrioritizesNeedsAttention() {
        var shell = ShellModel()
        shell.projects["prj_1"] = .with {
            $0.id = "prj_1"
            $0.name = "Veil"
        }
        shell.threads["thr_active"] = .with {
            $0.id = "thr_active"
            $0.projectID = "prj_1"
            $0.title = "Active"
            $0.group = .needsYou
            $0.status = .waitingApproval
            $0.pendingRequests = 2
            $0.updatedAtMs = 500
        }
        shell.threads["thr_dismissed"] = .with {
            $0.id = "thr_dismissed"
            $0.projectID = "prj_1"
            $0.title = "Dismissed"
            $0.group = .needsYou
            $0.status = .waitingAnswer
            $0.pendingRequests = 1
            $0.updatedAtMs = 400
        }
        shell.threads["thr_wait"] = .with {
            $0.id = "thr_wait"
            $0.projectID = "prj_1"
            $0.title = "Approve migration"
            $0.group = .needsYou
            $0.status = .waitingApproval
            $0.pendingRequests = 1
            $0.updatedAtMs = 300
        }
        shell.threads["thr_run"] = .with {
            $0.id = "thr_run"
            $0.projectID = "prj_1"
            $0.title = "Run tests"
            $0.group = .inProgress
            $0.status = .running
            $0.updatedAtMs = 200
        }
        shell.threads["thr_done"] = .with {
            $0.id = "thr_done"
            $0.projectID = "prj_1"
            $0.title = "Refactor complete"
            $0.group = .done
            $0.status = .idle
            $0.turnCompletedAtMs = 150
            $0.updatedAtMs = 150
        }

        let plan = AttentionOverlayPlan.build(
            shell: shell,
            activeThreadID: "thr_active",
            dismissedThreadIDs: ["thr_dismissed"]
        )

        #expect(plan.badgeCount == 1)
        #expect(plan.needsAttention.map(\.threadID) == ["thr_wait"])
        #expect(plan.needsAttention.first?.projectName == "Veil")
        #expect(plan.needsAttention.first?.kind == .waitingApproval)
        #expect(plan.running.map(\.threadID) == ["thr_run"])
        #expect(plan.recentFinished.map(\.threadID) == ["thr_done"])

        let compact = plan.compactItems(limit: 2)
        #expect(compact.map(\.threadID) == ["thr_wait", "thr_run"])
    }
}
