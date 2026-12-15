import Foundation
import VeilProtocol

/// The sidebar filter shared by the Mac thread list.
public enum SidebarFilter: String, CaseIterable, Sendable {
    case all, needsYou, running
}

/// The thread rows of the Mac sidebar. Attention rows take priority; rows in
/// expanded projects come next; everything else remains in Recent, so one
/// thread never appears in two sections at once.
public struct SidebarPlan: Sendable, Equatable {
    public var visible: [VPThreadSummary] = []
    public var waiting: [VPThreadSummary] = []

    public struct ProjectRows: Sendable, Equatable {
        public var count = 0
        public var rows: [VPThreadSummary] = []

        public init() {}

        public init(count: Int, rows: [VPThreadSummary]) {
            self.count = count
            self.rows = rows
        }
    }

    public var projects: [String: ProjectRows] = [:]
    public var recent: [VPThreadSummary] = []

    public init() {}

    public init(threads: [VPThreadSummary], projects: [VPProject], query: String, filter: SidebarFilter, expandedProjects: Set<String>, searchMatches: Set<String> = [], title: (VPThreadSummary) -> String = { $0.title }) {
        let needle = query.trimmingCharacters(in: .whitespaces)
        // Team chats have a page of their own (MA-50).
        visible = threads
            .filter { !TeamPlan.isChat($0) }
            .filter { $0.pipelineTemplate.isEmpty && !$0.roleID.isEmpty && !$0.parentThreadID.isEmpty ? !needle.isEmpty || filter != .all || $0.pinned : true }
            .filter { thread in
                switch filter {
                case .all: true
                case .needsYou: thread.group == .needsYou || thread.pendingRequests > 0
                case .running: [.starting, .running, .queued, .preparing, .waitingApproval, .waitingAnswer].contains(thread.status)
                }
            }
            .filter { needle.isEmpty || searchMatches.contains($0.id) || title($0).localizedCaseInsensitiveContains(needle) || $0.branch.localizedCaseInsensitiveContains(needle) }
            .sorted { ($0.pinned ? 1 : 0, $0.updatedAtMs, $0.id) > ($1.pinned ? 1 : 0, $1.updatedAtMs, $1.id) }

        waiting = visible.filter { $0.group == .needsYou || ($0.pinned && $0.pendingRequests > 0) }
        let waitingIDs = Set(waiting.map(\.id))

        for project in projects {
            let threads = visible.filter { $0.projectID == project.id && !waitingIDs.contains($0.id) }
            self.projects[project.id] = ProjectRows(count: threads.count, rows: expandedProjects.contains(project.id) ? threads : [])
        }

        let expandedThreadIDs = Set(self.projects.values.flatMap(\.rows).map(\.id))
        let shownElsewhere = waitingIDs.union(expandedThreadIDs)
        recent = visible.filter { !shownElsewhere.contains($0.id) }
    }

    /// Recent only disappears when every matching row already has a home above it.
    public var showsRecentSection: Bool { !recent.isEmpty || visible.isEmpty }
}
