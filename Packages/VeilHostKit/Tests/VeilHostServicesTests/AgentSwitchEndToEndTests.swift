import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

/// Count actual driver opens, including resumes that would keep the same native id.
private actor CountingReplayDriver: ProviderDriver {
    nonisolated let kind: String
    private let replay = ReplayDriver(pace: .milliseconds(1))
    private(set) var opens = 0

    init(kind: String) { self.kind = kind }

    func probe(_ context: ProbeContext) async -> ProbeResult { await replay.probe(context) }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        opens += 1
        return try await replay.openSession(request)
    }
}

/// MA-21 over the socket: a thread moves to another agent, which starts from
/// a handoff of everything before, and the timeline shows the switch.
@Suite(.serialized) struct AgentSwitchEndToEndTests {
    @Test func followUpsAndRepeatedRoutesShareTheLiveProcess() async throws {
        let fixture = Fixture()
        let mainDriver = CountingReplayDriver(kind: "main")
        let otherDriver = CountingReplayDriver(kind: "other")
        let host = try await fixture.start(others: [mainDriver, otherDriver])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let primary = try #require(providers.providers.first { $0.driver == mainDriver.kind }).id
        let borrowed = try #require(providers.providers.first { $0.driver == otherDriver.kind }).id
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = primary; $0.model = "primary-model" }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "First" }
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        var model = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.turns[created.turnID]?.status == .completed })
        #expect(model.thread?.driver == "main")
        let route = VPModelSelection.with { $0.instanceID = borrowed; $0.model = "replay" }
        let sends: [(target: VPModelSelection?, warm: Bool)] = [(nil, true), (route, false), (route, true), (nil, true)]
        for (index, send) in sends.enumerated() {
            let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.message = .with { $0.text = "Follow-up \(index)" }
                if let target = send.target { $0.route = target }
            })
            model = try await follow(stream.items, into: model, apply: apply, onUpdate: { snapshot in
                if send.warm { #expect(snapshot.thread?.status != .starting) }
            }, until: { $0.turns[sent.turnID]?.status == .completed })
            #expect(model.thread?.selection.instanceID == primary)
            #expect(model.thread?.driver == (send.target == nil ? "main" : "other"))
        }
        let contexts = model.timeline.filter { $0.notice.code == "context.sync" }
        #expect(contexts.map { $0.notice.args["mode"] } == ["full", "resumed"])
        #expect(contexts.first?.text.contains("First") == true)
        #expect(contexts.last?.text.contains("Follow-up 1") == true)
        #expect(contexts.last?.text.contains("Follow-up 2") == true)
        #expect(contexts.last?.text.contains("Follow-up 3") == false)
        #expect(!model.timeline.contains { $0.notice.code == "agent.switched" })
        #expect(await mainDriver.opens == 1)
        #expect(await otherDriver.opens == 1)

        // Make the borrowed session the default and tighten permissions.
        // Changing selection alone keeps the icon on the last-run provider until a turn runs.
        let _: VPEmpty = try await client.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.selection = route
            $0.runtimeMode = .supervised
        })
        model = try await follow(stream.items, into: model, apply: apply, until: { $0.thread?.selection.instanceID == borrowed })
        #expect(model.thread?.driver == "main")
        let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Check again" }
        })
        model = try await follow(stream.items, into: model, apply: apply, until: {
            !$0.openRequests.isEmpty || $0.turns[sent.turnID]?.status == .completed
        })
        #expect(model.thread?.driver == "other")
        let request = try #require(model.openRequests.first)
        #expect(request.kind == .commandApproval)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        model = try await follow(stream.items, into: model, apply: apply, until: { $0.turns[sent.turnID]?.status == .completed })
        #expect(model.openRequests.isEmpty)
        #expect(await otherDriver.opens == 1)
    }

    @Test func anotherAgentPicksUpTheThreadWithItsHistory() async throws {
        let fixture = Fixture()
        let host = try await fixture.start(others: [ReplayDriver(pace: .milliseconds(1), kind: "replay2")])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let first = try #require(providers.providers.first { $0.driver == "replay" }).id
        let second = try #require(providers.providers.first { $0.driver == "replay2" }).id

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = first }
            // The replay agent asks nothing in full access.
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Tidy up the README"; $0.clientMessageID = "local-1" }
        })
        let thread = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let settled: @Sendable (ThreadModel, Int) -> Bool = { model, turns in
            model.turns.values.filter { $0.status == .completed }.count == turns && model.activeTurn == nil
        }
        var model = try await follow(thread.items, into: ThreadModel(), apply: apply, until: { settled($0, 1) })

        let _: VPEmpty = try await client.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.selection = .with { $0.instanceID = second }
        })
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Now add a changelog"; $0.clientMessageID = "local-2" }
        })
        model = try await follow(thread.items, into: model, apply: apply, until: { model in
            settled(model, 2) && model.timeline.contains { $0.kind == .agentSwitch && $0.status == .completed }
        })

        let timeline = model.timeline
        let marker = try #require(timeline.first { $0.kind == .agentSwitch })
        let message = try #require(timeline.first { $0.kind == .userMessage && $0.text == "Now add a changelog" })
        #expect(marker.ordinal + 1 == message.ordinal)
        #expect(marker.notice.code == "agent.switched")
        #expect(marker.notice.args["from"] == "replay")
        #expect(marker.notice.args["to"] == "replay2")
        #expect(marker.notice.args["from_model"] == "replay")
        #expect(marker.notice.args["from_model_name"] == "Replay")
        #expect(marker.notice.args["to_model_name"] == "Replay")
        #expect(marker.notice.args["mode"] == "full")
        #expect(marker.notice.args["request"] == "1")
        #expect(Int(marker.notice.args["messages"] ?? "") ?? 0 >= 2)
        #expect(marker.text.hasPrefix("<veil_handoff"))
        #expect(marker.text.contains("## Original request\nTidy up the README"))
        // The new agent read the background, and still answered the new message.
        #expect(timeline.contains { $0.kind == .reasoning && $0.text.contains("background from replay") })
        #expect(timeline.contains { $0.kind == .assistantMessage && $0.text.contains("Looking into: Now add a changelog") })
        client.close()
    }
}
