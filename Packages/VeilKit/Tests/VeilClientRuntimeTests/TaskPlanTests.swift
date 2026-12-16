import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct TaskPlanTests {
    private func task(
        _ id: String,
        stage: VPTaskStage,
        project: String = "prj_1",
        memberID: String = "",
        parentID: String = "",
        created: Int64 = 100,
        started: Int64 = 100,
        delivered: Int64 = 100,
        blocked: Int64 = 100,
        completed: Int64 = 100
    ) -> VPTaskSummary {
        .with {
            $0.id = id
            $0.title = "Task \(id)"
            $0.stage = stage
            $0.projectID = project
            $0.parentTaskID = parentID
            $0.createdAtMs = created
            $0.startedAtMs = started
            $0.deliveredAtMs = delivered
            $0.blockedSinceMs = blocked
            $0.completedAtMs = completed
            $0.updatedAtMs = completed
            if !memberID.isEmpty {
                $0.assignee = .with { $0.kind = .member; $0.memberID = memberID; $0.memberName = "Alex" }
            }
        }
    }

    @Test func sortsColumnsFoldsSubtasksAndSeparatesCancelled() {
        let active = [
            task("todo_old", stage: .todo, created: 10),
            task("todo_new", stage: .todo, created: 30),
            task("prog_late", stage: .inProgress, started: 200),
            task("prog_early", stage: .inProgress, started: 50),
            task("sub_prog", stage: .inProgress, parentID: "prog_early", started: 60),
            task("need_new", stage: .needsYou, blocked: 200),
            task("need_old", stage: .needsYou, blocked: 50),
            task("rev_late", stage: .awaitingReview, delivered: 200),
            task("rev_early", stage: .awaitingReview, delivered: 50),
        ]
        let terminal = [
            task("done_old", stage: .done, completed: 100),
            task("done_new", stage: .done, completed: 500),
            task("cancel_1", stage: .cancelled, completed: 400),
        ]

        let plan = TaskPlan.build(activeTasks: active, terminalTasks: terminal)
        #expect(plan.tasks(in: .todo).map(\.id) == ["todo_new", "todo_old"])
        // Subtask `sub_prog` folds under `prog_early` instead of cluttering the top-level column.
        #expect(plan.tasks(in: .inProgress).map(\.id) == ["prog_early", "prog_late"])
        #expect(plan.subtasksByParent["prog_early"]?.map(\.id) == ["sub_prog"])
        #expect(plan.tasks(in: .needsYou).map(\.id) == ["need_old", "need_new"])
        #expect(plan.tasks(in: .awaitingReview).map(\.id) == ["rev_early", "rev_late"])
        #expect(plan.tasks(in: .done).map(\.id) == ["done_new", "done_old"])
        #expect(plan.cancelled.map(\.id) == ["cancel_1"])

        // Filter by member & title search.
        let filtered = TaskPlan.build(
            activeTasks: [task("m1", stage: .todo, memberID: "mem_1"), task("m2", stage: .todo, memberID: "mem_2")],
            terminalTasks: [],
            filter: TaskBoardFilter(assigneeFilter: "member:mem_1", query: "m1")
        )
        #expect(filtered.tasks(in: .todo).map(\.id) == ["m1"])
    }

    @Test func responsiveCollapseAvoidsHorizontalScrollAtMinimumWindowWidth() {
        // 960px window minus 52px rail = 908px available width: collapses done -> fits cleanly with no horizontal scroll!
        let minWin = TaskBoardLayout.compute(availableWidth: 908)
        #expect(!minWin.requiresHorizontalScroll)
        #expect(minWin.collapsedColumns == [.done])
        #expect(!minWin.showsSideBySideDetail)

        // Even narrower (e.g. 760px): collapses both done and todo -> still no horizontal scroll!
        let tight = TaskBoardLayout.compute(availableWidth: 760)
        #expect(!tight.requiresHorizontalScroll)
        #expect(tight.collapsedColumns == [.done, .todo])

        // Wide window (1280px): all 5 columns expanded and side-by-side detail supported!
        let wide = TaskBoardLayout.compute(availableWidth: 1280, hasSelectedDetail: true)
        #expect(wide.showsSideBySideDetail)
        #expect(!wide.requiresHorizontalScroll)
    }
}
