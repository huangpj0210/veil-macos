import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

/// Opt-in baseline benchmarks for VeilEngine & EngineStore hot paths (`VEIL_PERF_BASELINE=1`).
@Suite struct EnginePerformanceBaselineTests {
    private static let enabled = ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"

    private static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    /// One command touching one thread must not cost more as history grows:
    /// `decide` gets a copy of the state, so resident maps must not be copied whole (§6.3).
    @Test(.enabled(if: enabled))
    func decideCostDoesNotGrowWithResidentThreads() throws {
        func perCommandMillis(threads count: Int) throws -> Double {
            var state = EngineState(config: EngineConfig(worktreesRoot: "/tmp/w", scratchRoot: "/tmp/s"), bootID: "perf")
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            var target: ThreadID?
            for index in 0..<count {
                let record = ThreadRecord(id: .make(), lifecycle: .active, pinned: false, workMode: .direct, workspaceMode: .scratch,
                                          workspace: .preparing, selection: ModelSelection(instance: .make()), runtimeMode: .supervised,
                                          createdAt: now, updatedAt: now)
                state.threads[record.id] = record
                if index == count / 2 { target = record.id }
            }
            let thread = try #require(target)
            let rounds = 200
            let start = ContinuousClock.now
            for round in 0..<rounds {
                let envelope = CommandEnvelope(id: .make(), origin: .local, issuedAt: now.addingTimeInterval(Double(round)),
                                               command: .setLifecycle(threadID: thread, lifecycle: .active, pinned: round.isMultiple(of: 2)))
                state = try Decider.decide(envelope, state: state).state
            }
            return Self.millis(start.duration(to: .now)) / Double(rounds)
        }
        let small = try perCommandMillis(threads: 1_000)
        let large = try perCommandMillis(threads: 20_000)
        print(String(format: "BASELINE decide per command: 1k threads=%.4fms 20k threads=%.4fms (ratio=%.1fx)", small, large, large / max(small, 0.0001)))
        // A whole-map copy made this ratio about 20x (linear in threads).
        #expect(large < small * 5)
    }

    @Test(.enabled(if: enabled))
    func storeStreamingTextThroughput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("veil-perf-text-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let thread = ThreadRecord(
            id: .make(), lifecycle: .active, pinned: false, workMode: .direct,
            workspaceMode: .scratch, workspace: .preparing,
            selection: ModelSelection(instance: .make()), runtimeMode: .supervised,
            createdAt: now, updatedAt: now
        )
        let itemSingle = ItemRecord(
            id: .make(), threadID: thread.id, turnID: nil, ordinal: 1,
            kind: .assistantMessage, status: .inProgress, textLength: 0,
            createdAt: now, updatedAt: now
        )
        let itemBatch = ItemRecord(
            id: .make(), threadID: thread.id, turnID: nil, ordinal: 2,
            kind: .assistantMessage, status: .inProgress, textLength: 0,
            createdAt: now, updatedAt: now
        )
        try store.pool.write { db in
            try EngineStore.project(.thread(thread), into: db)
            try EngineStore.project(.item(itemSingle), into: db)
            try EngineStore.project(.item(itemBatch), into: db)
        }

        let deltaText = "chunk-payload-text-0123456789abcdef\n"

        // 1. 1,000 sequential single-transaction TextOp writes (simulating 1 commit per token chunk)
        let singleStart = ContinuousClock.now
        for _ in 0..<1_000 {
            try store.pool.write { db in
                try EngineStore.project(.text(TextOp(itemID: itemSingle.id, threadID: thread.id, text: deltaText, replace: false)), into: db)
            }
        }
        var finalizedSingle = itemSingle
        finalizedSingle.status = .completed
        try store.pool.write { db in
            try EngineStore.project(.item(finalizedSingle), into: db)
        }
        let singleMs = Self.millis(singleStart.duration(to: .now))

        // 2. 1 batched transaction of 1,000 TextOp writes + consolidation
        let batchStart = ContinuousClock.now
        try store.pool.write { db in
            for _ in 0..<1_000 {
                try EngineStore.project(.text(TextOp(itemID: itemBatch.id, threadID: thread.id, text: deltaText, replace: false)), into: db)
            }
            var finalizedBatch = itemBatch
            finalizedBatch.status = .completed
            try EngineStore.project(.item(finalizedBatch), into: db)
        }
        let batchMs = Self.millis(batchStart.duration(to: .now))

        #expect(try store.itemText(itemSingle.id)?.utf8.count == 1_000 * deltaText.utf8.count)
        #expect(try store.itemText(itemBatch.id)?.utf8.count == 1_000 * deltaText.utf8.count)
        print(String(
            format: "BASELINE EngineStore 1000 TextOps: single_tx=%.2fms (%.2fms/op) batched_tx=%.2fms (ratio=%.1fx)",
            singleMs, singleMs / 1000.0, batchMs, singleMs / max(batchMs, 0.001)
        ))
    }

    @Test(.enabled(if: enabled))
    func storeColdLoadLargeDatabase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("veil-perf-load-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let instanceID = InstanceID.make()
        let instance = InstanceRecord(
            id: instanceID, driver: "codex", authMode: .vendorCLI, state: .ready,
            capabilities: Capabilities(permissionModes: [.supervised, .autoAcceptEdits]), models: []
        )

        try store.pool.write { db in
            try EngineStore.project(.instance(instance), into: db)
            for tIdx in 0..<100 {
                let tID = ThreadID.make()
                let trn1 = TurnID.make()
                let trn2 = TurnID.make()
                let thread = ThreadRecord(
                    id: tID, projectID: nil, lifecycle: .active, pinned: false, workMode: .direct,
                    workspaceMode: .scratch, workspace: .ready(path: "/tmp/\(tIdx)", branch: nil, isGit: false),
                    selection: ModelSelection(instance: instanceID), runtimeMode: .supervised,
                    createdAt: now, updatedAt: now, nextItemOrdinal: 101, nextTurnOrdinal: 3, lastTurnID: trn2
                )
                try EngineStore.project(.thread(thread), into: db)
                let turn1 = TurnRecord(
                    id: trn1, threadID: tID, ordinal: 1, status: .completed,
                    selection: ModelSelection(instance: instanceID), isRouted: false,
                    inputItemIDs: [], queuedAt: now, startedAt: now, completedAt: now
                )
                let turn2 = TurnRecord(
                    id: trn2, threadID: tID, ordinal: 2, status: .completed,
                    selection: ModelSelection(instance: instanceID), isRouted: false,
                    inputItemIDs: [], queuedAt: now, startedAt: now, completedAt: now
                )
                try EngineStore.project(.turn(turn1), into: db)
                try EngineStore.project(.turn(turn2), into: db)
                for iIdx in 0..<100 {
                    let turnForItem = iIdx < 50 ? trn1 : trn2
                    let item = ItemRecord(
                        id: .make(), threadID: tID, turnID: turnForItem, ordinal: UInt64(iIdx + 1),
                        kind: iIdx % 2 == 0 ? .userMessage : .assistantMessage, status: .completed,
                        textLength: 120, createdAt: now, updatedAt: now
                    )
                    try EngineStore.project(.item(item), into: db)
                }
                if tIdx < 50 {
                    let req = RequestRecord(
                        id: .make(), threadID: tID, presentThreadID: tID, turnID: trn2,
                        itemID: nil, sessionID: nil, nativeID: "r-\(tIdx)", kind: .commandApproval,
                        risk: .low, status: tIdx < 5 ? .open : .resolved, command: "ls", cwd: "/tmp",
                        reason: nil, paths: [], options: [], questions: [], createdAt: now
                    )
                    try EngineStore.project(.request(req), into: db)
                }
            }
        }

        let cfg = EngineConfig(worktreesRoot: root.path + "/wt", scratchRoot: root.path + "/scratch")
        var durations: [Double] = []
        for idx in 0..<5 {
            let t0 = ContinuousClock.now
            let loaded = try store.load(config: cfg, bootID: "bench-\(idx)")
            durations.append(Self.millis(t0.duration(to: .now)))
            #expect(loaded.state.threads.count == 100)
            #expect(loaded.state.turns.count == 100)
            #expect(loaded.state.items.count == 5000)
        }
        durations.sort()
        print(String(
            format: "BASELINE EngineStore cold load (100 threads, 10k items): p50=%.2fms p95=%.2fms",
            Self.percentile(durations, 0.50), Self.percentile(durations, 0.95)
        ))
    }

    @Test(.enabled(if: enabled))
    func deciderStreamingThroughput() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        var targetThread: ThreadID!
        var targetTurn: TurnID!

        // Populate 100 threads, 200 turns, 2,000 items
        for tIdx in 0..<100 {
            let (tid, turnOpt) = try h.createThread(project: project, message: "Thread \(tIdx)")
            let trn = try #require(turnOpt)
            try h.agent(tid, trn, .sessionReady(nativeSessionID: "s-\(tIdx)"), .turnStarted(nativeTurnID: "nt-\(tIdx)"))
            for itemIdx in 0..<18 {
                try h.agent(tid, trn, .itemCompleted(AgentItem(
                    nativeID: "it-\(tIdx)-\(itemIdx)", kind: .assistantMessage, status: .completed, text: "Item body \(itemIdx)"
                )))
            }
            if tIdx == 99 {
                targetThread = tid
                targetTurn = trn
            } else {
                try h.agent(tid, trn, .turnCompleted(.completed))
            }
        }
        let targetSession = h.session(of: targetTurn)

        var state = h.state
        var clock = h.clock
        let iterations = 2_000
        let start = ContinuousClock.now
        for i in 0..<iterations {
            clock = clock.addingTimeInterval(0.01)
            let env = CommandEnvelope(
                id: .make(), origin: .system, issuedAt: clock,
                command: .agentEvents([
                    AgentEventEnvelope(
                        threadID: targetThread, sessionID: targetSession, turnID: targetTurn,
                        event: .textDelta(nativeItemID: "stream-1", kind: .assistantMessage, text: "tok\(i) ")
                    ),
                ])
            )
            let decision = try Decider.decide(env, state: state)
            state = decision.state
        }
        let totalMs = Self.millis(start.duration(to: .now))
        print(String(
            format: "BASELINE Decider.decide (2000 textDeltas, 100 threads/2000 items): total=%.2fms (%.2fus/call)",
            totalMs, (totalMs * 1000.0) / Double(iterations)
        ))
    }
}
