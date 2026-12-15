import Foundation
import VeilProtocol

public enum SwitchTrigger: Sendable, Equatable {
    case rateLimited
    case consecutiveFailures(Int)
}

/// Evaluates cross-provider failover recommendations and automatic switch rules (MA-26).
/// Strictly enforces C4: fallback instances must use a different provider driver (no same-vendor rotation).
public enum SwitchPolicyEvaluator {
    public static func recommendFallback(
        for thread: ThreadRecord,
        in state: EngineState,
        reason: SwitchTrigger
    ) -> InstanceID? {
        guard let current = state.instances[thread.selection.instance],
              let fallbackID = current.preferences.fallbackInstanceID,
              let fallback = state.instances[fallbackID],
              fallback.driver != current.driver,
              !fallback.capabilities.isSynthetic,
              fallback.state.isRunnable else {
            return nil
        }

        // A more privileged fallback requires a user decision (APR-08).
        let mode = fallback.capabilities.effectiveMode(thread.runtimeMode)
        guard fallback.capabilities.permissionModes.contains(mode),
              mode <= min(thread.runtimeMode, current.capabilities.effectiveMode(thread.runtimeMode)) else { return nil }

        switch reason {
        case .rateLimited:
            return current.preferences.autoSwitchOnLimit == true ? fallbackID : nil
        case let .consecutiveFailures(count):
            guard let threshold = current.preferences.autoSwitchAfterFailures, threshold > 0, count >= threshold else {
                return nil
            }
            return fallbackID
        }
    }

    /// Suggests a cross-provider fallback candidate when automatic switching did not trigger,
    /// respecting configured `fallbackInstanceID` first and otherwise selecting a runnable alternate driver.
    public static func suggestFallback(
        for thread: ThreadRecord,
        in state: EngineState
    ) -> InstanceID? {
        guard let current = state.instances[thread.selection.instance] else { return nil }
        if let fallbackID = current.preferences.fallbackInstanceID,
           let fallback = state.instances[fallbackID],
           fallback.driver != current.driver,
           !fallback.capabilities.isSynthetic,
           fallback.state.isRunnable {
            return fallbackID
        }
        return state.instances.values
            .filter { $0.driver != current.driver && !$0.capabilities.isSynthetic && $0.state.isRunnable }
            .sorted { ($0.isDefault ? 0 : 1, $0.driver, $0.id) < ($1.isDefault ? 0 : 1, $1.driver, $1.id) }
            .first?.id
    }
}

extension DecisionContext {
    mutating func evaluateSwitchPolicy(thread: inout ThreadRecord, completedTurn: TurnRecord) {
        guard thread.delegation == nil, thread.pipeline == nil,
              !completedTurn.isRouted, completedTurn.selection.instance == thread.selection.instance,
              completedTurn.status == .limited || completedTurn.status == .failed,
              let instance = state.instances[completedTurn.selection.instance] else {
            return
        }

        let trigger: SwitchTrigger
        if completedTurn.status == .limited {
            trigger = .rateLimited
        } else {
            trigger = .consecutiveFailures((completedTurn.priorFailures ?? 0) + 1)
        }

        let automatic = SwitchPolicyEvaluator.recommendFallback(for: thread, in: state, reason: trigger)
        guard let id = automatic ?? SwitchPolicyEvaluator.suggestFallback(for: thread, in: state),
              let target = state.instances[id], thread.selection.instance != id else { return }
        if automatic != nil {
            thread.selection = ModelSelection(instance: id, model: target.preferences.defaultModel)
        }
        var notice = newItem(thread: thread.id, turn: completedTurn.id, kind: .notice, status: .completed)
        notice.notice = NoticeRecord(code: automatic == nil ? "switch.recommended" : "switch.auto_applied",
                                     args: ["from": instance.driver, "to": target.driver])
        put(notice)
        // The caller commits its local copy of the thread after this notice.
        thread.nextItemOrdinal = notice.ordinal + 1
    }
}
