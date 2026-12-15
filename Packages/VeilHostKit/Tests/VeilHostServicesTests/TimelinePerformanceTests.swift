import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilEngine
@testable import VeilHostServices

@Suite struct TimelinePerformanceTests {
    private func withHost(_ run: (EngineStore, VPClient) async throws -> Void) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        do {
            let client = try await fixture.client()
            defer { client.close() }
            try await run(host.context.store, client)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    private func seed(_ store: EngineStore, count: UInt64, body: String, liveTail: Bool = false,
                      parent: ThreadID? = nil, cutoff: UInt64 = 0) async throws -> ThreadRecord {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let thread = ThreadRecord(id: .make(), lifecycle: .active, pinned: false, workMode: .direct,
                                  workspaceMode: .scratch, workspace: .preparing,
                                  selection: .init(instance: .make()), runtimeMode: .supervised,
                                  forkedFromThreadID: parent, forkedUpToOrdinal: parent == nil ? nil : cutoff,
                                  createdAt: now, updatedAt: now, nextItemOrdinal: cutoff + count + 1)
        try await store.pool.write { db in
            try EngineStore.project(.thread(thread), into: db)
            for ordinal in (cutoff + 1)..<thread.nextItemOrdinal {
                let live = liveTail && ordinal == thread.nextItemOrdinal - 1
                let item = ItemRecord(id: .make(), threadID: thread.id, ordinal: ordinal, kind: .assistantMessage,
                                      status: live ? .inProgress : .completed, textLength: body.utf8.count,
                                      createdAt: now, updatedAt: now)
                try EngineStore.project(.item(item), into: db)
                try EngineStore.project(.text(.init(itemID: item.id, threadID: thread.id, text: body, replace: false)), into: db)
            }
        }
        return thread
    }

    @Test func oversizedLiveTailKeepsPagingAnchor() async throws {
        try await withHost { store, client in
            let body = String(repeating: "🦋", count: 2 * 1024 * 1024)
            let thread = try await seed(store, count: 2, body: body, liveTail: true)
            let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
                $0.threadID = thread.id.rawValue
                $0.window = 2
            })
            defer { client.cancel(stream: stream.sid) }
            var iterator = stream.items.makeAsyncIterator()
            let first = try #require(await iterator.next())
            let message = try VPThreadUpdate(serializedBytes: first.payload)
            let anchor = try #require(message.snapshot.items.first)
            #expect(message.snapshot.hasMoreBefore_p && anchor.ordinal == 2)
            #expect(anchor.status == .inProgress && anchor.textTruncated)
            #expect(!anchor.text.isEmpty && body.hasPrefix(anchor.text))
            #expect(try ThreadSubscription.wireBytes(of: message) <= ThreadSubscription.maxSnapshotWireBytes)
            #expect(try store.itemText(ItemID(anchor.id)) == body)
            let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
                $0.threadID = thread.id.rawValue
                $0.beforeOrdinal = anchor.ordinal
            })
            #expect(page.items.map(\.ordinal) == [1])
            let tail: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
                $0.threadID = thread.id.rawValue
                $0.limit = 1
            })
            #expect(tail.items == [anchor] && tail.hasMoreBefore_p)
        }
    }

    @Test func largePagesResumeWithoutGapsOrDuplicates() async throws {
        try await withHost { store, client in
            let body = String(repeating: "x", count: 32 * 1024)
            let thread = try await seed(store, count: 500, body: body)
            for limit: UInt32 in [256, 500] {
                var before: UInt64 = 501
                while before > 1 {
                    let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
                        $0.threadID = thread.id.rawValue
                        $0.beforeOrdinal = before
                        $0.limit = limit
                    })
                    let first = try #require(page.items.first?.ordinal)
                    try #require(first > 0 && first < before)
                    #expect(page.items.map(\.ordinal) == Array(first..<before))
                    #expect(page.hasMoreBefore_p == (first > 1))
                    #expect(try page.serializedData().count <= ThreadSubscription.maxFrameWireBytes)
                    before = first
                }
            }
        }
    }

    @Test func budgetProbesOnlyShortenCompletedText() async throws {
        try await withHost { store, client in
            let body = String(repeating: "长消息 👩🏽‍💻", count: 1_600)
            let thread = try await seed(store, count: 40, body: body, liveTail: true)
            let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
                $0.threadID = thread.id.rawValue
                $0.window = 40
            })
            defer { client.cancel(stream: stream.sid) }
            var iterator = stream.items.makeAsyncIterator()
            let first = try #require(await iterator.next())
            let message = try VPThreadUpdate(serializedBytes: first.payload)
            #expect(try ThreadSubscription.wireBytes(of: message) <= ThreadSubscription.maxSnapshotWireBytes)
            let items = message.snapshot.items
            #expect(message.snapshot.hasMoreBefore_p && items.count > 1)
            let live = try #require(items.last)
            #expect(live.status == .inProgress && !live.textTruncated && live.text == body)
            #expect(items.dropLast().allSatisfy { $0.textTruncated && !$0.text.isEmpty && body.hasPrefix($0.text) })
            let preview = try #require(items.first)
            #expect(try store.itemText(ItemID(preview.id)) == body)
        }
    }

    /// THR-02. Measure the first VP packet and an older page, excluding
    /// host startup, seeding and the first warm-up. Run in release mode.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_TIMELINE_PERF"] == "1"))
    func longThreadWindows() async throws {
        try await withHost { store, client in
            let body = String(repeating: "Detailed notes on the project. ", count: 32)
            let root = try await seed(store, count: 10_000, body: body)
            let fork = try await seed(store, count: 10, body: body, parent: root.id, cutoff: 9_900)
            for thread in [root, fork] {
                for window in [UInt32(40), 500] {
                    try await measure(thread, window: window, client: client)
                }
            }
        }
    }

    private func measure(_ thread: ThreadRecord, window: UInt32, client: VPClient) async throws {
        var opens: [Duration] = [], pages: [Duration] = []
        for run in 0...21 {
            let start = ContinuousClock.now
            let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
                $0.threadID = thread.id.rawValue
                $0.window = window
            })
            var iterator = stream.items.makeAsyncIterator()
            let first = try #require(await iterator.next())
            if run > 0 { opens.append(start.duration(to: .now)) }
            client.cancel(stream: stream.sid)
            let snapshot = try VPThreadUpdate(serializedBytes: first.payload).snapshot
            #expect(snapshot.items.last?.ordinal == thread.nextItemOrdinal - 1)
            let before = try #require(snapshot.items.first?.ordinal)
            let pageStart = ContinuousClock.now
            let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
                $0.threadID = thread.id.rawValue
                $0.beforeOrdinal = before
                $0.limit = 100
            })
            if run > 0 { pages.append(pageStart.duration(to: .now)) }
            #expect(page.items.count == 100 && page.items.last?.ordinal == before - 1)
        }
        let name = thread.forkedFromThreadID == nil ? "root" : "fork"
        print("timeline \(name) window=\(window) open p50=\(opens.sorted()[10]) p95=\(opens.sorted()[19]) page p50=\(pages.sorted()[10])")
    }
}
