import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct MultiAccountEngineTests {
    @Test func createInstanceSetsFirstDefaultAndEnforcesNames() throws {
        var h = Harness()

        // First instance of a driver becomes default and may omit a display name.
        let firstDecision = try h.run(.createInstance(driver: "claude", displayName: nil))
        guard case let .instance(firstID) = firstDecision.result else { Issue.record("missing first id"); return }
        let first = try #require(h.state.instances[firstID])
        #expect(first.driver == "claude")
        #expect(first.isDefault)
        #expect(first.displayName == nil)
        #expect(first.state == .checking)

        // Second instance cannot omit a display name.
        do {
            try h.run(.createInstance(driver: "claude", displayName: "   "))
            Issue.record("expected invalidArgument for empty extra account name")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.invalidArgument)
            #expect(error.args["field"] == "display_name")
        }

        // Control characters, newlines, and >64 chars are rejected.
        for bad in ["line1\nline2", "tab\u{0007}bell", String(repeating: "a", count: 65)] {
            do {
                try h.run(.createInstance(driver: "claude", displayName: bad))
                Issue.record("expected invalidArgument for \(bad)")
            } catch let error as DomainError {
                #expect(error.code == VPErrorCode.invalidArgument)
            }
        }

        // Second instance becomes non-default and trims surrounding whitespace.
        let secondDecision = try h.run(.createInstance(driver: "claude", displayName: "  Work  "))
        guard case let .instance(secondID) = secondDecision.result else { Issue.record("missing second id"); return }
        let second = try #require(h.state.instances[secondID])
        #expect(!second.isDefault)
        #expect(second.displayName == "Work")

        // Case-insensitive duplicate name is rejected.
        do {
            try h.run(.createInstance(driver: "claude", displayName: "work"))
            Issue.record("expected providerInstanceNameTaken")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerInstanceNameTaken)
        }

        // Synthetic and unsupported drivers cannot be created.
        var syntheticCaps = Capabilities()
        syntheticCaps.isSynthetic = true
        let syntheticID = InstanceID.make()
        h.state.instances[syntheticID] = InstanceRecord(
            id: syntheticID, driver: "replay", authMode: .vendorCLI,
            state: .ready, capabilities: syntheticCaps, models: [], isDefault: true
        )
        do {
            try h.run(.createInstance(driver: "replay", displayName: "Extra"))
            Issue.record("expected providerUnsupported for synthetic driver")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerUnsupported)
        }

        let unsupportedID = InstanceID.make()
        h.state.instances[unsupportedID] = InstanceRecord(
            id: unsupportedID, driver: "later", authMode: .vendorCLI,
            state: .unsupported, capabilities: Capabilities(), models: [], isDefault: true
        )
        do {
            try h.run(.createInstance(driver: "later", displayName: "Extra"))
            Issue.record("expected providerUnsupported for unsupported driver")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerUnsupported)
        }
    }

    @Test func updateInstanceRenamesValidatesAndSwitchesDefault() throws {
        var h = Harness()
        h.state.instances[h.codex]?.isDefault = true
        let personal = h.codex
        guard case let .instance(work) = try h.run(.createInstance(driver: "codex", displayName: "Work")).result else {
            Issue.record("missing work id"); return
        }

        // Cannot unset default directly.
        do {
            try h.run(.updateInstance(id: personal, displayName: .none, isDefault: false))
            Issue.record("expected invalidArgument when unsetting default")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.invalidArgument)
            #expect(error.args["field"] == "is_default")
        }

        // Non-default cannot clear its display name.
        do {
            try h.run(.updateInstance(id: work, displayName: .some(""), isDefault: nil))
            Issue.record("expected invalidArgument when clearing non-default name")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.invalidArgument)
            #expect(error.args["field"] == "display_name")
        }

        // Rename default, then duplicate name check.
        try h.run(.updateInstance(id: personal, displayName: .some("Personal"), isDefault: nil))
        #expect(h.state.instances[personal]?.displayName == "Personal")

        do {
            try h.run(.updateInstance(id: work, displayName: .some("personal"), isDefault: nil))
            Issue.record("expected name collision")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerInstanceNameTaken)
        }

        // Promoting work demotes personal.
        let promote = try h.run(.updateInstance(id: work, displayName: .none, isDefault: true))
        #expect(h.state.instances[work]?.isDefault == true)
        #expect(h.state.instances[personal]?.isDefault == false)
        let updatedIDs = promote.events.compactMap { event -> InstanceID? in
            if case let .instance(record) = event { return record.id }
            return nil
        }
        #expect(Set(updatedIDs) == Set([work, personal]))

        // Clearing name on promoted default works only when no other sibling is unnamed.
        try h.run(.updateInstance(id: work, displayName: .some(nil), isDefault: nil))
        #expect(h.state.instances[work]?.displayName == nil)

        // Promote personal back and verify clearing personal's name fails while work is unnamed.
        try h.run(.updateInstance(id: personal, displayName: .none, isDefault: true))
        do {
            try h.run(.updateInstance(id: personal, displayName: .some(""), isDefault: nil))
            Issue.record("expected collision when another sibling is unnamed")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerInstanceNameTaken)
        }
    }

    @Test func deleteInstanceChecksGuardsRetargetsIdleThreadsAndPromotesFallback() throws {
        var h = Harness()
        h.state.instances[h.codex]?.isDefault = true
        let project = try h.addProject(git: false)

        guard case let .instance(work) = try h.run(.createInstance(driver: "codex", displayName: "Work")).result else {
            Issue.record("missing work id"); return
        }
        let codexTemplate = h.state.instances[h.codex]!
        h.state.instances[work]?.state = .ready
        h.state.instances[work]?.capabilities = codexTemplate.capabilities
        h.state.instances[work]?.models = codexTemplate.models

        // Active turn blocks deletion.
        let (activeThread, activeTurn) = try h.createThread(project: project, message: "Running on work", instance: work)
        let firstTurn = try #require(activeTurn)
        do {
            try h.run(.deleteInstance(id: work))
            Issue.record("expected providerInstanceInUse for active turn")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerInstanceInUse)
        }

        // Complete the turn cleanly and note the idle thread's updatedAt.
        try h.agent(activeThread, firstTurn, .sessionReady(nativeSessionID: "w-1"), .turnStarted(nativeTurnID: "t1"),
                    .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Done"), .turnCompleted(.completed))
        let settledSession = try #require(h.thread(activeThread).activeSessionID)
        let savedUpdatedAt = h.thread(activeThread).updatedAt

        // Settling turn blocks deletion.
        var settlingTurn = h.turn(firstTurn)
        settlingTurn.status = .completed
        h.state.threads[activeThread]?.settlingTurnID = firstTurn
        do {
            try h.run(.deleteInstance(id: work))
            Issue.record("expected providerInstanceInUse for settling turn")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerInstanceInUse)
        }
        h.state.threads[activeThread]?.settlingTurnID = nil

        // Queued turn blocks deletion.
        let queuedID = TurnID.make()
        h.state.turns[queuedID] = TurnRecord(id: queuedID, threadID: activeThread, ordinal: 2, status: .queued,
                                             selection: ModelSelection(instance: work), isRouted: false,
                                             inputItemIDs: [], queuedAt: h.clock)
        h.state.threads[activeThread]?.queuedTurnIDs = [queuedID]
        do {
            try h.run(.deleteInstance(id: work))
            Issue.record("expected providerInstanceInUse for queued turn")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.providerInstanceInUse)
        }
        h.state.threads[activeThread]?.queuedTurnIDs = []
        h.state.turns[queuedID] = nil

        // Deleting non-default idle work closes its session and re-targets the idle thread without bumping updatedAt.
        let deleted = try h.run(.deleteInstance(id: work))
        #expect(h.state.instances[work] == nil)
        #expect(h.state.sessions[settledSession]?.status == .closed)
        #expect(!h.state.liveSessions.contains(settledSession))
        #expect(h.state.sessionLastActivity[settledSession] == nil)
        #expect(h.thread(activeThread).selection.instance == h.codex)
        #expect(h.thread(activeThread).activeSessionID == nil)
        #expect(h.thread(activeThread).updatedAt == savedUpdatedAt)
        #expect(deleted.events.contains { if case .instanceDeleted(work) = $0 { true } else { false } })

        // Runtime updateInstances never resurrects a deleted instance and preserves user metadata.
        var staleDeleted = h.state.instances[h.codex]!
        staleDeleted.id = work
        var staleCodex = h.state.instances[h.codex]!
        staleCodex.displayName = "Overwritten"
        staleCodex.isDefault = false
        h.state.instances[h.codex]?.displayName = "Personal"
        try h.run(.updateInstances([staleDeleted, staleCodex]), origin: .system)
        #expect(h.state.instances[work] == nil)
        #expect(h.state.instances[h.codex]?.displayName == "Personal")
        #expect(h.state.instances[h.codex]?.isDefault == true)

        // Deleting the default promotes the fallback sibling.
        guard case let .instance(backup) = try h.run(.createInstance(driver: "codex", displayName: "Backup")).result else {
            Issue.record("missing backup id"); return
        }
        h.state.instances[backup]?.state = .ready
        try h.run(.deleteInstance(id: h.codex))
        #expect(h.state.instances[h.codex] == nil)
        #expect(h.state.instances[backup]?.isDefault == true)
        #expect(h.thread(activeThread).selection.instance == backup)

        let deletion = try h.run(.deleteInstance(id: backup))
        guard case let .instance(fresh) = deletion.result else {
            Issue.record("missing replacement id"); return
        }
        #expect(h.state.instances[backup] == nil)
        #expect(h.state.instances[fresh]?.isDefault == true)
        #expect(h.state.instances[fresh]?.displayName == nil)
        #expect(h.state.instances[fresh]?.models.isEmpty == true)
        #expect(h.thread(activeThread).selection.instance == fresh)
    }

    @Test func switchingBetweenTwoAccountsOfSameDriverIncludesAccountNamesAndHandoff() throws {
        var h = Harness()
        h.state.instances[h.codex]?.isDefault = true
        try h.run(.updateInstance(id: h.codex, displayName: .some("Personal"), isDefault: nil))
        guard case let .instance(work) = try h.run(.createInstance(driver: "codex", displayName: "Work")).result else {
            Issue.record("missing work id"); return
        }
        var workRecord = h.state.instances[h.codex]!
        workRecord.id = work
        workRecord.displayName = "Work"
        workRecord.isDefault = false
        h.state.instances[work] = workRecord

        let project = try h.addProject(git: false)
        let (thread, firstTurnOpt) = try h.createThread(project: project, message: "Check status", instance: h.codex)
        let first = try #require(firstTurnOpt)
        #expect(h.turn(first).driver == "codex")
        try h.agent(thread, first, .sessionReady(nativeSessionID: "c-personal"), .turnStarted(nativeTurnID: "t1"),
                    .textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "Checked personal."), .turnCompleted(.completed))
        _ = h.takeOutbox()

        try h.run(.setSelection(threadID: thread, selection: ModelSelection(instance: work), runtimeMode: nil, workMode: nil))
        let sent = try h.run(.sendMessage(threadID: thread, message: MessageInput(text: "Continue on work"), delivery: .queue, route: nil))
        guard case let .sent(second, _, _) = sent.result else { Issue.record("expected turn"); return }
        #expect(h.turn(second).driver == "codex")
        #expect(h.session(of: second) != h.session(of: first))

        let switchNotice = try #require(h.state.items.values.first { $0.kind == .agentSwitch })
        #expect(switchNotice.notice?.code == "agent.switched")
        #expect(switchNotice.notice?.args["from"] == "codex")
        #expect(switchNotice.notice?.args["to"] == "codex")
        #expect(switchNotice.notice?.args["from_name"] == "Personal")
        #expect(switchNotice.notice?.args["to_name"] == "Work")

        let start = h.takeOutbox().compactMap { effect -> StartTurnEffect? in
            if case let .startTurn(start) = effect { return start }
            return nil
        }.last
        #expect(start?.handoff != nil)
    }

    @Test func updateInstancePersistsPreferencesAcrossProbesAndRejectsUnsupportedMode() throws {
        var h = Harness()
        let prefs = InstancePreferences(
            defaultModel: " gpt-5.6-luna ",
            defaultEffort: "high",
            defaultServiceTier: "priority",
            defaultRuntimeMode: .autoAcceptEdits,
            showHiddenModels: true
        )
        try h.run(.updateInstance(id: h.codex, displayName: nil, isDefault: nil, preferences: prefs))
        let saved = try #require(h.state.instances[h.codex]?.preferences)
        #expect(saved.defaultModel == "gpt-5.6-luna")
        #expect(saved.defaultEffort == "high")
        #expect(saved.defaultServiceTier == "priority")
        #expect(saved.defaultRuntimeMode == .autoAcceptEdits)
        #expect(saved.showHiddenModels == true)

        // Probe updates preserve user-configured preferences.
        var probeCopy = h.state.instances[h.codex]!
        probeCopy.preferences = InstancePreferences()
        try h.run(.updateInstances([probeCopy]), origin: .system)
        #expect(h.state.instances[h.codex]?.preferences == saved)

        // Kiro fixture only supports .supervised / .fullAccess (not .autoAcceptEdits).
        do {
            try h.run(.updateInstance(id: h.kiro, displayName: nil, isDefault: nil,
                                      preferences: InstancePreferences(defaultRuntimeMode: .autoAcceptEdits)))
            Issue.record("expected invalidArgument for unsupported defaultRuntimeMode")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.invalidArgument)
            #expect(error.args["field"] == "default_runtime_mode")
        }
    }
}
