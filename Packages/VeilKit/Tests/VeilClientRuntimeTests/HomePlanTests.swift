import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct HomePlanTests {
    private func thread(
        _ id: String,
        status: VPThreadStatus = .idle,
        lifecycle: VPThreadLifecycle = .active,
        updated: Int64 = 100,
        taskID: String = "",
        parentID: String = "",
        chatKind: VPTeamChatKind = .unspecified,
        pending: UInt32 = 0
    ) -> VPThreadSummary {
        .with {
            $0.id = id
            $0.title = "Thread \(id)"
            $0.status = status
            $0.lifecycle = lifecycle
            $0.updatedAtMs = updated
            $0.taskID = taskID
            $0.parentThreadID = parentID
            $0.chatKind = chatKind
            $0.pendingRequests = pending
        }
    }

    private func task(
        _ id: String,
        stage: VPTaskStage,
        threadID: String = "",
        created: Int64 = 100,
        started: Int64 = 100,
        delivered: Int64 = 100,
        blocked: Int64 = 100
    ) -> VPTaskSummary {
        .with {
            $0.id = id
            $0.title = "Task \(id)"
            $0.stage = stage
            $0.threadID = threadID
            $0.createdAtMs = created
            $0.startedAtMs = started
            $0.deliveredAtMs = delivered
            $0.blockedSinceMs = blocked
            $0.updatedAtMs = delivered
        }
    }

    @Test func deduplicatesCapsAndSortsAllFourSections() {
        var shell = ShellModel()
        let threads = [
            thread("t_wait_old", status: .waitingApproval, updated: 10, pending: 1),
            thread("t_wait_mid", status: .failed, updated: 20),
            thread("t_wait_new", status: .waitingAnswer, updated: 30, pending: 1),
            thread("t_wait_4th", status: .waitingGate, updated: 40, pending: 1),
            thread("t_plain_1", status: .idle, updated: 500),
            thread("t_plain_2", status: .idle, updated: 400),
            thread("t_chat", status: .idle, updated: 999, chatKind: .group), // excluded from continueWorking
            thread("t_child", status: .idle, updated: 998, parentID: "t_plain_1"), // excluded from continueWorking
            thread("t_task_bound", status: .idle, updated: 997, taskID: "tsk_rev1"), // excluded from continueWorking
        ]
        let tasks = [
            task("tsk_rev1", stage: .awaitingReview, threadID: "t_task_bound", delivered: 200),
            task("tsk_rev0", stage: .awaitingReview, threadID: "t_r0", delivered: 100),
            task("tsk_rev2", stage: .awaitingReview, threadID: "t_r2", delivered: 300),
            task("tsk_rev3", stage: .awaitingReview, threadID: "t_r3", delivered: 400),
            task("tsk_prog1", stage: .inProgress, threadID: "t_p1", started: 50),
            task("tsk_prog2", stage: .inProgress, threadID: "t_p2", started: 150),
        ]
        shell.apply(.with {
            $0.snapshot = .with {
                $0.threads = threads
                $0.tasks = tasks
                $0.counts = .with { $0.needsYou = 4 }
            }
        }, seq: 1)

        let plan = HomePlan.build(shell: shell, team: TeamModel())
        #expect(plan.needsYouTotal == 4)
        #expect(plan.awaitingReviewTotal == 4)
        #expect(plan.inProgressTotal == 2)
        // Needs You: capped to 3, oldest first.
        #expect(plan.needsYou.map(\.id) == ["t_wait_old", "t_wait_mid", "t_wait_new"])
        // Awaiting Review: capped to 3, earliest delivery first.
        #expect(plan.awaitingReview.map(\.id) == ["tsk_rev0", "tsk_rev1", "tsk_rev2"])
        // Continue Working: ordinary top-level non-chat non-task threads only, newest first.
        #expect(plan.continueWorking.map(\.id) == ["t_plain_1", "t_plain_2"])
        // In Progress: earliest started first.
        #expect(plan.inProgress.map(\.id) == ["tsk_prog1", "tsk_prog2"])
    }

    @Test func backgroundUpdatesKeepExistingRowsInStableRelativeOrder() {
        var shell = ShellModel()
        shell.apply(.with {
            $0.snapshot = .with {
                $0.tasks = [
                    task("a", stage: .awaitingReview, delivered: 200),
                    task("b", stage: .awaitingReview, delivered: 300),
                ]
            }
        }, seq: 1)
        let first = HomePlan.build(shell: shell, team: TeamModel())
        #expect(first.awaitingReview.map(\.id) == ["a", "b"])

        // A task with an even earlier timestamp arrives in background; existing rows must NOT shift!
        shell.apply(.with {
            $0.delta = .with {
                $0.tasks = [task("urgent_new", stage: .awaitingReview, delivered: 50)]
            }
        }, seq: 2)
        let second = HomePlan.build(shell: shell, team: TeamModel(), previous: first)
        #expect(second.awaitingReview.map(\.id) == ["a", "b", "urgent_new"])
    }

    @Test func guideDistinguishesAgentSetupFromChoosingAMember() {
        var team = TeamModel()
        var shell = ShellModel()
        shell.threads = ["plain": thread("plain")]
        shell.providers["demo"] = .with { $0.state = .ready; $0.capabilities.isSynthetic = true }
        func step() -> HomePlan.MemberGuide { HomePlan.build(shell: shell, team: team).memberGuide }
        #expect(step() == .loading)
        shell.hasSnapshot = true
        #expect(step() == .loading)
        team.apply(.with { $0.snapshot = .init() })
        #expect(step() == .setUpAgent)
        shell.providers["real"] = .with { $0.state = .updateAvailable }
        #expect(step() == .createMember)
        team.apply(.with { $0.delta.members = [.with { $0.id = "m" }] })
        #expect(step() == .chooseMember)
    }

    @Test func guideFollowsActualDeliveriesEvenOutsideTheVisibleRows() {
        var shell = ShellModel()
        shell.hasSnapshot = true
        var team = TeamModel()
        team.apply(.with { $0.snapshot.members = [.with { $0.id = "m" }] })
        func step() -> HomePlan.MemberGuide { HomePlan.build(shell: shell, team: team).memberGuide }
        func assigned(_ id: String, _ stage: VPTaskStage) -> VPTaskSummary {
            var item = task(id, stage: stage)
            item.assignee = .with { $0.kind = .member; $0.memberID = "m" }
            return item
        }
        for n in 0..<4 {
            let id = "agent-\(n)"
            shell.tasks[id] = task(id, stage: .awaitingReview, delivered: Int64(n + 1))
        }
        shell.tasks["todo"] = assigned("todo", .todo)
        shell.tasks["done"] = assigned("done", .done)
        shell.tasks["child"] = assigned("child", .awaitingReview)
        shell.tasks["child"]?.parentTaskID = "parent"
        shell.tasks["archived"] = assigned("archived", .awaitingReview)
        shell.tasks["archived"]?.archived = true
        #expect(step() == .chooseMember)
        let running = assigned("running", .inProgress)
        let blocked = assigned("blocked", .needsYou)
        let delivery = assigned("delivery", .awaitingReview)
        shell.tasks[running.id] = running
        #expect(step() == .followUp(running))
        shell.tasks[blocked.id] = blocked
        #expect(step() == .followUp(blocked))
        shell.tasks[delivery.id] = delivery
        #expect(step() == .followUp(delivery))
        shell.tasks[delivery.id] = nil
        #expect(step() == .followUp(blocked))
    }
}
