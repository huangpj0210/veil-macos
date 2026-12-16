import Foundation
import VeilProtocol

/// Client-side attention decisions shared by the Mac and iPhone apps
/// (requirements §5.1, §5.2): what a notification may offer and which
/// sidebar changes are news. Pure functions; presentation lives in the apps.
public enum AttentionRules {
    /// The presenter owns an actionable request. A delegated child can show the
    /// same waiting status while its parent (sometimes a chat) owns the decision.
    public static func needsYou(_ thread: VPThreadSummary) -> Bool {
        guard thread.lifecycle == .active else { return false }
        if thread.pendingRequests > 0 { return true }
        guard !thread.weakAttention else { return false }
        switch thread.status {
        case .waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback,
             .failed, .limited, .cannotRun, .interrupted: return true
        default: return false
        }
    }

    static func waitingSince(_ thread: VPThreadSummary, task: VPTaskSummary?) -> Int64 {
        if let task, task.blockedSinceMs > 0 { return task.blockedSinceMs }
        return thread.updatedAtMs > 0 ? thread.updatedAtMs : thread.createdAtMs
    }

    /// A presenter can also have requests forwarded from other tasks. Only
    /// the blocker named by this task can be shown or answered from its card.
    public static func blocker(for task: VPTaskSummary, among openRequests: [VPRuntimeRequest]) -> VPRuntimeRequest? {
        guard task.stage == .needsYou, !task.blockingRequestID.isEmpty else { return nil }
        return openRequests.first { $0.id == task.blockingRequestID }
    }

    public enum QuickAction: Equatable, Sendable {
        /// Approve, decline, or decline with a note.
        case approve
        /// A one-line free-text answer.
        case reply
        /// Only opening the app: high risk, or too complex for a notification.
        case open
    }

    public static func needsCommandDisclosure(_ command: String) -> Bool {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.utf8.count > 160 || text.contains(where: { $0.isNewline })
    }

    /// High risk never gets a one-tap approval outside the full card (§5.2).
    public static func quickAction(for request: VPRuntimeRequest) -> QuickAction {
        switch request.kind {
        case .commandApproval, .fileChangeApproval, .permissionApproval, .mcpElicitation:
            guard request.risk == .low || request.risk == .medium else { return .open }
            guard !needsCommandDisclosure(request.command),
                  !request.command.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
            else { return .open }
            return request.options.isEmpty || request.options.contains { $0.kind == .accept } ? .approve : .open
        case .question:
            guard request.questions.count == 1, let question = request.questions.first,
                  !question.secret, !question.multiSelect, !question.multiline,
                  question.allowOther || question.options.isEmpty else { return .open }
            return .reply
        default:
            return .open
        }
    }

    /// The native options to send for "approve" and "decline", so a
    /// notification answers exactly like the card would.
    public static func decisions(for request: VPRuntimeRequest) -> (accept: VPDecision, decline: VPDecision) {
        let accept = request.options.first { $0.kind == .accept }
        let decline = request.options.first { $0.kind == .decline }
            ?? request.options.first { $0.kind == .declineForSession }
            ?? request.options.first { $0.kind == .cancel }
        return (.with { $0.kind = .accept; $0.optionID = accept?.id ?? "" },
                .with { $0.kind = decline?.kind ?? .decline; $0.optionID = decline?.id ?? "" })
    }

    /// One line describing what is asked.
    public static func summary(_ request: VPRuntimeRequest) -> String {
        if request.kind == .browserHandoff {
            return request.reason.isEmpty ? (request.paths.first ?? "") : request.reason
        }
        if !request.command.isEmpty { return request.command }
        if let question = request.questions.first { return question.text }
        if !request.paths.isEmpty { return request.paths.joined(separator: "\n") }
        return request.reason
    }

    /// MA-31. The parent owns the alert. A delegated turn interrupted for
    /// a budget decision can already have a completion timestamp.
    static func waitingOnParent(_ thread: VPThreadSummary) -> Bool {
        !thread.parentThreadID.isEmpty && thread.weakAttention && thread.pendingRequests == 0
            && [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback].contains(thread.status)
    }

    /// Threads whose turn finished between two sidebar states.
    /// RT-10: Task-bound threads are excluded here because tasks emit dedicated
    /// delivery/failure notifications instead of duplicate turn-finished alerts.
    public static func finishedTurns(from old: ShellModel, to new: ShellModel) -> [VPThreadSummary] {
        new.threads.values.filter { thread in
            guard thread.taskID.isEmpty, let before = old.threads[thread.id], !waitingOnParent(thread) else { return false }
            return thread.turnCompletedAtMs > 0 && thread.turnCompletedAtMs != before.turnCompletedAtMs
        }
        .sorted { $0.id < $1.id }
    }

    /// RT-10 / MAC-32: Result-class notifications emitted for task deliveries and failures.
    public struct TaskAlert: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case delivered(deliveryID: String)
            case failed
        }

        public var kind: Kind
        public var task: VPTaskSummary

        public init(kind: Kind, task: VPTaskSummary) {
            self.kind = kind
            self.task = task
        }
    }

    private static let failureSubstates: Set<VPTaskSubstate> = [.failed, .cannotRun, .limited, .interrupted]

    /// Computes newly delivered or newly failed tasks between two shell states.
    /// Deduplicates deliveries strictly by `deliveryID` so each delivery triggers at most one notification.
    /// On the first snapshot (`!old.hasSnapshot`), existing deliveries are recorded without alerting.
    public static func taskAlerts(
        from old: ShellModel,
        to new: ShellModel,
        notifiedDeliveryIDs: inout Set<String>
    ) -> [TaskAlert] {
        if !old.hasSnapshot {
            for task in new.tasks.values where task.hasCurrentDelivery && !task.currentDelivery.id.isEmpty {
                notifiedDeliveryIDs.insert(task.currentDelivery.id)
            }
            return []
        }

        var alerts: [TaskAlert] = []
        for task in new.tasks.values.sorted(by: { $0.id < $1.id }) where !task.archived {
            let previous = old.tasks[task.id]
            if task.stage == .awaitingReview, task.hasCurrentDelivery {
                let deliveryID = task.currentDelivery.id
                if !deliveryID.isEmpty && notifiedDeliveryIDs.insert(deliveryID).inserted {
                    alerts.append(TaskAlert(kind: .delivered(deliveryID: deliveryID), task: task))
                }
            } else if task.stage == .needsYou, failureSubstates.contains(task.substate) {
                let alreadyAlerted = previous?.stage == .needsYou && previous?.substate == task.substate
                if !alreadyAlerted {
                    alerts.append(TaskAlert(kind: .failed, task: task))
                }
            }
        }
        return alerts
    }
}
