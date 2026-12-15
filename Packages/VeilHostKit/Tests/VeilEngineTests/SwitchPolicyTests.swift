import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("Cross-provider switch policy (MA-26)")
struct SwitchPolicyTests {
    @Test func rejectsSameDriverFallbackEnforcingC4() throws {
        var harness = Harness()
        let codexSecondary = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bf")
        harness.state.instances[codexSecondary] = InstanceRecord(
            id: codexSecondary,
            driver: "codex",
            displayName: "Backup",
            authMode: .vendorCLI,
            state: .ready,
            capabilities: Capabilities(permissionModes: [.supervised]),
            models: []
        )

        var prefs = InstancePreferences()
        prefs.fallbackInstanceID = codexSecondary
        prefs.autoSwitchOnLimit = true

        #expect(throws: DomainError.self) {
            try harness.run(.updateInstance(
                id: harness.codex,
                displayName: .none,
                isDefault: nil,
                preferences: prefs
            ))
        }
    }

    @Test func autoSwitchesToCrossProviderOnRateLimit() throws {
        var harness = Harness()
        let project = try harness.addProject(git: false)

        var prefs = InstancePreferences()
        prefs.fallbackInstanceID = harness.kiro
        prefs.autoSwitchOnLimit = true

        try harness.run(.updateInstance(
            id: harness.codex,
            displayName: .none,
            isDefault: nil,
            preferences: prefs
        ))

        let (thread, turn) = try harness.createThread(project: project, instance: harness.codex)
        let turnID = try #require(turn)
        try harness.agent(
            thread,
            turnID,
            .sessionReady(nativeSessionID: "codex-1"),
            .turnStarted(nativeTurnID: "t1"),
            .turnCompleted(.limited(resetAt: nil))
        )

        let updated = harness.thread(thread)
        #expect(updated.selection.instance == harness.kiro)
        let notice = try #require(harness.state.items.values.first { $0.threadID == thread && $0.notice?.code == "switch.auto_applied" })
        #expect(updated.nextItemOrdinal == notice.ordinal + 1)
    }

    @Test func autoSwitchesAfterConsecutiveFailureThreshold() throws {
        var harness = Harness()
        let project = try harness.addProject(git: false)

        var prefs = InstancePreferences()
        prefs.fallbackInstanceID = harness.kiro
        prefs.autoSwitchAfterFailures = 2

        try harness.run(.updateInstance(
            id: harness.codex,
            displayName: .none,
            isDefault: nil,
            preferences: prefs
        ))

        let (thread, firstTurnOpt) = try harness.createThread(project: project, instance: harness.codex)
        let firstTurn = try #require(firstTurnOpt)
        try harness.agent(
            thread,
            firstTurn,
            .sessionReady(nativeSessionID: "codex-1"),
            .turnStarted(nativeTurnID: "t1"),
            .turnCompleted(.failed(DomainError("provider.error")))
        )
        #expect(harness.thread(thread).selection.instance == harness.codex)

        let secondDecision = try harness.run(.sendMessage(
            threadID: thread,
            message: MessageInput(text: "Try again"),
            delivery: .queue,
            route: nil
        ))
        guard case let .sent(secondTurn, _, _) = secondDecision.result else {
            Issue.record("expected sent result")
            return
        }
        harness.state.evictCold()
        #expect(harness.state.turns[firstTurn] == nil)
        try harness.agent(
            thread,
            secondTurn,
            .turnStarted(nativeTurnID: "t2"),
            .turnCompleted(.failed(DomainError("provider.error")))
        )
        #expect(harness.thread(thread).selection.instance == harness.kiro)
    }

    @Test func automaticSwitchCannotIncreasePermissions() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        h.state.instances[h.kiro]?.capabilities.permissionModes = [.fullAccess]
        h.state.instances[h.kiro]?.capabilities.modeSupport[.supervised] = RuntimeModeSupport(fallback: .fullAccess)
        let fallback = h.kiro
        h.state.instances[h.codex]?.preferences.fallbackInstanceID = fallback
        h.state.instances[h.codex]?.preferences.autoSwitchOnLimit = true
        let (id, _) = try h.createThread(project: project, message: nil)
        try h.run(.setSelection(threadID: id, selection: nil, runtimeMode: .supervised, workMode: nil))
        try h.run(.sendMessage(threadID: id, message: .init(text: "go"), delivery: .queue, route: nil))
        let turn = try #require(h.thread(id).activeTurnID)
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil), .turnCompleted(.limited(resetAt: nil)))
        #expect(h.thread(id).selection.instance == h.codex)
        #expect(h.state.items.values.contains { $0.notice?.code == "switch.recommended" })
    }

    @Test func routedFailureDoesNotChangeThreadDefault() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let fallback = h.kiro
        h.state.instances[h.codex]?.preferences.fallbackInstanceID = fallback
        h.state.instances[h.codex]?.preferences.autoSwitchOnLimit = true
        let (id, _) = try h.createThread(project: project, message: nil)
        try h.run(.sendMessage(threadID: id, message: .init(text: "once"), delivery: .queue, route: .init(instance: h.kiro)))
        let turn = try #require(h.thread(id).activeTurnID)
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil), .turnCompleted(.limited(resetAt: nil)))
        #expect(h.thread(id).selection.instance == h.codex)
        #expect(!h.state.items.values.contains { $0.notice?.code.hasPrefix("switch.") == true })
    }

    @Test func emitsCrossProviderRecommendationWhenAutoSwitchDisabled() throws {
        var harness = Harness()
        let project = try harness.addProject(git: false)

        let (thread, turn) = try harness.createThread(project: project, instance: harness.codex)
        let turnID = try #require(turn)
        try harness.agent(
            thread,
            turnID,
            .sessionReady(nativeSessionID: "codex-1"),
            .turnStarted(nativeTurnID: "t1"),
            .turnCompleted(.limited(resetAt: nil))
        )

        #expect(harness.thread(thread).selection.instance == harness.codex)
        let notice = harness.state.items.values.first { $0.threadID == thread && $0.notice?.code == "switch.recommended" }
        #expect(notice?.notice?.args == ["from": "codex", "to": "kiro"])
        #expect(notice?.ordinal == harness.thread(thread).nextItemOrdinal - 1)
    }
}
