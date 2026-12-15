import Foundation
import os
import Testing
import VeilProtocol
@testable import VeilEngine

private func temporaryStore() throws -> (EngineStore, String) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-tests-\(UUID().uuidString)").path
    let path = (directory as NSString).appendingPathComponent("host.sqlite")
    return (try EngineStore(path: path), path)
}

private let config = EngineConfig(worktreesRoot: "/tmp/wt", scratchRoot: "/tmp/scratch")
private let codex = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bd")

private func codexInstance() -> InstanceRecord {
    var capabilities = Capabilities(permissionModes: [.supervised, .autoAcceptEdits])
    capabilities.resume = true
    return InstanceRecord(id: codex, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: capabilities, models: [])
}

@Suite struct ProcessorTests {
    @Test func snapshotOverflowSignalsGapEvenWhenProducerStops() async {
        let bus = EventBus()
        let subscriber = bus.subscribeForCatchUp(bufferLimit: 2)
        for seq in UInt64(1)...3 {
            bus.publish(.init(events: [.init(seq: seq, payload: .instance(codexInstance()))]))
        }
        bus.unsubscribe(subscriber.id)
        var received: [UInt64] = []
        for await commit in subscriber.stream { received.append(commit.lastSeq) }
        #expect(received == [2, 3])
    }

    @Test func privatePagesStayLiveButNeverPersistNavigationOrRestoreAfterRestart() async throws {
        let (store, _) = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "boot", effects: nil)
        let page = SurfaceID.make(), normal = SurfaceID.make()
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: normal, threadID: nil, origin: .user, url: "https://example.org"))))
        try await processor.submit(.browser(.pageOpened(BrowserPageSeed(id: page, threadID: nil, origin: .user,
                                                                         url: "https://private.invalid/initial", incognito: true))))
        try await processor.submit(.browser(.pageUpdated(page: page, url: "https://private.invalid/next", title: "Secret title")))
        let current = await processor.read { $0.browserPages[page] }
        #expect(current?.title == "Secret title")
        #expect(current?.url == "https://private.invalid/next")
        let restarted = try CommandProcessor(store: store, config: config, bootID: "restart", effects: nil)
        #expect(await restarted.read { $0.browserPages[page] == nil })
        #expect(await restarted.read { $0.browserPages[normal]?.url } == "https://example.org")
        try await processor.submit(.browser(.pageClosed(page: page)))
        #expect(await processor.read { $0.browserPages[page]?.title } == "")
        let rows = try await store.pool.read { db in
            try Data.fetchAll(db, sql: "SELECT payload FROM event WHERE kind = 'browser_page' UNION ALL SELECT data FROM browser_page")
        }
        #expect(rows.count == 5)
        for row in rows {
            let text = String(decoding: row, as: UTF8.self)
            #expect(!text.contains("private.invalid"))
            #expect(!text.contains("Secret title"))
        }
    }

    @Test func commitsSurviveReloadAndProcessBoundEffectsAreDropped() async throws {
        let (store, _) = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "boot-1", effects: nil)
        try await processor.submit(.upsertInstances([codexInstance()]))
        let project = try await processor.submit(.addProject(rootPath: "/tmp/p", name: "p", git: GitInfo(isRepository: true, currentBranch: "main")), origin: .local)
        guard case let .project(projectID, _) = project.result else { Issue.record("no project"); return }
        let created = try await processor.submit(.createThread(NewThread(projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: codex),
                                                                       initialMessage: MessageInput(text: "Hello there"))), origin: .local)
        guard case let .thread(threadID, turn?) = created.result else { Issue.record("no thread"); return }
        let sessionID = try #require(await processor.read { $0.turns[turn]?.sessionID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .turnStarted(nativeTurnID: "n")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .textDelta(nativeItemID: "m", kind: .assistantMessage, text: "Hi ")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turn, event: .textDelta(nativeItemID: "m", kind: .assistantMessage, text: "there")),
        ]))

        let live = await processor.read { $0 }
        let sameBoot = try store.load(config: config, bootID: "boot-1")
        #expect(sameBoot.state.threads == live.threads)
        #expect(sameBoot.state.turns == live.turns)
        #expect(sameBoot.state.items == live.items)
        #expect(sameBoot.state.sessions == live.sessions)
        #expect(sameBoot.outbox.map(\.effect.name) == ["checkpoint.before", "startTurn"])

        let nextBoot = try store.load(config: config, bootID: "boot-2")
        #expect(nextBoot.outbox.map(\.effect.name) == ["checkpoint.before"])

        let snapshot = try #require(try store.threadSnapshot(threadID, window: 10, maxTextBytes: 4))
        // Completed items are truncated; the streaming one is always whole.
        #expect(snapshot.items.map(\.text) == ["Hell", "Hi there"])
        #expect(snapshot.items.map(\.truncated) == [true, false])
        #expect(try store.itemText(snapshot.items[0].item.id) == "Hello there")
        let currentSeq = try store.currentSeq()
        #expect(snapshot.seq == currentSeq)
        #expect(snapshot.turns.map(\.id) == [turn])
    }

    @Test func duplicateCommandIDsAreIdempotent() async throws {
        let (store, _) = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        try await processor.submit(.upsertInstances([codexInstance()]))
        let id = CommandID.make()
        let command = Command.addProject(rootPath: "/tmp/q", name: "q", git: GitInfo(isRepository: false))
        let first = try await processor.submit(command, origin: .local, id: id)
        let seqAfterFirst = try store.currentSeq()
        let second = try await processor.submit(command, origin: .local, id: id)
        #expect(first == second)
        #expect(try store.currentSeq() == seqAfterFirst)
    }

    @Test func busPublishesAfterCommitInSeqOrder() async throws {
        let (store, _) = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        let (_, stream) = processor.bus.subscribe()
        try await processor.submit(.upsertInstances([codexInstance()]))
        try await processor.submit(.addProject(rootPath: "/tmp/r", name: "r", git: GitInfo(isRepository: false)), origin: .local)
        var iterator = stream.makeAsyncIterator()
        let first = try #require(await iterator.next())
        let second = try #require(await iterator.next())
        #expect(second.events.first!.seq == first.lastSeq + 1)
        let persisted = try #require(try store.events(after: 0, limit: 100))
        #expect(persisted.events.map(\.seq) == (first.events + second.events).map(\.seq))
    }

    @Test func threadScopedEventsResumeFromACursor() async throws {
        let (store, _) = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        try await processor.submit(.upsertInstances([codexInstance()]))
        let project = try await processor.submit(.addProject(rootPath: "/tmp/s", name: "s", git: GitInfo(isRepository: false)), origin: .local)
        guard case let .project(projectID, _) = project.result else { return }
        let a = try await processor.submit(.createThread(NewThread(projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: codex))),
                                           origin: .local)
        let cursor = a.seq
        let b = try await processor.submit(.createThread(NewThread(projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: codex))),
                                           origin: .local)
        guard case let .thread(threadA, _) = a.result, case let .thread(threadB, _) = b.result else { return }
        try await processor.submit(.setLifecycle(threadID: threadA, lifecycle: nil, pinned: true), origin: .local)
        let forA = try #require(try store.events(after: cursor, thread: threadA, limit: 10))
        #expect(forA.events.count == 1)
        #expect(forA.events.allSatisfy { $0.payload.threadIDs == [threadA] })
        #expect(forA.head == (try store.currentSeq()))
        #expect(try store.events(after: 0, thread: threadB, limit: 0) == nil)
        #expect(try store.events(after: UInt64.max, limit: 10) == nil)
        #expect(try store.events(after: (try store.currentSeq()) + 10, limit: 10) == nil)
    }

    @Test func nativeChildOutsideSnapshotWindowKeepsItsLatestResult() async throws {
        let (store, _) = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        try await processor.submit(.upsertInstances([codexInstance()]))
        let project = try await processor.submit(.addProject(rootPath: "/tmp/review", name: "review", git: GitInfo(isRepository: false)), origin: .local)
        guard case let .project(projectID, _) = project.result else { Issue.record("no project"); return }
        let created = try await processor.submit(.createThread(NewThread(projectID: projectID, workspaceMode: .main,
            selection: ModelSelection(instance: codex), initialMessage: MessageInput(text: "review"))), origin: .local)
        guard case let .thread(thread, turn?) = created.result else { Issue.record("no turn"); return }
        let session = try #require(await processor.read { $0.turns[turn]?.sessionID })
        var details = ToolCallDetails(tool: "spawnAgent", argumentsSummary: "test")
        details.subagent = NativeSubagent(driver: "codex", name: "reviewer")
        var child = AgentItem(nativeID: "agent", kind: .toolCall, toolCall: details)
        child.subagentContext = [.init(.task, "review the entire project"), .init(.action, "Read", ordinal: 1),
                                 .init(.message, "hel", ordinal: 2), .init(.message, "lo", ordinal: 2, append: true)]
        func event(_ value: AgentEvent) -> AgentEventEnvelope {
            AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn, event: value)
        }
        try await processor.submit(.agentEvents([event(.turnStarted(nativeTurnID: "first")), event(.itemStarted(child)),
            event(.textDelta(nativeItemID: "m", kind: .assistantMessage, text: "parent"))]))
        child.status = .completed
        child.toolCall?.resultSummary = "done"
        child.toolCall?.subagent?.reportedOutcome = true
        let delivery = String(repeating: "完成", count: 5000)
        child.subagentContext = [.init(.result, delivery)]
        try await processor.submit(.agentEvents([event(.itemCompleted(child))]))
        let snapshot = try #require(try store.threadSnapshot(thread, window: 1, maxTextBytes: 256))
        #expect(snapshot.items.map(\.text) == ["parent"])
        #expect(snapshot.earlierTools.count == 1)
        #expect(snapshot.earlierTools.first?.toolCall == child.toolCall)
        #expect(snapshot.earlierTools.first?.status == .completed)
        let id = try #require(snapshot.earlierTools.first?.id)
        let page = try #require(try store.subagentContext(id, before: 0, limit: 1))
        #expect(page.task == "review the entire project" && page.result == delivery)
        #expect(page.steps.map(\.text) == ["hello"] && page.steps.first?.isMessage == true && page.hasMore)
        let earlier = try #require(try store.subagentContext(id, before: 2, limit: 1))
        #expect(earlier.steps.map(\.text) == ["Read"] && earlier.steps.first?.isMessage == false)
        #expect(!earlier.hasMore && earlier.result == nil && earlier.task == nil)
    }

    @Test func snapshotRespectsUTF8ByteBudgetForMultibyteText() async throws {
        let (store, _) = try temporaryStore()
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        try await processor.submit(.upsertInstances([codexInstance()]))
        let created = try await processor.submit(.createThread(NewThread(projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: codex),
                                                                       initialMessage: MessageInput(text: "你好世界👋"))), origin: .local)
        guard case let .thread(threadID, _) = created.result else { Issue.record("no thread"); return }
        let snapshot = try #require(try store.threadSnapshot(threadID, window: 10, maxTextBytes: 6))
        #expect(snapshot.items.count == 1)
        #expect(snapshot.items[0].text.utf8.count <= 6)
        #expect(snapshot.items[0].truncated)
    }
}

@Suite struct DomainCodingTests {
    @Test func modelInfoRoundTrips() throws {
        let basic = ModelInfo(id: "gpt-5", displayName: "GPT-5", isDefault: true, efforts: ["low", "high"], defaultEffort: "low")
        #expect(try JSONDecoder().decode(ModelInfo.self, from: JSONEncoder().encode(basic)) == basic)
        let current = ModelInfo(id: "m", hidden: true, serviceTiers: [.init(id: "priority", displayName: "Fast", description: "Quicker")],
                                defaultServiceTier: "priority")
        #expect(try JSONDecoder().decode(ModelInfo.self, from: JSONEncoder().encode(current)) == current)
    }

    @Test func instanceRecordRoundTrips() throws {
        let id = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bd")
        var current = InstanceRecord(id: id, driver: "codex", authMode: .vendorCLI, state: .unsupported, capabilities: Capabilities(),
                                     models: [], version: "0.147.0", executablePath: "/opt/homebrew/bin/codex", installSource: .homebrew)
        current.account = AccountInfo(kind: "chatgpt", plan: "plus", usage: [.init(usedPercent: 31, windowMinutes: 10080, resetsAt: Date(timeIntervalSince1970: 1_797_227_216))])
        #expect(try JSONDecoder().decode(InstanceRecord.self, from: JSONEncoder().encode(current)) == current)
    }
}

@Suite struct EffectWorkerTests {
    final class Recorder: EffectExecutor {
        let log = OSAllocatedUnfairLock(initialState: [String]())
        func execute(_ entry: OutboxEntry) async -> Command {
            if entry.lane == "thread:a" { try? await Task.sleep(nanoseconds: 2_000_000) }
            log.withLock { $0.append("\(entry.lane):\(entry.id.rawValue.suffix(1))") }
            return .effectCompleted
        }
    }

    private func entry(_ lane: String, _ suffix: String) -> OutboxEntry {
        OutboxEntry(id: EffectID("eff_01jf3q6z9ve2s8x4tqk5m7c0b\(suffix)"), lane: lane,
                    effect: .interruptTurn(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), turnID: TurnID("trn_x")), bootID: "b", createdAt: Date())
    }

    @Test func lanesAreSerialAndWaitForStart() async throws {
        let worker = EffectWorker()
        let recorder = Recorder()
        let completed = OSAllocatedUnfairLock(initialState: [EffectID]())
        worker.enqueue([entry("thread:a", "1"), entry("thread:a", "2"), entry("thread:b", "3"), entry("thread:a", "4")])
        try await Task.sleep(nanoseconds: 10_000_000)
        #expect(recorder.log.withLock { $0 }.isEmpty)
        worker.start(executor: recorder) { envelope in
            completed.withLock { $0.append(envelope.completesEffect!) }
            return CommandReceipt(commandID: envelope.id, seq: 0, result: .none)
        }
        for _ in 0..<200 where completed.withLock({ $0.count }) < 4 { try await Task.sleep(nanoseconds: 5_000_000) }
        let order = recorder.log.withLock { $0 }
        #expect(order.filter { $0.hasPrefix("thread:a") } == ["thread:a:1", "thread:a:2", "thread:a:4"])
        #expect(order.contains("thread:b:3"))
        #expect(worker.pendingCount == 0)
    }
}

@Suite struct ChunkedStreamingAndPruneTests {
    @Test func chunkedTextAppendsConsolidateOnCompletionAndAvoidWALAmplification() async throws {
        let (store, path) = try temporaryStore()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let processor = try CommandProcessor(store: store, config: config, bootID: "b", effects: nil)
        try await processor.submit(.upsertInstances([codexInstance()]))
        let project = try await processor.submit(
            .addProject(rootPath: "/tmp/p-stream", name: "p", git: GitInfo(isRepository: false)),
            origin: .local
        )
        guard case let .project(projectID, _) = project.result else {
            Issue.record("expected project")
            return
        }
        let created = try await processor.submit(.createThread(NewThread(
            projectID: projectID,
            workspaceMode: .main,
            selection: ModelSelection(instance: codex),
            initialMessage: MessageInput(text: "Write long output")
        )), origin: .local)
        guard case let .thread(threadID, firstTurn?) = created.result else {
            Issue.record("expected initial thread and turn")
            return
        }
        let sessionID = try #require(await processor.read { $0.turns[firstTurn]?.sessionID })
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .turnStarted(nativeTurnID: "nt-1")),
        ]))
        for index in 0..<10 {
            try await processor.submit(.agentEvents([
                AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn,
                                   event: .textDelta(nativeItemID: "m-stream", kind: .assistantMessage, text: "chunk-\(index) ")),
            ]))
        }

        let expectedInProgress = (0..<10).map { "chunk-\($0) " }.joined()
        let streamingSnap = try #require(try store.threadSnapshot(threadID, window: 10, maxTextBytes: 4))
        let streamingItem = try #require(streamingSnap.items.last)
        #expect(streamingItem.text == expectedInProgress)
        #expect(!streamingItem.truncated)
        #expect(try store.itemText(streamingItem.item.id) == expectedInProgress)
        #expect(try store.item(streamingItem.item.id)?.text == expectedInProgress)
        let paged = try store.items(in: threadID, before: nil, limit: 10, maxTextBytes: 1024)
        #expect(paged.items.last?.text == expectedInProgress)
        let searched = try store.readTimeline(in: threadID, query: "chunk-7", limit: 10, maxTextBytes: 1024)
        #expect(searched.items.first?.text == expectedInProgress)
        let chunkRows = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item_text_chunk WHERE item_id = ?", arguments: [streamingItem.item.id.rawValue])
        }
        #expect(chunkRows == 10)

        // Same-commit final delta + item/turn completion must consolidate chunks into item.text.
        let finalized = AgentItem(nativeID: "m-stream", kind: .assistantMessage, status: .completed)
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn,
                               event: .textDelta(nativeItemID: "m-stream", kind: .assistantMessage, text: "done")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .itemCompleted(finalized)),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: firstTurn, event: .turnCompleted(.completed)),
        ]))
        let finalText = expectedInProgress + "done"
        #expect(try store.itemText(streamingItem.item.id) == finalText)
        let remainingAfterComplete = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item_text_chunk WHERE item_id = ?", arguments: [streamingItem.item.id.rawValue])
        }
        #expect(remainingAfterComplete == 0)

        // Recovery after restart must also consolidate open inProgress chunks.
        let sent = try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: "Second turn"), delivery: .queue, route: nil), origin: .local)
        guard case let .sent(secondTurn, _, _) = sent.result else {
            Issue.record("expected second turn")
            return
        }
        try await processor.submit(.agentEvents([
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: secondTurn, event: .turnStarted(nativeTurnID: "nt-2")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: secondTurn,
                               event: .textDelta(nativeItemID: "m-crash", kind: .assistantMessage, text: "before-")),
            AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: secondTurn,
                               event: .textDelta(nativeItemID: "m-crash", kind: .assistantMessage, text: "crash")),
        ]))
        let crashItemID = try #require(await processor.read { $0.item(nativeID: "m-crash", turnID: secondTurn)?.id })
        let restarted = try CommandProcessor(store: store, config: config, bootID: "b2", effects: nil)
        try await restarted.submit(.recoverAfterRestart)
        #expect(try store.itemText(crashItemID) == "before-crash")
        let remainingAfterRecover = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item_text_chunk WHERE item_id = ?", arguments: [crashItemID.rawValue])
        }
        #expect(remainingAfterRecover == 0)

        // WAL amplification measurement on dedicated SQLite stores with autocheckpoint disabled.
        func measureWAL(initialBytes: Int) async throws -> Int {
            let walDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-wal-\(UUID().uuidString.prefix(8))").path
            let walDBPath = (walDir as NSString).appendingPathComponent("wal.sqlite")
            defer { try? FileManager.default.removeItem(atPath: walDir) }
            let walStore = try EngineStore(path: walDBPath)
            let walProcessor = try CommandProcessor(store: walStore, config: config, bootID: "w", effects: nil)
            try await walProcessor.submit(.upsertInstances([codexInstance()]))
            let walProject = try await walProcessor.submit(
                .addProject(rootPath: "/tmp/p-wal-\(initialBytes)", name: "p", git: GitInfo(isRepository: false)),
                origin: .local
            )
            guard case let .project(walProjectID, _) = walProject.result else {
                Issue.record("no project")
                return 0
            }
            let walThread = try await walProcessor.submit(.createThread(NewThread(
                projectID: walProjectID, workspaceMode: .main, selection: ModelSelection(instance: codex)
            )), origin: .local)
            guard case let .thread(walThreadID, _) = walThread.result else { Issue.record("no thread"); return 0 }
            let walSent = try await walProcessor.submit(.sendMessage(threadID: walThreadID, message: MessageInput(text: "go"), delivery: .queue, route: nil), origin: .local)
            guard case let .sent(walTurnID, _, _) = walSent.result else { Issue.record("no turn"); return 0 }
            let walSessionID = try #require(await walProcessor.read { $0.turns[walTurnID]?.sessionID })
            try await walProcessor.submit(.agentEvents([
                AgentEventEnvelope(threadID: walThreadID, sessionID: walSessionID, turnID: walTurnID, event: .turnStarted(nativeTurnID: "nt-w")),
                AgentEventEnvelope(threadID: walThreadID, sessionID: walSessionID, turnID: walTurnID,
                                   event: .textDelta(nativeItemID: "m-wal", kind: .assistantMessage, text: String(repeating: "X", count: initialBytes))),
            ]))
            try await walStore.pool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
            let chunkPayload = String(repeating: "Y", count: 128)
            for _ in 0..<128 {
                try await walProcessor.submit(.agentEvents([
                    AgentEventEnvelope(threadID: walThreadID, sessionID: walSessionID, turnID: walTurnID,
                                       event: .textDelta(nativeItemID: "m-wal", kind: .assistantMessage, text: chunkPayload)),
                ]))
            }
            return ((try? FileManager.default.attributesOfItem(atPath: walDBPath + "-wal")[.size]) as? NSNumber)?.intValue ?? 0
        }

        let wal4K = try await measureWAL(initialBytes: 4 * 1024)
        let wal128K = try await measureWAL(initialBytes: 128 * 1024)
        #expect(wal128K > 0 && wal128K < 8 * 1024 * 1024, "expected bounded WAL < 8 MiB, got \(wal128K) bytes")
        #expect(abs(wal128K - wal4K) < 128 * 1024, "expected O(1) WAL independent of initial text (4K=\(wal4K), 128K=\(wal128K))")
    }

    @Test func commandProcessorPrunesEventsAndReceiptsInBatchesAtRuntime() async throws {
        let (store, path) = try temporaryStore()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let processor = try CommandProcessor(
            store: store,
            config: config,
            bootID: "b",
            effects: nil,
            retainedEvents: 8,
            retainedReceipts: 4,
            pruneBatchLimit: 10,
            pruneIntervalCommits: 4
        )
        var newestCommandIDs: [CommandID] = []
        for idx in 0..<24 {
            let cmdID = CommandID.make()
            newestCommandIDs.append(cmdID)
            _ = try await processor.submit(
                .addProject(rootPath: "/tmp/proj-\(idx)", name: "p\(idx)", git: GitInfo(isRepository: false)),
                origin: .local,
                id: cmdID
            )
        }
        let oldest = try store.oldestRetainedSeq()
        let current = try store.currentSeq()
        #expect(oldest > 1)
        #expect(current - oldest <= 16)
        for recentID in newestCommandIDs.suffix(4) {
            #expect(try store.receipt(for: recentID) != nil)
        }
    }
}
