import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

@Suite struct ConversationContinuityTests {
    @Test func idleShellResumesWithoutAnotherCommit() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let head = try host.context.store.currentSeq()
        #expect(head > 0)
        let resumed = client.subscribe(.shellSubscribe, resume: head)
        let gotAck = try await follow(resumed.items, into: false, timeout: .seconds(2), apply: { confirmed, item in
            let update = try VPShellUpdate(serializedBytes: item.payload)
            if case let .delta(delta) = update.kind {
                confirmed = item.seq == head && delta == VPShellDelta()
            }
        }, until: { $0 })
        #expect(gotAck)
    }

    @Test @MainActor func draftsSurviveRestartDoNotEnterHistoryAndRejectDelayedWrites() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "replay" }).id
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = instance
        })
        let thread = created.threadID
        let id = try #require(ThreadID(validating: thread))
        let before = try host.context.store.currentSeq()
        let registry = ThreadDraftRegistry()
        registry.attach(client)
        let draft = registry.draft(for: thread)
        draft.text = "初稿"
        draft.text = "第二版"
        draft.route = .with { $0.instanceID = instance; $0.model = "model" }
        draft.browserPageRefs = [.init(surfaceID: "tab", label: "private", title: "private", url: "https://example.test/private")]
        await registry.flush()
        #expect(!draft.saveFailed)
        let stored = try #require(try host.context.store.threadDraft(id))
        #expect(stored.revision == 1)
        #expect(try VPThreadDraft(serializedBytes: stored.data ?? Data()).text == "第二版")
        #expect(stored.data?.range(of: Data("private".utf8)) == nil)
        // Workspace preparation can commit after thread.create returns.
        let history = try #require(try host.context.store.events(after: before, limit: 100))
        for event in history.events {
            let encoded = try JSONEncoder().encode(event.payload)
            #expect(encoded.range(of: Data("第二版".utf8)) == nil)
        }
        #expect(try host.context.store.items(in: id, before: nil, limit: 10, maxTextBytes: 10).items.isEmpty)
        registry.attach(nil)
        client.close()
        await host.shutdown()

        let restart = try await fixture.start()
        defer { Task { await restart.shutdown() } }
        let fresh = try await fixture.client()
        defer { fresh.close() }
        let reopened = ThreadDraftRegistry()
        reopened.attach(fresh)
        let restored = reopened.draft(for: thread)
        await reopened.flush()
        #expect(restored.text == "第二版")
        #expect(restored.route?.model == "model")
        #expect(restored.browserPageRefs.isEmpty)
        restored.clear()
        await reopened.flush()

        let late = VPThreadDraftPutRequest.with {
            $0.threadID = thread
            $0.expectedRevision = 1
            $0.draft.text = "late"
        }
        let conflict: VPThreadDraftResponse = try await fresh.call(.threadDraftPut, late)
        #expect(conflict.conflict && conflict.revision == 2 && !conflict.hasDraft)
        var next = late
        next.expectedRevision = 2
        let key = TypeID.make("cmd")
        let saved: VPThreadDraftResponse = try await fresh.call(.threadDraftPut, next, commandID: key)
        let retry: VPThreadDraftResponse = try await fresh.call(.threadDraftPut, next, commandID: key)
        #expect(saved.revision == 3 && !saved.conflict && retry == saved)
    }

    @Test @MainActor func retryAfterUnconfirmedDeliveryCommitsOneTurnAndKeepsOfflineEdits() async throws {
        let fixture = Fixture()
        let host = try await fixture.start(script: .init(turns: [[.message(id: "a", text: "done")]]))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "replay" }).id
        let thread: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = instance
        })
        let registry = ThreadDraftRegistry()
        registry.attach(client)
        let draft = registry.draft(for: thread.threadID)
        draft.text = "first"
        let outgoing = try #require(draft.beginSend(threadID: thread.threadID, delivery: .queue))
        let sent: VPTurnSendResponse = try await client.call(.turnSend, outgoing.request, commandID: outgoing.id)
        // The first host commit succeeded, but the UI never received its receipt.
        registry.attach(nil)
        client.close()
        draft.finish(outgoing.id, accepted: false)
        draft.text = "written offline"
        let reconnected = try await fixture.client()
        defer { reconnected.close() }
        registry.attach(reconnected)
        let retry = try #require(draft.retry())
        let delivered: VPTurnSendResponse = try await reconnected.call(.turnSend, retry.request, commandID: retry.id)
        #expect(delivered == sent)
        draft.finish(retry.id, accepted: true)
        await registry.flush()
        let page: VPThreadPageResponse = try await reconnected.call(.threadPage, VPThreadPageRequest.with { $0.threadID = thread.threadID })
        #expect(page.turns.map(\.id) == [sent.turnID])
        #expect(page.items.filter { $0.kind == .userMessage }.map(\.clientMessageID) == [outgoing.request.message.clientMessageID])
        let stored: VPThreadDraftResponse = try await reconnected.call(.threadDraftGet, VPThreadDraftGetRequest.with { $0.threadID = thread.threadID })
        #expect(stored.draft.text == "written offline")
        #expect(stored.draft.saved.isEmpty)
    }

    @Test func truncationPreservesGraphemes() {
        #expect(EngineStore.truncateUTF8("中文👩🏽‍💻", maxBytes: 12) == "中文")
    }
}
