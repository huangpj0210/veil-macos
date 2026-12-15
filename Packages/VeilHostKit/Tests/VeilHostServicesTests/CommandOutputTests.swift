import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite(.serialized) struct CommandOutputTests {
    @Test func outputHubStreamsLiveEvictsOldestBytesAndClosesOnFinish() async {
        let hub = CommandOutputHub(maxBytes: 10, maxEntries: 4)
        let session = SessionID("ses_hub_1")
        let itemID = "cmd_1"

        await hub.append(sessionID: session, nativeItemID: itemID, chunk: Data("123456".utf8))
        await hub.append(sessionID: session, nativeItemID: itemID, chunk: Data("7890ABCD".utf8))

        let snap = await hub.snapshotBytes(sessionID: session, nativeItemID: itemID)
        #expect(snap?.data == Data("567890ABCD".utf8))
        #expect(snap?.truncated == true)

        let stream = await hub.watch(sessionID: session, nativeItemID: itemID)
        let reader = Task<[VPItemOutputUpdate], Never> {
            var collected: [VPItemOutputUpdate] = []
            for await update in stream {
                collected.append(update)
            }
            return collected
        }

        try? await Task.sleep(for: .milliseconds(20))
        await hub.append(sessionID: session, nativeItemID: itemID, chunk: Data("EF".utf8))
        await hub.finish(sessionID: session, nativeItemID: itemID, finalOutput: nil)
        let updates = await reader.value

        #expect(updates.count >= 3)
        #expect(updates[0].reset == true)
        #expect(updates[0].chunk == Data("567890ABCD".utf8))
        #expect(updates[0].truncated == true)
        #expect(updates[0].done == false)

        #expect(updates[1].reset == false)
        #expect(updates[1].chunk == Data("EF".utf8))
        #expect(updates[1].done == false)

        #expect(updates.last?.done == true)

        // Late subscriber on a finished entry gets snapshot + done immediately.
        let late = await hub.watch(sessionID: session, nativeItemID: itemID)
        var lateUpdates: [VPItemOutputUpdate] = []
        for await update in late {
            lateUpdates.append(update)
        }
        #expect(lateUpdates.count == 1)
        #expect(lateUpdates[0].reset == true)
        #expect(lateUpdates[0].done == true)
        #expect(lateUpdates[0].chunk == Data("7890ABCDEF".utf8))
    }

    @Test func outputHubCoalescesChunksAndFlushesEverythingOnFinish() async {
        let hub = CommandOutputHub(maxBytes: 100, maxEntries: 2, flushInterval: .milliseconds(100))
        let session = SessionID("ses_hub_coalesced")
        let itemID = "cmd_coalesced"
        let stream = await hub.watch(sessionID: session, nativeItemID: itemID)
        let reader = Task<[VPItemOutputUpdate], Never> {
            var collected: [VPItemOutputUpdate] = []
            for await update in stream { collected.append(update) }
            return collected
        }

        await hub.append(sessionID: session, nativeItemID: itemID, chunk: Data("one".utf8))
        await hub.append(sessionID: session, nativeItemID: itemID, chunk: Data("two".utf8))
        try? await Task.sleep(for: .milliseconds(150))
        await hub.append(sessionID: session, nativeItemID: itemID, chunk: Data("three".utf8))
        await hub.finish(sessionID: session, nativeItemID: itemID)
        let updates = await reader.value

        #expect(updates.map(\.chunk) == [Data(), Data("onetwo".utf8), Data("three".utf8), Data()])
        #expect(updates.last?.done == true)
    }

    @Test func endToEndLiveCommandOutputBypassesEventStoreAndPersistsBlob() async throws {
        let fixture = Fixture()
        let lines = (1...12).map { "line-\($0): diagnostic output" }.joined(separator: "\n") + "\n"
        let script = ReplayScript(turns: [[
            .command(id: "c1", command: "swift test", approval: true, exitCode: 0, output: lines),
        ]])
        let host = try await fixture.start(script: script, pace: .milliseconds(15))
        let client = try await fixture.client()
        defer {
            client.close()
            Task { await host.shutdown() }
        }

        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replay.id }
            $0.runtimeMode = .supervised
        })

        let threadStream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 50
        })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let initial = try await follow(threadStream.items, into: ThreadModel(), apply: apply, until: { $0.hasSnapshot })

        let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Run tests" }
        })

        // Hold the replay command at its approval until the output subscription
        // has actually attached, independent of scheduling across the socket.
        let started = try await follow(threadStream.items, into: initial, apply: apply, until: { model in
            model.timeline.contains { $0.kind == .command && $0.status == .inProgress }
                && model.openRequests.contains { $0.kind == .commandApproval }
        })
        let commandItem = try #require(started.timeline.first { $0.kind == .command })
        let approval = try #require(started.openRequests.first { $0.kind == .commandApproval })

        // Subscribe to live command output while the command is still running.
        let outputStream = client.subscribe(.itemOutputSubscribe, VPItemOutputSubscribeRequest.with {
            $0.itemID = commandItem.id
        })
        var frames = outputStream.items.makeAsyncIterator()
        let frame = try #require(try await frames.next())
        let snapshot = try VPItemOutputUpdate(serializedBytes: frame.payload)
        try #require(snapshot.reset && !snapshot.done && snapshot.chunk.isEmpty)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = approval.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        var liveChunks = 0
        var receivedText = ""
        var sawDone = false
        while let frame = try await frames.next() {
            let update = try VPItemOutputUpdate(serializedBytes: frame.payload)
            if update.reset { receivedText = "" }
            if !update.chunk.isEmpty {
                receivedText += String(decoding: update.chunk, as: UTF8.self)
                if !update.done { liveChunks += 1 }
            }
            if update.done {
                sawDone = true
                break
            }
        }
        #expect(sawDone)
        #expect(liveChunks >= 1)
        #expect(receivedText == lines)

        let finished = try await follow(threadStream.items, into: started, apply: apply, until: {
            $0.turns[sent.turnID]?.status == .completed
        })
        let completedCommand = try #require(finished.items[commandItem.id])
        #expect(completedCommand.status == .completed)
        #expect(completedCommand.text.isEmpty)

        // Full output is also available after completion via both item.output.subscribe and item.body.
        let replayStream = client.subscribe(.itemOutputSubscribe, VPItemOutputSubscribeRequest.with {
            $0.itemID = commandItem.id
        })
        var postCompleteText = ""
        var postDone = false
        for try await frame in replayStream.items {
            let update = try VPItemOutputUpdate(serializedBytes: frame.payload)
            postCompleteText += String(decoding: update.chunk, as: UTF8.self)
            postDone = update.done
        }
        #expect(postDone)
        #expect(postCompleteText == lines)

        let body: VPItemBodyResponse = try await client.call(.itemBody, VPItemBodyRequest.with {
            $0.itemID = commandItem.id
        })
        #expect(body.text == lines)

        // Verify live command output deltas never entered the SQLite event table (§6.4).
        let page = try host.context.store.events(after: 0, thread: ThreadID(created.threadID), limit: 500)
        let storedTextOps = page?.events.compactMap { entry -> String? in
            if case let .text(op) = entry.payload, op.itemID.rawValue == commandItem.id {
                return op.text
            }
            return nil
        } ?? []
        #expect(storedTextOps.isEmpty)
    }
}
