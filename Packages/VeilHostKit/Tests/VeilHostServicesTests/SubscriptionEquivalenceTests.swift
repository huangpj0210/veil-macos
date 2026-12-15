import Foundation
import Testing
@testable import VeilClientRuntime
@testable import VeilEngine
@testable import VeilHostServices
import VeilProtocol
@testable import VeilProviders

@Suite("SubscriptionEquivalenceTests")
struct SubscriptionEquivalenceTests {
    // MARK: - INV-18: Live Incremental Delta Stream ≡ Fresh Thread Snapshot

    @Test("T2.4 / INV-18: Live ThreadModel delta stream equals fresh thread.subscribe snapshot across multi-turn events")
    func liveDeltaStreamEqualsFreshSnapshot() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try? FileManager.default.removeItem(atPath: fixture.socket)
        defer { try? FileManager.default.removeItem(atPath: fixture.socket) }

        let script = ReplayScript(turns: [
            [
                .reasoning(id: "rs-1", text: "Inspecting workspace"),
                .message(id: "msg-1", text: "Running verification now."),
                .command(id: "cmd-1", command: "swift test", approval: true, exitCode: 0, output: "ok"),
                .plan([
                    PlanDetails.Step(text: "Run suite", status: .completed),
                    PlanDetails.Step(text: "Summarize", status: .inProgress),
                ]),
                .question(id: "q-1", text: "Proceed with cleanup?", options: ["Yes", "No"]),
            ],
            [
                .fileChange(id: "fc-2", path: "Sources/App.swift", kind: .modify, additions: 4, deletions: 2, approval: false),
                .message(id: "msg-2", text: "Cleanup complete."),
            ],
        ])

        let host = try await fixture.start(script: script, pace: .zero)
        defer { Task { await host.shutdown() } }

        let client = try await fixture.client()
        defer { client.close() }

        let rawInstID: InstanceID? = await host.context.processor.read { $0.instances.keys.first }
        let replayID = try #require(rawInstID).rawValue
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
            $0.name = "sub-eq"
        })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replayID }
            $0.runtimeMode = .auto
            $0.initialMessage = .with { $0.text = "Turn 1"; $0.clientMessageID = "c-1" }
        })

        let liveSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 100
        })
        defer { client.cancel(stream: liveSub.sid) }

        var live = ThreadModel()
        var iterator = liveSub.items.makeAsyncIterator()

        func pumpUntil(_ predicate: (ThreadModel) -> Bool) async throws {
            while !predicate(live) {
                guard let frame = try await iterator.next() else {
                    Issue.record("Stream ended unexpectedly while pumping ThreadModel")
                    return
                }
                live.apply(try VPThreadUpdate(serializedBytes: frame.payload), seq: frame.seq)
            }
        }

        // Wait for command approval request, accept it
        try await pumpUntil { !$0.openRequests.isEmpty }
        let cmdReq = try #require(live.openRequests.first)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = cmdReq.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })

        // Wait for question request, answer it
        try await pumpUntil { $0.openRequests.contains { $0.kind == .question } }
        let qReq = try #require(live.openRequests.first { $0.kind == .question })
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = qReq.id
            $0.decision = .with {
                $0.kind = .answer
                $0.answers = [VPAnswer.with { $0.questionID = "q-1"; $0.values = ["Yes"] }]
            }
        })

        // Wait for Turn 1 idle
        try await pumpUntil { $0.hasSnapshot && $0.thread?.status == .idle && $0.openRequests.isEmpty }
        try await assertMatchesFreshSnapshot(client: client, threadID: created.threadID, live: live)

        // Start Turn 2 and wait until idle
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Turn 2"; $0.clientMessageID = "c-2" }
        })
        try await pumpUntil { $0.turns.count >= 2 && $0.thread?.status == .idle }
        try await assertMatchesFreshSnapshot(client: client, threadID: created.threadID, live: live)
    }

    private func assertMatchesFreshSnapshot(
        client: VPClient,
        threadID: String,
        live: ThreadModel
    ) async throws {
        let freshSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = threadID
            $0.window = 100
        })
        defer { client.cancel(stream: freshSub.sid) }

        var it = freshSub.items.makeAsyncIterator()
        let first = try #require(try await it.next())
        var fresh = ThreadModel()
        fresh.apply(try VPThreadUpdate(serializedBytes: first.payload), seq: first.seq)

        #expect(live.thread?.id == fresh.thread?.id)
        #expect(live.thread?.status == fresh.thread?.status)
        #expect(live.turns.keys == fresh.turns.keys)
        for id in live.turns.keys {
            #expect(live.turns[id]?.status == fresh.turns[id]?.status)
        }
        #expect(live.order == fresh.order)
        for itemID in fresh.order {
            #expect(live.items[itemID]?.kind == fresh.items[itemID]?.kind)
            #expect(live.items[itemID]?.status == fresh.items[itemID]?.status)
            #expect(live.items[itemID]?.text == fresh.items[itemID]?.text)
        }
        #expect(live.openRequests.map(\.id) == fresh.openRequests.map(\.id))
    }
}
