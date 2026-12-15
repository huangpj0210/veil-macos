import Foundation
import VeilProtocol

extension EngineState {
    public func resetResumesDue(at date: Date) -> Bool {
        threads.values.contains { thread in
            guard thread.status == .limited,
                  thread.lifecycle != .done && thread.lifecycle != .archived,
                  thread.activeTurnID == nil,
                  thread.settlingTurnID == nil,
                  thread.queuedTurnIDs.isEmpty,
                  let target = thread.resumeAfterResetAt,
                  target <= date else { return false }
            return instances[thread.selection.instance]?.state.isRunnable == true
        }
    }
}

extension DecisionContext {
    /// PRV-09: toggle automatic resumption when a rate-limit window resets.
    mutating func setResumeAfterReset(_ id: ThreadID, enabled: Bool) throws {
        var row = try thread(id)
        if !enabled {
            guard row.resumeAfterResetAt != nil else { return }
            row.resumeAfterResetAt = nil
            put(row)
            return
        }
        guard row.status == .limited, row.delegation == nil, row.pipeline == nil else {
            throw DomainError(VPErrorCode.threadCannotRun)
        }
        let target = row.limitResetAt ?? now.addingTimeInterval(300)
        row.resumeAfterResetAt = target
        put(row)
        if target <= now {
            triggerDueResetResumes()
        }
    }

    mutating func triggerDueResetResumes() {
        let dueIDs = state.threads.values
            .filter { thread in
                guard thread.status == .limited,
                      thread.lifecycle != .done && thread.lifecycle != .archived,
                      thread.activeTurnID == nil,
                      thread.settlingTurnID == nil,
                      thread.queuedTurnIDs.isEmpty,
                      let target = thread.resumeAfterResetAt,
                      target <= now,
                      state.instances[thread.selection.instance]?.state.isRunnable == true else { return false }
                return true
            }
            .map(\.id)
            .sorted()

        for id in dueIDs {
            guard var row = state.threads[id] else { continue }
            row.resumeAfterResetAt = nil
            row.limitResetAt = nil
            put(row)
            let previous = row.lastTurnID.flatMap { state.turns[$0] }
            var message = MessageInput(
                text: "The usage rate limit has reset. Continue the interrupted task from where it stopped without repeating completed work."
            )
            message.notice = NoticeRecord(code: "turn.resumed")
            if previous?.isRouted == true { message.role = previous?.role }
            let route = (previous?.isRouted == true && previous?.role == nil) ? previous?.selection : nil
            _ = try? send(id, message, delivery: .queue, route: route)
        }
    }
}
