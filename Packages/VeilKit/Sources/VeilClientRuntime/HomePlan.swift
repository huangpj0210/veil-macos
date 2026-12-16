import Foundation
import VeilProtocol

/// Pure view-model planner for the Home page (RT-05, MAC-22 ~ MAC-29).
public struct HomePlan: Equatable, Sendable {
    public struct NeedsYouItem: Identifiable, Equatable, Sendable {
        public let id: String
        public let thread: VPThreadSummary
        public let task: VPTaskSummary?
        public let waitingSinceMs: Int64
    }

    public let needsYouTotal: Int
    public let awaitingReviewTotal: Int
    public let inProgressTotal: Int

    public let needsYou: [NeedsYouItem]
    public let awaitingReview: [VPTaskSummary]
    public let continueWorking: [VPThreadSummary]
    public let inProgress: [VPTaskSummary]

    public enum MemberGuide: Equatable, Sendable {
        case loading, setUpAgent, createMember, chooseMember
        case followUp(VPTaskSummary)
    }

    public let memberGuide: MemberGuide

    public var isAllIdle: Bool {
        needsYouTotal == 0 && awaitingReviewTotal == 0 && inProgressTotal == 0
            && needsYou.isEmpty && awaitingReview.isEmpty && continueWorking.isEmpty && inProgress.isEmpty
    }

    public static let needsYouCap = 3
    public static let awaitingReviewCap = 3
    public static let continueWorkingCap = 5
    public static let inProgressCap = 3

    /// Builds the four deduplicated, capped, stable-ordered Home sections from `ShellModel` and `TeamModel`.
    /// Passing `previous` preserves the relative order of already-visible rows so background updates
    /// never shift rows under the user's pointer (MAC-28, RT-05).
    public static func build(
        shell: ShellModel,
        team: TeamModel,
        previous: HomePlan? = nil
    ) -> HomePlan {
        var needsYouPicker = StableTopK<NeedsYouItem>(
            limit: needsYouCap,
            previousIDs: previous?.needsYou.map(\.id)
        )
        var continueWorkingPicker = StableTopK<VPThreadSummary>(
            limit: continueWorkingCap,
            previousIDs: previous?.continueWorking.map(\.id)
        )

        var needsYouCount = 0
        var claimedThreadIDs = Set<String>()

        // Single pass over threads: partition active threads into Needs You (1) and Continue Working (3).
        // Needs You and Continue Working are mutually exclusive because Continue Working excludes all Needs You threads.
        for thread in shell.threads.values {
            guard thread.lifecycle == .active else { continue }
            if AttentionRules.needsYou(thread) {
                needsYouCount += 1
                claimedThreadIDs.insert(thread.id)

                if let prevIndex = needsYouPicker.previousIndex(for: thread.id) {
                    let task = shell.task(forThread: thread.id)
                    let item = NeedsYouItem(
                        id: thread.id,
                        thread: thread,
                        task: task,
                        waitingSinceMs: AttentionRules.waitingSince(thread, task: task)
                    )
                    needsYouPicker.recordPrevious(item, at: prevIndex)
                } else if needsYouPicker.needsMoreCandidates {
                    let task = shell.task(forThread: thread.id)
                    let item = NeedsYouItem(
                        id: thread.id,
                        thread: thread,
                        task: task,
                        waitingSinceMs: AttentionRules.waitingSince(thread, task: task)
                    )
                    needsYouPicker.considerNew(item) { lhs, rhs in
                        (lhs.waitingSinceMs, lhs.id) < (rhs.waitingSinceMs, rhs.id)
                    }
                }
            } else if thread.taskID.isEmpty
                && thread.parentThreadID.isEmpty
                && !TeamPlan.isChat(thread)
            {
                continueWorkingPicker.consider(thread, id: thread.id) { lhs, rhs in
                    (lhs.updatedAtMs, lhs.id) > (rhs.updatedAtMs, rhs.id)
                }
            }
        }

        var awaitingReviewPicker = StableTopK<VPTaskSummary>(
            limit: awaitingReviewCap,
            previousIDs: previous?.awaitingReview.map(\.id)
        )
        var inProgressPicker = StableTopK<VPTaskSummary>(
            limit: inProgressCap,
            previousIDs: previous?.inProgress.map(\.id)
        )

        var awaitingReviewTotal = 0
        var inProgressTotal = 0
        var guidedTask: VPTaskSummary?
        let hasClaimedThreads = !claimedThreadIDs.isEmpty

        // Single pass over tasks: partition active tasks into Awaiting Review (2) and In Progress (4).
        for task in shell.tasks.values {
            guard !task.archived else { continue }
            // Only dispatched top-level member work advances the guide. Ordinary threads,
            // saved todos and automatic subtask returns don't imply a human handoff.
            if task.parentTaskID.isEmpty, task.assignee.kind == .member,
               let rank = guideRank(task),
               guidedTask.flatMap(guideRank).map({ rank < $0 }) ?? true {
                guidedTask = task
            }
            switch task.stage {
            case .awaitingReview:
                awaitingReviewTotal += 1
                if !hasClaimedThreads || task.threadID.isEmpty || !claimedThreadIDs.contains(task.threadID) {
                    awaitingReviewPicker.consider(task, id: task.id) { lhs, rhs in
                        let lTime = lhs.deliveredAtMs > 0 ? lhs.deliveredAtMs : lhs.updatedAtMs
                        let rTime = rhs.deliveredAtMs > 0 ? rhs.deliveredAtMs : rhs.updatedAtMs
                        return (lTime, lhs.id) < (rTime, rhs.id)
                    }
                }
            case .inProgress:
                inProgressTotal += 1
                if !hasClaimedThreads || task.threadID.isEmpty || !claimedThreadIDs.contains(task.threadID) {
                    inProgressPicker.consider(task, id: task.id) { lhs, rhs in
                        let lTime = lhs.startedAtMs > 0 ? lhs.startedAtMs : lhs.createdAtMs
                        let rTime = rhs.startedAtMs > 0 ? rhs.startedAtMs : rhs.createdAtMs
                        return (lTime, lhs.id) < (rTime, rhs.id)
                    }
                }
            default:
                break
            }
        }

        let guide: MemberGuide
        if !shell.hasSnapshot {
            guide = .loading
        } else if let guidedTask {
            guide = .followUp(guidedTask)
        } else if !team.hasSnapshot {
            guide = .loading
        } else if !team.membersByID.isEmpty {
            guide = .chooseMember
        } else if shell.providers.values.contains(where: { !$0.isSynthetic && $0.isReady }) {
            guide = .createMember
        } else {
            guide = .setUpAgent
        }

        return HomePlan(
            needsYouTotal: max(Int(shell.counts.needsYou), needsYouCount),
            awaitingReviewTotal: awaitingReviewTotal,
            inProgressTotal: inProgressTotal,
            needsYou: needsYouPicker.finish(),
            awaitingReview: awaitingReviewPicker.finish(),
            continueWorking: continueWorkingPicker.finish(),
            inProgress: inProgressPicker.finish(),
            memberGuide: guide
        )
    }

    private static func guideRank(_ task: VPTaskSummary) -> (Int, Int64, String)? {
        switch task.stage {
        case .awaitingReview: (0, task.deliveredAtMs, task.id)
        case .needsYou: (1, task.blockedSinceMs, task.id)
        case .inProgress: (2, task.startedAtMs, task.id)
        default: nil
        }
    }

    /// Streaming top-K selector that preserves the relative order of items already visible in
    /// `previousIDs` and fills remaining slots with the best new candidates without full sorting
    /// or building a dictionary over all candidates.
    private struct StableTopK<T> {
        private let limit: Int
        private let previousIDs: [String]
        private var matchedPrevious: [T?]
        private var matchedCount: Int = 0
        private var topNew: [T] = []

        init(limit: Int, previousIDs: [String]?) {
            self.limit = limit
            if let previousIDs, !previousIDs.isEmpty {
                var unique: [String] = []
                unique.reserveCapacity(min(previousIDs.count, limit))
                for id in previousIDs where unique.count < limit {
                    if !unique.contains(id) {
                        unique.append(id)
                    }
                }
                self.previousIDs = unique
                self.matchedPrevious = Array(repeating: nil, count: unique.count)
            } else {
                self.previousIDs = []
                self.matchedPrevious = []
            }
            self.topNew.reserveCapacity(limit)
        }

        var needsMoreCandidates: Bool {
            matchedCount < limit
        }

        func previousIndex(for id: String) -> Int? {
            guard !previousIDs.isEmpty else { return nil }
            return previousIDs.firstIndex(of: id)
        }

        mutating func recordPrevious(_ item: T, at index: Int) {
            if matchedPrevious[index] == nil {
                matchedCount += 1
            }
            matchedPrevious[index] = item
            let maxNew = limit - matchedCount
            if topNew.count > maxNew {
                topNew.removeLast(topNew.count - maxNew)
            }
        }

        mutating func considerNew(_ item: T, isBefore: (T, T) -> Bool) {
            let maxNew = limit - matchedCount
            guard maxNew > 0 else { return }
            if topNew.count == maxNew, !isBefore(item, topNew[maxNew - 1]) {
                return
            }
            var insertIndex = topNew.count
            while insertIndex > 0 && isBefore(item, topNew[insertIndex - 1]) {
                insertIndex -= 1
            }
            if topNew.count == maxNew {
                topNew.removeLast()
            }
            topNew.insert(item, at: insertIndex)
        }

        mutating func consider(_ item: T, id: String, isBefore: (T, T) -> Bool) {
            if let index = previousIndex(for: id) {
                recordPrevious(item, at: index)
                return
            }
            considerNew(item, isBefore: isBefore)
        }

        func finish() -> [T] {
            var result: [T] = []
            result.reserveCapacity(min(limit, matchedCount + topNew.count))
            for item in matchedPrevious {
                if let item {
                    result.append(item)
                    if result.count == limit { return result }
                }
            }
            for item in topNew where result.count < limit {
                result.append(item)
            }
            return result
        }
    }
}
