import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

/// A replay agent that can be told to forget its stored sessions, the way a
/// CLI does once its data directory was reset: every resume is refused.
private final class ForgetfulDriver: ProviderDriver {
    struct State: Sendable {
        var refusesResumes = false
        /// What each open asked to resume; nil for a fresh session.
        var opens: [String?] = []
        /// The input of every turn a session accepted.
        var delivered: [[TurnInput]] = []
    }

    let kind = "forgetful"
    private let replay = ReplayDriver(pace: .milliseconds(1))
    private let state = OSAllocatedUnfairLock(initialState: State())

    var snapshot: State { state.withLock { $0 } }
    func forgetSessions() { state.withLock { $0.refusesResumes = true } }

    func probe(_ context: ProbeContext) async -> ProbeResult { await replay.probe(context) }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        let refused = state.withLock { state -> Bool in
            state.opens.append(request.resumeNativeSessionID)
            return state.refusesResumes && request.resumeNativeSessionID != nil
        }
        if refused { throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": kind]) }
        let state = state
        return RecordingSession(inner: try await replay.openSession(request)) { input in
            state.withLock { $0.delivered.append(input) }
        }
    }
}

private final class RecordingSession: ProviderSession {
    private let inner: any ProviderSession
    private let delivered: @Sendable ([TurnInput]) -> Void

    init(inner: any ProviderSession, delivered: @escaping @Sendable ([TurnInput]) -> Void) {
        self.inner = inner
        self.delivered = delivered
    }

    var capabilities: Capabilities { inner.capabilities }
    var events: AsyncStream<SessionEvent> { inner.events }

    func startTurn(_ turn: TurnStart) async throws {
        delivered(turn.input)
        try await inner.startTurn(turn)
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws { try await inner.setRuntimeMode(mode) }
    func steer(_ input: TurnInput) async throws { try await inner.steer(input) }
    func interrupt() async throws { try await inner.interrupt() }
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        try await inner.respond(nativeRequestID: nativeRequestID, kind: kind, decision: decision)
    }
    func close() async { await inner.close() }
}

/// A thread whose agent lost the stored session continues on a fresh one in
/// the same turn, through the real executor and session manager.
@Suite(.serialized) struct LostSessionEndToEndTests {
    private let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
        model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
    }

    @Test func aRefusedResumeContinuesTheTurnOnAFreshSessionWithEachBlockOnce() async throws {
        let fixture = Fixture()
        let driver = ForgetfulDriver()
        let host = try await fixture.start(others: [driver])
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" }).id
        let forgetful = try #require(providers.providers.first { $0.driver == driver.kind }).id

        // A finished thread to reference, so its brief has something to say.
        let referenced: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replay }
            $0.runtimeMode = .fullAccess
            $0.title = "Tidy the parser"
            $0.initialMessage = .with { $0.text = "Rewrite the parser" }
        })
        let other = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = referenced.threadID })
        _ = try await follow(other.items, into: ThreadModel(), apply: apply, until: { $0.turns[referenced.turnID]?.status == .completed })

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = forgetful }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "First" }
        })
        let first = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        _ = try await follow(first.items, into: ThreadModel(), apply: apply, until: { $0.turns[created.turnID]?.status == .completed })
        #expect(driver.snapshot.opens == [nil])
        client.close()
        await host.shutdown()

        // The host restarts and the agent no longer has the session.
        driver.forgetSessions()
        let restarted = try await fixture.start(others: [driver])
        defer { Task { await restarted.shutdown() } }
        let fresh = try await fixture.client()
        defer { fresh.close() }
        let stream = fresh.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let sent: VPTurnSendResponse = try await fresh.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with {
                $0.text = "Do it differently here"
                $0.threadRefs = [referenced.threadID]
            }
        })
        let model = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { model in
            guard let turn = model.turns[sent.turnID], turn.status == .completed || turn.status == .failed else { return false }
            // The handoff receipt can land after the turn itself.
            return turn.status == .failed || model.timeline.contains { $0.turnID == sent.turnID && $0.notice.args["mode"] != nil }
        })

        // The same turn ran, without the user sending anything again.
        let turn = try #require(model.turns[sent.turnID])
        #expect(turn.status == .completed)
        #expect(!turn.hasError)
        #expect(model.timeline.filter { $0.kind == .userMessage && $0.text == "Do it differently here" }.count == 1)

        // One refused resume, then a fresh session.
        let seen = driver.snapshot
        #expect(seen.opens.count == 3)
        #expect(seen.opens.dropFirst().first??.hasPrefix("replay-") == true)
        #expect(seen.opens.last == .some(nil))

        // The refused session was sent nothing. The fresh one got the thread's
        // history and the referenced thread's brief, each exactly once.
        #expect(seen.delivered.count == 2)
        let input = try #require(seen.delivered.last)
        #expect(input.count == 2)
        let handoff = try #require(input.first)
        #expect(handoff.handoffFrom != nil)
        #expect(handoff.text.contains("First"))
        let message = try #require(input.last)
        #expect(message.handoffFrom == nil)
        #expect(message.text.components(separatedBy: "<veil_thread_reference id=").count == 2)
        #expect(message.text.hasPrefix("<veil_thread_reference id=\"\(referenced.threadID)\">"))
        #expect(message.text.hasSuffix("Do it differently here"))

        // One divider on the timeline, saying the whole thread was carried over.
        let dividers = model.timeline.filter { $0.kind == .agentSwitch && $0.turnID == sent.turnID }
        #expect(dividers.count == 1)
        #expect(dividers.first?.notice.code == "context.sync")
        #expect(dividers.first?.notice.args["mode"] == "full")
        #expect(dividers.first?.status == .completed)
    }
}
