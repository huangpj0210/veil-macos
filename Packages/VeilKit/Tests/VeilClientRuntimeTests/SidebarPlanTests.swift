import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct SidebarPlanTests {
    private func project(_ id: String) -> VPProject {
        .with { $0.id = id; $0.name = id }
    }

    private func thread(_ id: String, project: String = "", group: VPThreadGroup = .inProgress, status: VPThreadStatus = .running,
                        pendingRequests: UInt32 = 0, pinned: Bool = false, title: String? = nil, updatedAtMs: Int64 = 0) -> VPThreadSummary {
        .with {
            $0.id = id
            $0.projectID = project
            $0.group = group
            $0.status = status
            $0.pendingRequests = pendingRequests
            $0.pinned = pinned
            $0.title = title ?? id
            $0.updatedAtMs = updatedAtMs
        }
    }

    @Test func attentionRowsAreNotRepeated() {
        let waiting = thread("t", project: "p", group: .needsYou, status: .waitingApproval, pendingRequests: 1)
        let plan = SidebarPlan(threads: [waiting], projects: [project("p")], query: "", filter: .all, expandedProjects: ["p"])
        #expect(plan.waiting.map(\.id) == ["t"])
        #expect(plan.projects["p"]?.rows.isEmpty == true)
        #expect(plan.recent.isEmpty)
        #expect(!plan.showsRecentSection)
    }

    @Test func expandedProjectsOwnOrdinaryRows() {
        let ordinary = thread("t", project: "p")
        let plan = SidebarPlan(threads: [ordinary], projects: [project("p")], query: "", filter: .all, expandedProjects: ["p"])
        #expect(plan.waiting.isEmpty)
        #expect(plan.projects["p"]?.rows.map(\.id) == ["t"])
        #expect(plan.recent.isEmpty)
        #expect(!plan.showsRecentSection)
    }

    @Test func collapsedProjectsLeaveOrdinaryRowsInRecent() {
        let ordinary = thread("t", project: "p")
        let plan = SidebarPlan(threads: [ordinary], projects: [project("p")], query: "", filter: .all, expandedProjects: [])
        #expect(plan.projects["p"]?.count == 1)
        #expect(plan.projects["p"]?.rows.isEmpty == true)
        #expect(plan.recent.map(\.id) == ["t"])
        #expect(plan.showsRecentSection)
    }

    @Test func scratchRowsStayInRecent() {
        let scratch = thread("scratch")
        let plan = SidebarPlan(threads: [scratch], projects: [project("p")], query: "", filter: .all, expandedProjects: ["p"])
        #expect(plan.projects["p"]?.rows.isEmpty == true)
        #expect(plan.recent.map(\.id) == ["scratch"])
    }

    @Test func searchCanUseTheDisplayedTitle() {
        let untitled = thread("t", title: "")
        let plan = SidebarPlan(threads: [untitled], projects: [], query: "untitled", filter: .all, expandedProjects: []) { thread in
            thread.title.isEmpty ? "Untitled" : thread.title
        }
        #expect(plan.visible.map(\.id) == ["t"])
    }
}
