import Foundation
import VeilProtocol

/// Preserve delivery warnings when a card changes lanes or its timeline is evicted.
/// Receipts contain decision metadata only, never the submitted answer.
public struct BoardReceipts {
    private var byThread: [String: [VPDecisionReceipt]] = [:]

    public init() {}

    public subscript(threadID: String) -> [VPDecisionReceipt]? { byThread[threadID] }

    public mutating func update(threadID: String, recent: [VPDecisionReceipt]) {
        let relevant = recent.contains { [.pending, .failed, .uncertain].contains($0.delivery) }
        byThread[threadID] = relevant ? recent : nil
    }

    public mutating func retainThreads(_ ids: Set<String>) {
        byThread = byThread.filter { ids.contains($0.key) }
    }
}

/// The optional activity list never contributes to the task lane counts.
public enum BoardActivity: Equatable, Sendable {
    case all
    /// Home's "All" covers every project and includes actionable chats.
    case needsYou

    public static func untrackedNeedsYou(in shell: ShellModel, projectID: String) -> Int {
        shell.threads.values.count { thread in
            (projectID.isEmpty || thread.projectID == projectID)
                && thread.taskID.isEmpty && shell.tasksByThreadID[thread.id] == nil
                && !TeamPlan.isChat(thread) && AttentionRules.needsYou(thread)
        }
    }

    public func rows(in shell: ShellModel, projectID: String) -> [VPThreadSummary] {
        var waiting: [(thread: VPThreadSummary, since: Int64)] = []
        var working: [VPThreadSummary] = []
        var idle: [VPThreadSummary] = []
        for thread in shell.threads.values where thread.lifecycle == .active {
            if self == .all {
                guard !TeamPlan.isChat(thread), projectID.isEmpty || thread.projectID == projectID else { continue }
            }
            if AttentionRules.needsYou(thread) {
                let since = AttentionRules.waitingSince(thread, task: shell.task(forThread: thread.id))
                waiting.append((thread, since))
            } else if self == .all {
                if thread.status == .idle {
                    idle.append(thread)
                } else {
                    working.append(thread)
                }
            }
        }
        waiting.sort { ($0.since, $0.thread.id) < ($1.since, $1.thread.id) }
        working.sort { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
        idle.sort { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
        return waiting.map(\.thread) + working + idle
    }
}

/// Status buckets used for thread activity and paginated history.
public enum BoardColumn: String, CaseIterable, Identifiable, Sendable {
    case needsYou, inProgress, idle, done

    public var id: String { rawValue }

    /// Where a thread goes; nil for threads the board does not show (later,
    /// archived, and team chats, which have a page of their own, MA-50).
    public static func of(_ thread: VPThreadSummary) -> BoardColumn? {
        guard !TeamPlan.isChat(thread) else { return nil }
        switch thread.lifecycle {
        case .done: return .done
        case .later, .archived: return nil
        default: break
        }
        if AttentionRules.needsYou(thread) { return .needsYou }
        return thread.status == .idle ? .idle : .inProgress
    }

    /// The shell reports counts, not individual request owners. Only offer
    /// navigation to a known ancestor, never a decision on the child's behalf.
    public static func requestAncestor(_ child: VPThreadSummary, threads: [String: VPThreadSummary]) -> VPThreadSummary? {
        guard child.pendingRequests == 0, child.lifecycle == .active,
              [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback].contains(child.status) else { return nil }
        var current = child
        var visited = Set([child.id])
        while current.pipelineTemplate.isEmpty, !current.parentThreadID.isEmpty,
              let parent = threads[current.parentThreadID], visited.insert(parent.id).inserted,
              parent.lifecycle == .active {
            if parent.pendingRequests > 0 { return parent }
            current = parent
        }
        return nil
    }

    /// Chat activity is a separate destination, never a fourth lane or a duplicate
    /// of delegated child threads. Prefer a conversation that needs a response.
    public static func activeChats(_ threads: some Sequence<VPThreadSummary>, project: String) -> [VPThreadSummary] {
        threads.filter {
            TeamPlan.isChat($0) && (project.isEmpty || $0.projectID == project)
                && $0.lifecycle != .archived && $0.lifecycle != .done && TeamPlan.presence(of: $0) != .idle
        }.sorted {
            let left = TeamPlan.presence(of: $0) == .needsYou ? 1 : 0
            let right = TeamPlan.presence(of: $1) == .needsYou ? 1 : 0
            return (left, $0.updatedAtMs, $0.id) > (right, $1.updatedAtMs, $1.id)
        }
    }

    /// Most recent first, finished work by completion time.
    public static func arrange(_ threads: [VPThreadSummary]) -> [BoardColumn: [VPThreadSummary]] {
        var columns: [BoardColumn: [VPThreadSummary]] = [:]
        var seen: Set<String> = []
        for thread in threads where seen.insert(thread.id).inserted {
            guard let column = of(thread) else { continue }
            columns[column, default: []].append(thread)
        }
        for (column, cards) in columns {
            columns[column] = cards.sorted { lhs, rhs in
                let left = column == .done ? lhs.turnCompletedAtMs : lhs.updatedAtMs
                let right = column == .done ? rhs.turnCompletedAtMs : rhs.updatedAtMs
                return (left, lhs.id) > (right, rhs.id)
            }
        }
        return columns
    }
}

extension VPThreadSummary {
    /// Tracking preserves a single ordinary, top-level work session.
    public var canTrackAsTask: Bool {
        lifecycle == .active && taskID.isEmpty && parentThreadID.isEmpty
            && pipelineTemplate.isEmpty && !TeamPlan.isChat(self)
    }

    /// How long the current or latest turn ran; nil before any turn started.
    public func turnDuration(now: Date) -> Duration? {
        guard turnStartedAtMs > 0 else { return nil }
        let end = turnCompletedAtMs >= turnStartedAtMs ? turnCompletedAtMs : Int64((now.timeIntervalSince1970 * 1000).rounded())
        return .milliseconds(max(0, end - turnStartedAtMs))
    }
}

/// Completed threads are paged independently of the live shell. A late page
/// must never overwrite a newer reload, even if the user returns to a project.
public struct BoardHistory {
    public private(set) var threads: [VPThreadSummary] = []
    public private(set) var next = ""
    public private(set) var loading = false
    public private(set) var failed = false
    private var project = ""
    private var generation = 0
    public init() {}

    public mutating func begin(project: String, more: Bool) -> (Int, VPThreadListRequest) {
        generation += 1
        if self.project != project {
            self.project = project
            threads = []
            next = ""
        }
        loading = true
        failed = false
        let cursor = more ? next : ""
        return (generation, .with {
            $0.group = .done
            $0.limit = 50
            $0.projectID = project
            $0.pageToken = cursor
        })
    }

    public mutating func finish(_ ticket: Int, request: VPThreadListRequest, response: VPThreadListResponse?) {
        guard ticket == generation, loading else { return }
        loading = false
        guard let response else {
            failed = true
            next = request.pageToken
            return
        }
        if request.pageToken.isEmpty { threads = [] }
        var ids = Set(threads.map(\.id))
        threads.append(contentsOf: response.threads.filter { ids.insert($0.id).inserted })
        next = response.nextPageToken == request.pageToken ? "" : response.nextPageToken
    }
}
