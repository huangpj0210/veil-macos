import Foundation

public enum IdleCompactionAction: Sendable, Equatable {
    case none
    case ask
    case autoCompact
}

/// Evaluates whether an idle, high-occupancy thread should prompt for compaction,
/// automatically compact before prompt-cache expiry, or stay untouched (THR-16).
public enum IdleCompactionEvaluator {
    public static func evaluate(
        thread: ThreadRecord,
        instance: InstanceRecord,
        now: Date,
        idleThreshold: TimeInterval = 300,
        cacheExpiresAt: Date? = nil
    ) -> IdleCompactionAction {
        guard instance.capabilities.compaction,
              thread.activeTurnID == nil,
              thread.lifecycle == .active,
              let context = thread.context,
              let window = context.usage.windowTokens, window > 0 else {
            return .none
        }

        let occupancy = Double(context.usage.usedTokens) / Double(window)
        guard occupancy >= 0.70 else { return .none }

        let mode = instance.preferences.idleCompactionMode ?? "ask"
        switch mode {
        case "never":
            return .none
        case "auto":
            guard instance.capabilities.reportsCacheExpiry == true else { return .none }
            if let cacheExpiresAt {
                return cacheExpiresAt.timeIntervalSince(now) <= 60 ? .autoCompact : .none
            }
            let lastActivity = thread.turnCompletedAt ?? thread.updatedAt
            return now.timeIntervalSince(lastActivity) >= idleThreshold ? .autoCompact : .none
        default:
            let lastActivity = thread.turnCompletedAt ?? thread.updatedAt
            return now.timeIntervalSince(lastActivity) >= idleThreshold ? .ask : .none
        }
    }
}

extension DecisionContext {
    mutating func evaluateIdleCompactions(idleThreshold: TimeInterval) {
        for threadID in state.threads.keys.sorted() {
            // A team chat has one session per member and no single window to watch.
            guard var thread = state.threads[threadID],
                  thread.chat == nil,
                  thread.delegation == nil,
                  thread.pipeline == nil,
                  thread.activeTurnID == nil,
                  thread.settlingTurnID == nil,
                  thread.queuedTurnIDs.isEmpty,
                  let lastTurnID = thread.lastTurnID,
                  thread.lastIdleCompactionTurnID != lastTurnID,
                  !state.requests.values.contains(where: { $0.threadID == threadID && $0.status == .open }),
                  let instance = state.instances[thread.selection.instance] else {
                continue
            }

            let action = IdleCompactionEvaluator.evaluate(
                thread: thread,
                instance: instance,
                now: now,
                idleThreshold: idleThreshold
            )
            switch action {
            case .none:
                continue
            case .autoCompact:
                thread.lastIdleCompactionTurnID = lastTurnID
                put(thread)
                _ = try? send(threadID, MessageInput(text: "/compact"), delivery: .queue, route: nil)
            case .ask:
                thread.lastIdleCompactionTurnID = lastTurnID
                put(thread)
                var noticeItem = newItem(thread: threadID, turn: nil, kind: .notice, status: .completed)
                noticeItem.notice = NoticeRecord(
                    code: "thread.idle_compaction_suggested",
                    args: [
                        "used": String(thread.context?.usage.usedTokens ?? 0),
                        "window": String(thread.context?.usage.windowTokens ?? 0),
                    ]
                )
                put(noticeItem)
            }
        }
    }
}
