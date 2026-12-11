import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilTransport
@testable import VeilHostServices

/// THR-04 over the socket: referencing another thread with `@thread` sends the
/// agent a compact brief ahead of the message, and the item carries the refs.
@Suite(.serialized) struct ThreadRefEndToEndTests {
    @Test func referencedThreadArrivesAsABriefAheadOfTheMessage() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" }).id

        // The referenced thread finishes first, so its brief has something to say.
        let referenced: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replay }
            $0.runtimeMode = .fullAccess
            $0.title = "Tidy the parser"
            $0.initialMessage = .with { $0.text = "Rewrite the parser"; $0.clientMessageID = "local-a" }
        })
        let threadA = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = referenced.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        _ = try await follow(threadA.items, into: ThreadModel(), apply: apply, until: { model in
            model.activeTurn == nil && model.turns.values.contains { $0.status == .completed }
        })

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replay }
            $0.runtimeMode = .fullAccess
        })
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with {
                $0.text = "Do it differently here"
                $0.clientMessageID = "local-b"
                $0.threadRefs = [referenced.threadID]
            }
        })
        let threadB = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let model = try await follow(threadB.items, into: ThreadModel(), apply: apply, until: { model in
            model.activeTurn == nil && model.turns.values.contains { $0.status == .completed }
        })

        // The message item carries the reference for the timeline.
        let message = try #require(model.timeline.first { $0.kind == .userMessage })
        #expect(message.threadRefs == [referenced.threadID])
        // The replay echo shows what reached the agent: the brief ahead of the
        // message, naming the referenced thread, marked as background.
        let echoed = model.timeline.filter { [.reasoning, .assistantMessage].contains($0.kind) }.map(\.text).joined(separator: "\n")
        // The replay echo quotes the first line of what it received; that the
        // reference block opens it proves the brief went ahead of the message.
        // What the block carries is covered in ThreadRefReaderTests.
        #expect(echoed.contains("<veil_thread_reference id=\"\(referenced.threadID)\">"))
        client.close()
    }

    @Test func referencingAnUnknownThreadIsRejected() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" }).id
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = replay }
        })
        do {
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.message = .with { $0.text = "hi"; $0.threadRefs = ["thr_01jf3q6z9ve2s8x4tqk5m7c0bd"] }
            })
            Issue.record("expected thread.not_found")
        } catch {
            #expect(String(describing: error).contains("thread.not_found"))
        }
        client.close()
    }
}
