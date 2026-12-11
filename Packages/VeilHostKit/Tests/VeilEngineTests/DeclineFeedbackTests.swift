import Foundation
import Testing
@testable import VeilEngine

@Suite struct DeclineFeedbackTests {
    private func openCommandRequest(on harness: inout Harness, instance: InstanceID,
                                    options: [DecisionOption],
                                    turn: TurnID, thread: ThreadID) throws -> RequestID {
        let session = harness.session(of: turn)
        let nativeID = "req-\(UUID().uuidString.prefix(6))"
        try harness.run(.agentEvents([
            AgentEventEnvelope(
                threadID: thread,
                sessionID: session,
                turnID: turn,
                event: .requestOpened(AgentRequest(
                    nativeID: nativeID,
                    kind: .commandApproval,
                    command: "rm -rf build",
                    options: options
                ))
            ),
        ]), origin: .system)
        return harness.state.requests.values.first { $0.nativeID == nativeID }!.id
    }

    @Test func nativeFeedbackDriverDoesNotInjectExtraTurnOrSteer() throws {
        var harness = Harness()
        let claude = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bf")
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .fullAccess])
        caps.declineFeedbackInApproval = true
        harness.state.instances[claude] = InstanceRecord(
            id: claude, driver: "claude", authMode: .vendorCLI, state: .ready,
            capabilities: caps, models: [ModelInfo(id: "sonnet", isDefault: true)]
        )
        let project = try harness.addProject()
        let (thread, maybeTurn) = try harness.createThread(project: project, instance: claude)
        let turn = try #require(maybeTurn)
        _ = harness.takeOutbox()

        let requestID = try openCommandRequest(
            on: &harness, instance: claude,
            options: [DecisionOption(id: "allow", kind: .accept), DecisionOption(id: "deny", kind: .decline)],
            turn: turn, thread: thread
        )
        _ = harness.takeOutbox()

        try harness.run(.respondToRequest(
            requestID: requestID,
            decision: RequestDecision(kind: .decline, optionID: "deny", feedback: "Use make clean instead"),
            signatureVerified: false
        ))

        let effects = harness.takeOutbox()
        #expect(effects.count == 1)
        #expect(effects[0].name == "deliverDecision")
        #expect(harness.thread(thread).queuedTurnIDs.isEmpty)
    }

    @Test func nonNativeSteerableDeclineForwardsViaSteerOnSameLane() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (thread, maybeTurn) = try harness.createThread(project: project, instance: harness.codex)
        let turn = try #require(maybeTurn)
        _ = harness.takeOutbox()

        let requestID = try openCommandRequest(
            on: &harness, instance: harness.codex,
            options: [DecisionOption(id: "accept", kind: .accept), DecisionOption(id: "decline", kind: .decline)],
            turn: turn, thread: thread
        )
        _ = harness.takeOutbox()

        try harness.run(.respondToRequest(
            requestID: requestID,
            decision: RequestDecision(kind: .decline, optionID: "decline", feedback: "Run swift test --filter OnlyMe"),
            signatureVerified: false
        ))

        let effects = harness.takeOutbox()
        #expect(effects.map(\.name) == ["deliverDecision", "steerTurn"])
        if case let .steerTurn(_, _, input) = effects[1] {
            #expect(input.text == "Run swift test --filter OnlyMe")
        } else {
            Issue.record("expected steerTurn")
        }
        #expect(harness.thread(thread).queuedTurnIDs.isEmpty)
    }

    @Test func cancelOnlyApprovalQueuesFollowUpTurnThatStartsAfterTurnEnds() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (thread, maybeTurn) = try harness.createThread(project: project, instance: harness.codex)
        let turn = try #require(maybeTurn)
        _ = harness.takeOutbox()

        // Codex 0.147.0 command approvals only offer accept / cancel (no decline).
        let requestID = try openCommandRequest(
            on: &harness, instance: harness.codex,
            options: [DecisionOption(id: "accept", kind: .accept), DecisionOption(id: "cancel", kind: .cancel)],
            turn: turn, thread: thread
        )
        _ = harness.takeOutbox()

        try harness.run(.respondToRequest(
            requestID: requestID,
            decision: RequestDecision(kind: .cancel, optionID: "cancel", feedback: "Don't touch Package.swift, edit Tests only"),
            signatureVerified: false
        ))

        let effects = harness.takeOutbox()
        #expect(effects.map(\.name) == ["deliverDecision"])
        let queued = harness.thread(thread).queuedTurnIDs
        #expect(queued.count == 1)
        let followUpID = queued[0]
        #expect(harness.turn(followUpID).status == .queued)
        #expect(harness.turn(followUpID).pendingInput.first?.text == "Don't touch Package.swift, edit Tests only")

        // When the cancelled turn completes, the queued feedback turn starts automatically.
        try harness.agent(thread, turn, .turnCompleted(.interrupted))
        try harness.run(.checkpointCaptured(threadID: thread, turnID: turn, phase: .after, ref: nil, stats: nil), origin: .system)

        let nextEffects = harness.takeOutbox()
        #expect(nextEffects.contains { $0.name == "startTurn" })
        #expect(harness.thread(thread).activeTurnID == followUpID)
    }

    @Test func nonSteerableDriverQueuesFollowUpTurnOnDeclineWithFeedback() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (thread, maybeTurn) = try harness.createThread(project: project, instance: harness.kiro)
        let turn = try #require(maybeTurn)
        _ = harness.takeOutbox()

        let requestID = try openCommandRequest(
            on: &harness, instance: harness.kiro,
            options: [DecisionOption(id: "allow", kind: .accept), DecisionOption(id: "reject", kind: .decline)],
            turn: turn, thread: thread
        )
        _ = harness.takeOutbox()

        try harness.run(.respondToRequest(
            requestID: requestID,
            decision: RequestDecision(kind: .decline, optionID: "reject", feedback: "Check stderr instead"),
            signatureVerified: false
        ))

        let effects = harness.takeOutbox()
        #expect(effects.map(\.name) == ["deliverDecision"])
        #expect(harness.thread(thread).queuedTurnIDs.count == 1)
    }

    @Test func systemAutoDeclineDoesNotInjectUserMessage() throws {
        var harness = Harness()
        let project = try harness.addProject()
        let (thread, maybeTurn) = try harness.createThread(project: project, instance: harness.codex)
        let turn = try #require(maybeTurn)
        _ = harness.takeOutbox()

        // Main-checkout branch switch triggers system-origin auto-decline with feedback.
        let session = harness.session(of: turn)
        try harness.run(.agentEvents([
            AgentEventEnvelope(
                threadID: thread,
                sessionID: session,
                turnID: turn,
                event: .requestOpened(AgentRequest(
                    nativeID: "req-branch",
                    kind: .commandApproval,
                    command: "git checkout other-branch",
                    options: [DecisionOption(id: "accept", kind: .accept), DecisionOption(id: "decline", kind: .decline)]
                ))
            ),
        ]), origin: .system)

        let effects = harness.takeOutbox()
        #expect(effects.map(\.name) == ["deliverDecision"])
        #expect(harness.thread(thread).queuedTurnIDs.isEmpty)
    }
}
