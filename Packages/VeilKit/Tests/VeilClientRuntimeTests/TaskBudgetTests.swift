import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

/// QA-07: Verifies client projection latency and shell snapshot wire-size budgets
/// with 200 threads and 100 active tasks.
@Suite struct TaskBudgetTests {
    private static func makeFixture() -> (shell: ShellModel, team: TeamModel, snapshotWithTasks: VPShellSnapshot, snapshotWithoutTasks: VPShellSnapshot) {
        let projects = (0..<5).map { i in
            VPProject.with {
                $0.id = "prj_\(i)"
                $0.name = "Project \(i)"
                $0.rootPath = "/tmp/project-\(i)"
                $0.isGitRepo = true
                $0.defaultBranch = "main"
            }
        }
        let members = (0..<8).map { i in
            VPTeamMember.with {
                $0.id = "mem_\(i)"
                $0.name = "Member \(i)"
                $0.duty = "Engineer \(i)"
            }
        }
        var team = TeamModel()
        team.apply(.with { $0.snapshot = .with { $0.members = members } })

        let threads: [VPThreadSummary] = (0..<200).map { i in
            .with {
                $0.id = "thr_\(String(format: "%04d", i))"
                $0.projectID = projects[i % projects.count].id
                $0.title = "Thread work item \(i)"
                $0.completionSummary = "Completed step \(i) cleanly."
                $0.status = i % 17 == 0 ? .waitingApproval : (i % 5 == 0 ? .running : .idle)
                $0.pendingRequests = i % 17 == 0 ? 1 : 0
                $0.group = i % 17 == 0 ? .needsYou : (i % 5 == 0 ? .inProgress : .unspecified)
                $0.lifecycle = .active
                $0.updatedAtMs = Int64(1_700_000_000_000 + i * 1_000)
                if i < 100 {
                    $0.taskID = "tsk_\(String(format: "%04d", i))"
                    $0.memberID = members[i % members.count].id
                }
            }
        }

        let stages: [VPTaskStage] = [.todo, .inProgress, .needsYou, .awaitingReview, .inProgress]
        let tasks: [VPTaskSummary] = (0..<100).map { i in
            let stage = stages[i % stages.count]
            return .with {
                $0.id = "tsk_\(String(format: "%04d", i))"
                $0.projectID = projects[i % projects.count].id
                $0.title = "Implement workflow task \(i)"
                $0.stage = stage
                $0.substate = stage == .needsYou ? .needsApproval : (stage == .inProgress ? .running : .unspecified)
                $0.threadID = stage == .todo ? "" : threads[i].id
                $0.roundCount = 1
                $0.branch = "veil/task-\(i)"
                $0.workspaceMode = .worktree
                $0.isGit = true
                $0.assignee = .with {
                    $0.kind = .member
                    $0.memberID = members[i % members.count].id
                    $0.memberName = members[i % members.count].name
                    $0.driver = "codex"
                    $0.model = "gpt-5"
                }
                $0.source = .with { $0.kind = .home }
                if stage == .awaitingReview {
                    $0.deliveredAtMs = Int64(1_700_000_100_000 + i * 1_000)
                    $0.currentDelivery = .with {
                        $0.id = "del_\(i)"
                        $0.roundNumber = 1
                        $0.evidenceLevel = .hostVerified
                        $0.changeStats = .with { $0.files = 3; $0.additions = 42; $0.deletions = 8 }
                    }
                }
                $0.createdAtMs = Int64(1_700_000_000_000 + i * 1_000)
                $0.startedAtMs = Int64(1_700_000_010_000 + i * 1_000)
                $0.updatedAtMs = Int64(1_700_000_200_000 + i * 1_000)
                if stage == .needsYou {
                    $0.blockedSinceMs = Int64(1_700_000_050_000 + i * 1_000)
                }
            }
        }

        let withoutTasks = VPShellSnapshot.with {
            $0.projects = projects
            $0.threads = threads
        }
        var withTasks = withoutTasks
        withTasks.tasks = tasks

        var shell = ShellModel()
        shell.apply(.with { $0.snapshot = withTasks }, seq: 1)
        return (shell, team, withTasks, withoutTasks)
    }

    @Test func hundredActiveTasksAddAtMost64KBToShellSnapshot() throws {
        let fixture = Self.makeFixture()
        let baseSize = try fixture.snapshotWithoutTasks.serializedData().count
        let fullSize = try fixture.snapshotWithTasks.serializedData().count
        let deltaBytes = fullSize - baseSize
        #expect(deltaBytes <= 64 * 1024, "Expected 100 active tasks <= 64 KB, got \(deltaBytes) bytes")
    }

    @Test func homePlanAndTaskPlanRecomputeWithinLatencyBudget() {
        let fixture = Self.makeFixture()
        let filter = TaskBoardFilter()
        // Warm up caches/allocations.
        var previousHome = HomePlan.build(shell: fixture.shell, team: fixture.team)
        _ = TaskPlan.build(activeTasks: Array(fixture.shell.tasks.values), terminalTasks: [], filter: filter)

        let iterations = 40
        var homeDurationsMs: [Double] = []
        var taskDurationsMs: [Double] = []
        homeDurationsMs.reserveCapacity(iterations)
        taskDurationsMs.reserveCapacity(iterations)

        for _ in 0..<iterations {
            let t0 = ContinuousClock.now
            previousHome = HomePlan.build(shell: fixture.shell, team: fixture.team, previous: previousHome)
            let dHome = t0.duration(to: .now)
            homeDurationsMs.append(Double(dHome.components.seconds) * 1_000 + Double(dHome.components.attoseconds) / 1e15)

            let t1 = ContinuousClock.now
            let plan = TaskPlan.build(activeTasks: Array(fixture.shell.tasks.values), terminalTasks: [], filter: filter)
            let dTask = t1.duration(to: .now)
            let count = plan.columns.values.reduce(0) { $0 + $1.count }
            #expect(count == 100)
            taskDurationsMs.append(Double(dTask.components.seconds) * 1_000 + Double(dTask.components.attoseconds) / 1e15)
        }

        let p95Index = Int(Double(iterations - 1) * 0.95)
        let homeP95 = homeDurationsMs.sorted()[p95Index]
        let taskP95 = taskDurationsMs.sorted()[p95Index]
        // QA-07: p95 recomputation budget for 200 threads + 100 active tasks is <= 2 ms.
        #expect(homeP95 < 2.0, "HomePlan p95 was \(homeP95) ms")
        #expect(taskP95 < 2.0, "TaskPlan p95 was \(taskP95) ms")
    }
}
