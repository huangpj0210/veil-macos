import Foundation
import VeilProtocol

/// The five columns of the Board Tasks view (RT-06, MA-81).
public enum TaskBoardColumn: String, CaseIterable, Identifiable, Sendable {
    case todo
    case inProgress
    case needsYou
    case awaitingReview
    case done

    public var id: String { rawValue }

    public static func of(_ task: VPTaskSummary) -> TaskBoardColumn? {
        guard !task.archived else { return nil }
        switch task.stage {
        case .todo: return .todo
        case .inProgress: return .inProgress
        case .needsYou: return .needsYou
        case .awaitingReview: return .awaitingReview
        case .done: return .done
        case .cancelled, .unspecified, .UNRECOGNIZED: return nil
        }
    }
}

/// Filter criteria for the Board Tasks view (MA-83).
public struct TaskBoardFilter: Equatable, Sendable {
    public var projectID: String
    /// Empty = all, `"member:<id>"` = specific member, `"agent:<instanceID>"` = specific agent.
    public var assigneeFilter: String
    public var query: String

    public init(projectID: String = "", assigneeFilter: String = "", query: String = "") {
        self.projectID = projectID
        self.assigneeFilter = assigneeFilter
        self.query = query
    }

    public func matches(_ task: VPTaskSummary) -> Bool {
        if !projectID.isEmpty, task.projectID != projectID { return false }
        if !assigneeFilter.isEmpty {
            if assigneeFilter.hasPrefix("member:") {
                let targetID = String(assigneeFilter.dropFirst("member:".count))
                guard task.hasAssignee, task.assignee.kind == .member, task.assignee.memberID == targetID else { return false }
            } else if assigneeFilter.hasPrefix("agent:") {
                let targetID = String(assigneeFilter.dropFirst("agent:".count))
                guard task.hasAssignee, task.assignee.kind == .agent, task.assignee.selection.instanceID == targetID else { return false }
            }
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            if !task.title.localizedCaseInsensitiveContains(needle) { return false }
        }
        return true
    }
}

/// Responsive layout calculation for the 5-column Task Board (MA-85).
/// Minimum column width is 196; collapses `done` then `todo` to 44px strips so 960×600 never scrolls horizontally.
public struct TaskBoardLayout: Equatable, Sendable {
    public static let minColumnWidth: CGFloat = 196
    public static let collapsedStripWidth: CGFloat = 44
    public static let columnGap: CGFloat = 10
    public static let gutter: CGFloat = 14
    public static let sideBySideDetailMinWidth: CGFloat = 1140

    public let collapsedColumns: Set<TaskBoardColumn>
    public let showsSideBySideDetail: Bool
    public let requiresHorizontalScroll: Bool

    public static func compute(
        availableWidth: CGFloat,
        hasSelectedDetail: Bool = false,
        detailWidth: CGFloat = 420
    ) -> TaskBoardLayout {
        let sideBySide = hasSelectedDetail && availableWidth >= sideBySideDetailMinWidth
        let boardWidth = sideBySide ? max(0, availableWidth - detailWidth) : availableWidth
        let inner = max(0, boardWidth - 2 * gutter)
        let gaps = CGFloat(TaskBoardColumn.allCases.count - 1) * columnGap

        func fits(collapsed: Set<TaskBoardColumn>) -> Bool {
            let expandedCount = CGFloat(TaskBoardColumn.allCases.count - collapsed.count)
            let collapsedCount = CGFloat(collapsed.count)
            let needed = expandedCount * minColumnWidth + collapsedCount * collapsedStripWidth + gaps
            return needed <= inner + 0.5
        }

        if fits(collapsed: []) {
            return TaskBoardLayout(collapsedColumns: [], showsSideBySideDetail: sideBySide, requiresHorizontalScroll: false)
        }
        if fits(collapsed: [.done]) {
            return TaskBoardLayout(collapsedColumns: [.done], showsSideBySideDetail: sideBySide, requiresHorizontalScroll: false)
        }
        if fits(collapsed: [.done, .todo]) {
            return TaskBoardLayout(collapsedColumns: [.done, .todo], showsSideBySideDetail: sideBySide, requiresHorizontalScroll: false)
        }
        return TaskBoardLayout(collapsedColumns: [.done, .todo], showsSideBySideDetail: sideBySide, requiresHorizontalScroll: true)
    }
}

/// Pure view-model planner for the Board Tasks view (RT-06, MA-65, MA-81 ~ MA-85).
public struct TaskPlan: Equatable, Sendable {
    public let columns: [TaskBoardColumn: [VPTaskSummary]]
    public let cancelled: [VPTaskSummary]
    public let subtasksByParent: [String: [VPTaskSummary]]

    public func tasks(in column: TaskBoardColumn) -> [VPTaskSummary] {
        columns[column] ?? []
    }

    public static func build(
        activeTasks: [VPTaskSummary],
        terminalTasks: [VPTaskSummary],
        filter: TaskBoardFilter = TaskBoardFilter()
    ) -> TaskPlan {
        var merged: [String: VPTaskSummary] = [:]
        for task in terminalTasks where !task.archived { merged[task.id] = task }
        for task in activeTasks where !task.archived { merged[task.id] = task }

        var subtasksByParent: [String: [VPTaskSummary]] = [:]
        for task in merged.values where !task.parentTaskID.isEmpty {
            subtasksByParent[task.parentTaskID, default: []].append(task)
        }
        for (parentID, children) in subtasksByParent {
            subtasksByParent[parentID] = children.sorted { ($0.createdAtMs, $0.id) < ($1.createdAtMs, $1.id) }
        }

        var buckets: [TaskBoardColumn: [VPTaskSummary]] = [:]
        var cancelled: [VPTaskSummary] = []

        for task in merged.values {
            guard filter.matches(task) else { continue }
            // MA-65: fold subtasks under their parent card when the parent task is present on the board.
            if !task.parentTaskID.isEmpty, merged[task.parentTaskID] != nil,
               task.stage != .needsYou && task.stage != .awaitingReview {
                continue
            }
            if task.stage == .cancelled {
                cancelled.append(task)
            } else if let col = TaskBoardColumn.of(task) {
                buckets[col, default: []].append(task)
            }
        }

        // Exact sorting per doc 06 §4.5:
        buckets[.todo] = (buckets[.todo] ?? []).sorted { ($0.createdAtMs, $0.id) > ($1.createdAtMs, $1.id) }
        buckets[.inProgress] = (buckets[.inProgress] ?? []).sorted {
            let l = $0.startedAtMs > 0 ? $0.startedAtMs : $0.createdAtMs
            let r = $1.startedAtMs > 0 ? $1.startedAtMs : $1.createdAtMs
            return (l, $0.id) < (r, $1.id)
        }
        buckets[.needsYou] = (buckets[.needsYou] ?? []).sorted {
            let l = $0.blockedSinceMs > 0 ? $0.blockedSinceMs : $0.updatedAtMs
            let r = $1.blockedSinceMs > 0 ? $1.blockedSinceMs : $1.updatedAtMs
            return (l, $0.id) < (r, $1.id)
        }
        buckets[.awaitingReview] = (buckets[.awaitingReview] ?? []).sorted {
            let l = $0.deliveredAtMs > 0 ? $0.deliveredAtMs : $0.updatedAtMs
            let r = $1.deliveredAtMs > 0 ? $1.deliveredAtMs : $1.updatedAtMs
            return (l, $0.id) < (r, $1.id)
        }
        buckets[.done] = (buckets[.done] ?? []).sorted {
            let l = $0.completedAtMs > 0 ? $0.completedAtMs : $0.updatedAtMs
            let r = $1.completedAtMs > 0 ? $1.completedAtMs : $1.updatedAtMs
            return (l, $0.id) > (r, $1.id)
        }
        cancelled.sort { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }

        return TaskPlan(columns: buckets, cancelled: cancelled, subtasksByParent: subtasksByParent)
    }
}
