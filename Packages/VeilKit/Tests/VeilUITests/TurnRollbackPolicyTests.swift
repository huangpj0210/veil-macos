import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct TurnRollbackPolicyTests {
    @Test func workspacePreflightFailureCanRetryWithoutRollingBackAnOlderStartedRecord() {
        for code in [VPErrorCode.workspaceFolderDenied, VPErrorCode.workspaceFolderTimeout,
                     VPErrorCode.workspaceFolderUnavailable, VPErrorCode.projectPathNotFound] {
            let failed = VPTurn.with {
                $0.status = .failed
                $0.startedAtMs = 1000
                $0.error = .with { $0.code = code }
            }
            #expect(TurnRollbackPolicy.isWorkspacePreflightFailure(failed))
        }
        let other = VPTurn.with { $0.status = .failed; $0.error = .with { $0.code = VPErrorCode.turnStartFailed } }
        let completed = VPTurn.with { $0.status = .completed; $0.error = .with { $0.code = VPErrorCode.workspaceFolderDenied } }
        #expect(!TurnRollbackPolicy.isWorkspacePreflightFailure(other))
        #expect(!TurnRollbackPolicy.isWorkspacePreflightFailure(completed))
    }

    private func provider(_ id: String, driver: String, rollback: Bool) -> VPProviderInstance {
        .with {
            $0.id = id
            $0.driver = driver
            $0.capabilities = .with { $0.rollback = rollback }
        }
    }

    private func turn(_ id: String, ordinal: UInt32, instanceID: String, driver: String, startedAtMs: Int64 = 1000) -> VPTurn {
        .with {
            $0.id = id
            $0.ordinal = ordinal
            $0.driver = driver
            $0.startedAtMs = startedAtMs
            if !instanceID.isEmpty {
                $0.selection = .with { $0.instanceID = instanceID }
            }
        }
    }

    private func selection(_ instanceID: String) -> VPModelSelection {
        .with { $0.instanceID = instanceID }
    }

    @Test func rejectsWhenProviderDoesNotSupportRollback() {
        let plain = provider("plain-1", driver: "plain", rollback: false)
        let turns = ["t1": turn("t1", ordinal: 1, instanceID: "plain-1", driver: "plain")]
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            threadSelection: selection("plain-1"),
            currentProvider: plain,
            providers: ["plain-1": plain],
            turns: turns,
            isBusy: false
        ))
    }

    @Test func rejectsWhenBusyOrUnstartedOrUnknown() {
        let rollbackable = provider("rb-1", driver: "rb", rollback: true)
        let turns = [
            "t1": turn("t1", ordinal: 1, instanceID: "rb-1", driver: "rb", startedAtMs: 1000),
            "t2": turn("t2", ordinal: 2, instanceID: "rb-1", driver: "rb", startedAtMs: 0),
        ]
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t1",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: true
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t2",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "missing",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            isBusy: false
        ))
    }

    @Test func rejectsTurnsFromOrBeforeDifferentOrNonRollbackProvider() {
        let rollbackable = provider("rb-1", driver: "rb", rollback: true)
        let plain = provider("plain-1", driver: "plain", rollback: false)
        let providers = ["rb-1": rollbackable, "plain-1": plain]

        // Turn 1 executed on plain provider, Turn 2 executed on rollback-capable provider.
        let mixedTurns = [
            "t1": turn("t1", ordinal: 1, instanceID: "plain-1", driver: "plain"),
            "t2": turn("t2", ordinal: 2, instanceID: "rb-1", driver: "rb"),
        ]
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: mixedTurns,
            isBusy: false
        ))
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t2",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: mixedTurns,
            isBusy: false
        ))

        // Turn 1 on rollback-capable provider, Turn 2 routed to plain provider -> neither can roll back.
        let routedTurns = [
            "t1": turn("t1", ordinal: 1, instanceID: "rb-1", driver: "rb"),
            "t2": turn("t2", ordinal: 2, instanceID: "plain-1", driver: "plain"),
        ]
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: routedTurns,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t2",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: providers,
            turns: routedTurns,
            isBusy: false
        ))
    }

    @Test @MainActor func sessionBoundaryItemsBlockEarlierTurnsWhileModelSwitchAllowsThem() {
        let rollbackable = provider("rb-1", driver: "rb", rollback: true)
        let turns = [
            "t1": turn("t1", ordinal: 1, instanceID: "rb-1", driver: "rb"),
            "t2": turn("t2", ordinal: 2, instanceID: "rb-1", driver: "rb"),
            "t3": turn("t3", ordinal: 3, instanceID: "rb-1", driver: "rb"),
        ]

        let items: [VPItem] = [
            .with { $0.id = "i1"; $0.turnID = "t1"; $0.kind = .assistantMessage; $0.text = "one" },
            .with {
                $0.id = "sw-model"; $0.turnID = "t2"; $0.kind = .agentSwitch
                $0.notice = .with { $0.code = "model.switched" }
            },
            .with { $0.id = "i2"; $0.turnID = "t2"; $0.kind = .assistantMessage; $0.text = "two" },
            .with {
                $0.id = "sw-sync"; $0.turnID = "t3"; $0.kind = .agentSwitch
                $0.notice = .with { $0.code = "context.sync" }
            },
            .with { $0.id = "i3"; $0.turnID = "t3"; $0.kind = .assistantMessage; $0.text = "three" },
        ]
        let presentation = TimelinePresentation(items, turns: turns)

        #expect(presentation.sessionBoundaryTurnOrdinals == [3])
        // t1 and t2 precede context.sync boundary at ordinal 3 -> blocked.
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t1",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: presentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))
        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "t2",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: presentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))
        // t3 is the boundary turn itself -> allowed.
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t3",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: presentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))

        // Without context.sync, model.switched alone does not create a boundary.
        let modelOnlyItems = items.filter { $0.id != "sw-sync" }
        let modelOnlyPresentation = TimelinePresentation(modelOnlyItems, turns: turns)
        #expect(modelOnlyPresentation.sessionBoundaryTurnOrdinals.isEmpty)
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "t1",
            threadSelection: selection("rb-1"),
            currentProvider: rollbackable,
            providers: ["rb-1": rollbackable],
            turns: turns,
            sessionBoundaryTurnOrdinals: modelOnlyPresentation.sessionBoundaryTurnOrdinals,
            isBusy: false
        ))
    }

    @Test func forkedThreadBlocksInheritedParentTurnsAndAllowsOwnTurns() {
        let codex = provider("codex-1", driver: "codex", rollback: true)
        let claude = provider("claude-1", driver: "claude", rollback: false)
        let parentTurn = VPTurn.with {
            $0.id = "parent-t5"
            $0.threadID = "thr_parent"
            $0.ordinal = 5
            $0.status = .completed
            $0.startedAtMs = 1_000
            $0.driver = "claude"
            $0.selection = selection("claude-1")
        }
        let ownTurn = VPTurn.with {
            $0.id = "fork-t1"
            $0.threadID = "thr_fork"
            $0.ordinal = 1
            $0.status = .completed
            $0.startedAtMs = 2_000
            $0.driver = "codex"
            $0.selection = selection("codex-1")
        }
        let turns = ["parent-t5": parentTurn, "fork-t1": ownTurn]
        let providers = ["codex-1": codex, "claude-1": claude]

        #expect(!TurnRollbackPolicy.canRollback(
            turnID: "parent-t5",
            threadID: "thr_fork",
            threadSelection: selection("codex-1"),
            currentProvider: codex,
            providers: providers,
            turns: turns,
            isBusy: false
        ))
        #expect(TurnRollbackPolicy.canRollback(
            turnID: "fork-t1",
            threadID: "thr_fork",
            threadSelection: selection("codex-1"),
            currentProvider: codex,
            providers: providers,
            turns: turns,
            sessionBoundaryTurnOrdinals: [1],
            sessionBoundaryTurnIDs: ["fork-t1"],
            isBusy: false
        ))
    }
}
