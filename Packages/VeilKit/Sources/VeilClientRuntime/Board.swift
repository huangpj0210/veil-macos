import Foundation
import VeilProtocol

/// The task board's columns (MA-02), from the host-derived status only (§5.11).
public enum BoardColumn: String, CaseIterable, Identifiable, Sendable {
    case needsYou, inProgress, done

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
        switch thread.status {
        case .waitingApproval, .waitingAnswer, .waitingGate, .failed, .limited, .cannotRun, .interrupted, .waitingHandback: return .needsYou
        default: return .inProgress
        }
    }

    /// Cards of each column: work in motion before idle threads, then most
    /// recent first; finished work by completion time.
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
                let leftIdle = lhs.status == .idle, rightIdle = rhs.status == .idle
                if column == .inProgress, leftIdle != rightIdle { return !leftIdle }
                return (left, lhs.id) > (right, rhs.id)
            }
        }
        return columns
    }
}

extension VPThreadSummary {
    /// How long the current or latest turn ran; nil before any turn started.
    public func turnDuration(now: Date) -> Duration? {
        guard turnStartedAtMs > 0 else { return nil }
        let end = turnCompletedAtMs >= turnStartedAtMs ? turnCompletedAtMs : Int64((now.timeIntervalSince1970 * 1000).rounded())
        return .milliseconds(max(0, end - turnStartedAtMs))
    }
}
