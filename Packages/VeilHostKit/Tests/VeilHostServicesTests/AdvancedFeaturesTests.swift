import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
@testable import VeilHostServices

private final class RecordingWakeBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [(thread: String, message: String)]())

    func append(thread: ThreadID, message: String) {
        lock.withLock { $0.append((thread.rawValue, message)) }
    }

    var entries: [(thread: String, message: String)] {
        lock.withLock { $0 }
    }
}

private struct NoopPowerBackend: PowerAssertionBackend {
    func acquire(reason: String) -> UInt32? { nil }
    func release(_ id: UInt32) {}
}

@Suite(.serialized) struct AdvancedFeaturesTests {
    @Test func taskBoardDAGClaimsStaleGuardAndSlots() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-tasks-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let board = try TaskBoard(database: EngineStore(path: dir.appendingPathComponent("host.sqlite").path).database)
        let taskA = try await board.create(title: "Schema migration", projectID: "prj_1", priority: .high)
        let taskB = try await board.create(title: "API wiring", projectID: "prj_1", priority: .normal, blockedBy: [taskA.id])

        // Only A is ready while A is incomplete.
        let initialReady = try await board.list(projectID: "prj_1", readyOnly: true)
        #expect(initialReady.map(\.id) == [taskA.id])

        // Adding A blockedBy B creates a cycle and must throw task.cycle.
        do {
            _ = try await board.update(id: taskA.id, actor: "lead", blockedBy: [taskB.id])
            Issue.record("expected task.cycle")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.taskCycle)
        }

        // Exclusive claim & collision.
        let claimed = try await board.update(id: taskA.id, actor: "agent-1", status: .inProgress, claim: true)
        #expect(claimed.claimHolder == "agent-1")
        #expect(claimed.claimEpoch == 1)
        do {
            _ = try await board.update(id: taskA.id, actor: "agent-2", claim: true)
            Issue.record("expected task.already_claimed")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.taskAlreadyClaimed)
        }

        // Force takeover invalidates agent-1's mutation privilege while preserving append-only notes.
        let taken = try await board.update(id: taskA.id, actor: "agent-2", claim: true, forceTakeover: true)
        #expect(taken.claimHolder == "agent-2")
        #expect(taken.claimEpoch == 2)
        do {
            _ = try await board.update(id: taskA.id, actor: "agent-1", status: .done)
            Issue.record("expected task.claim_lost")
        } catch let error as DomainError {
            #expect(error.code == VPErrorCode.taskClaimLost)
        }
        let noted = try await board.update(id: taskA.id, actor: "agent-1", note: "handing off partial logs")
        #expect(noted.notes.count == 1 && noted.notes.first?.author == "agent-1")

        // Completing A unblocks B.
        _ = try await board.update(id: taskA.id, actor: "agent-2", status: .done)
        let afterReady = try await board.list(projectID: "prj_1", readyOnly: true)
        #expect(afterReady.map(\.id) == [taskB.id])

        // Lane slots cap readyToStart at configured limit.
        let lane = try await board.create(title: "Worker lane", projectID: "prj_1")
        _ = try await board.create(title: "Sub 1", parentID: lane.id, priority: .low)
        _ = try await board.create(title: "Sub 2", parentID: lane.id, priority: .urgent)
        _ = try await board.create(title: "Sub 3", parentID: lane.id, priority: .high)
        let slotPreview = try await board.configureSlots(laneID: lane.id, limit: 2, driver: "codex", preview: true)
        #expect(slotPreview.config.limit == 2)
        #expect(slotPreview.readyToStart.count == 2)
        #expect(slotPreview.readyToStart.first?.priority == .urgent)
    }

    @Test func shareInboxDigestUpsertAndBlockingAnswer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-shares-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let inbox = try ShareInbox(database: EngineStore(path: dir.appendingPathComponent("host.sqlite").path).database)
        let first = try await inbox.post(
            threadID: "thr_1",
            key: "deploy-check",
            title: "Release v1",
            blocks: [.markdown(text: "All green?"), .yesNo(id: "ship", prompt: "Ship?", yesLabel: "Yes", noLabel: "No")]
        )
        #expect(first.contentDigest.count == 64)

        let updated = try await inbox.post(
            threadID: "thr_1",
            key: "deploy-check",
            title: "Release v1.1",
            blocks: [.metrics(columns: 1, items: [ShareMetricItem(label: "Pass", value: "100%", tone: .positive)])]
        )
        #expect(updated.id == first.id)
        #expect(updated.contentDigest != first.contentDigest)

        let waiter = Task { await inbox.waitForAnswer(id: first.id, timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(30))
        _ = try await inbox.answer(id: first.id, text: "LGTM", data: ["ship": ["Yes"]], dismiss: false)
        let resolved = try #require(await waiter.value)
        #expect(resolved.status == .answered)
        #expect(resolved.answerText == "LGTM")
        #expect(resolved.answerData["ship"] == ["Yes"])
        #expect(resolved.answeredDigest == updated.contentDigest)
    }

    @Test func waitManagerFastPathDetachExit80CancelAndTaskReply() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var cfg = fixture.configuration()
        cfg.keepAwakeBackend = NoopPowerBackend()
        let host = try await VeilHost.start(cfg)
        try await host.probeProviders()
        let client = try await fixture.client()

        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replayID = try #require(providers.providers.first { $0.driver == "replay" }).id
        let ownerRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
        })
        let watchedRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
        })
        let ownerID = try #require(ThreadID(validating: ownerRes.threadID))
        let watchedID = try #require(ThreadID(validating: watchedRes.threadID))

        let wakes = RecordingWakeBox()
        let manager = WaitManager(
            processor: host.context.processor,
            taskBoard: host.context.taskBoard,
            observer: host.context.observer,
            armingWindow: .milliseconds(150),
            wakeThread: { id, msg, _ in wakes.append(thread: id, message: msg) }
        )

        // Fast-path inline return.
        let fastManager = WaitManager(
            processor: host.context.processor,
            taskBoard: host.context.taskBoard,
            observer: host.context.observer,
            armingWindow: .seconds(5),
            wakeThread: { id, msg, _ in wakes.append(thread: id, message: msg) }
        )
        let fast = try await fastManager.startExec(threadID: ownerID, command: "echo fast", cwd: "/tmp", environment: ProcessInfo.processInfo.environment)
        await fastManager.stop()
        guard case let .finishedImmediately(code, out) = fast else {
            Issue.record("expected fast-path inline completion")
            client.close()
            await host.shutdown()
            return
        }
        #expect(code == 0 && out.contains("fast"))
        #expect(wakes.entries.isEmpty)

        // Detached exec wakes owner thread.
        let slow = try await manager.startExec(threadID: ownerID, command: "sleep 0.3 && echo detached-done", cwd: "/tmp",
                                               environment: ProcessInfo.processInfo.environment, label: "slow-job")
        guard case .armed = slow else {
            Issue.record("expected detached armed wait")
            client.close()
            await host.shutdown()
            return
        }
        for _ in 0..<40 where !wakes.entries.contains(where: { $0.message.contains("detached-done") }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(wakes.entries.contains { $0.thread == ownerID.rawValue && $0.message.contains("detached-done") })

        // Exit-80 suppresses wakeup.
        let countBefore80 = wakes.entries.count
        let exit80 = try await manager.startExec(threadID: ownerID, command: "sleep 0.25 && exit 80", cwd: "/tmp",
                                                 environment: ProcessInfo.processInfo.environment, label: "exit80")
        guard case let .armed(rec80) = exit80 else {
            Issue.record("expected exit-80 command to arm")
            client.close()
            await host.shutdown()
            return
        }
        for _ in 0..<40 {
            if let item = await manager.get(jobID: rec80.id), item.state != .running { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await manager.get(jobID: rec80.id)?.exitCode == 80)
        #expect(wakes.entries.count == countBefore80)

        // Cancel stops sleeping job cleanly.
        let sleeping = try await manager.startExec(threadID: ownerID, command: "sleep 10", cwd: "/tmp",
                                                   environment: ProcessInfo.processInfo.environment, label: "to-cancel")
        if case let .armed(job) = sleeping {
            let cancelled = await manager.cancel(jobID: job.id)
            #expect(cancelled)
            #expect(await manager.get(jobID: job.id)?.state == .cancelled)
        } else {
            Issue.record("expected cancellable armed wait")
        }

        // Task waiter wakes on task completion.
        let task = try await host.context.taskBoard.create(title: "Waitable task")
        _ = try await manager.startTask(threadID: ownerID, taskID: task.id, timeout: .seconds(5))
        _ = try await host.context.taskBoard.update(id: task.id, actor: "worker", status: .done)
        for _ in 0..<30 where !wakes.entries.contains(where: { $0.message.contains("task=\(task.id)") }) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(wakes.entries.contains { $0.message.contains("task=\(task.id)") && $0.message.contains("status=done") })

        // Reply waiter fires immediately when target thread is already idle.
        _ = try await manager.startReply(threadID: ownerID, targets: [watchedID], timeout: .seconds(5))
        for _ in 0..<30 where !wakes.entries.contains(where: { $0.message.contains("thread=\(watchedID.rawValue)") }) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(wakes.entries.contains { $0.message.contains("thread=\(watchedID.rawValue)") })

        await manager.stop()
        client.close()
        await host.shutdown()
    }

    @Test func waitRecoveryReplaysUnacknowledgedWakeWithOriginalCommandID() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var cfg = fixture.configuration()
        cfg.keepAwakeBackend = NoopPowerBackend()
        let host = try await VeilHost.start(cfg)
        try await host.probeProviders()
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replayID = try #require(providers.providers.first { $0.driver == "replay" }).id
        let owner: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
        })
        let path = (fixture.directory as NSString).appendingPathComponent("interrupted.json")
        let now = Date()
        let job = WaitJobRecord(id: "wtj_test", kind: .reply, ownerThreadID: owner.threadID, label: "watch",
                                state: .running, watchedThreads: [], doneTarget: 0, createdAt: now, deadlineAt: now, wallDeadlineAt: now)
        try JSONEncoder().encode([job]).write(to: URL(fileURLWithPath: path))
        let deliveries = OSAllocatedUnfairLock(initialState: [CommandReceipt]())
        let processor = host.context.processor
        func restore(lostAcknowledgement: Bool) async -> WaitManager {
            let manager = WaitManager(processor: processor, taskBoard: host.context.taskBoard, observer: host.context.observer,
                                      persistencePath: path) { thread, text, id in
                let receipt = try await processor.submit(.sendMessage(threadID: thread, message: MessageInput(text: text),
                                                                      delivery: .queue, route: nil), origin: .system, id: id)
                deliveries.withLock { $0.append(receipt) }
                if lostAcknowledgement { throw CancellationError() }
            }
            await manager.recoverInterruptedJobs()
            return manager
        }
        let first = await restore(lostAcknowledgement: true)
        #expect(await first.get(jobID: job.id)?.pendingWakeID != nil)
        await first.stop()
        let next = await restore(lostAcknowledgement: false)
        #expect(await next.get(jobID: job.id)?.pendingWakeID == nil)
        await next.stop()
        let last = await restore(lostAcknowledgement: false)
        #expect(await last.get(jobID: job.id)?.state == .failed)
        await last.stop()
        let receipts = deliveries.withLock { $0 }
        #expect(receipts.count == 2)
        #expect(receipts.first?.commandID == receipts.last?.commandID)
        #expect(receipts.first?.seq == receipts.last?.seq)
        client.close()
        await host.shutdown()
    }

    @Test func waitManagerRestartRecoveryWakesInterruptedOwnersOnce() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var cfg = fixture.configuration()
        cfg.keepAwakeBackend = NoopPowerBackend()
        let host = try await VeilHost.start(cfg)
        try await host.probeProviders()
        let client = try await fixture.client()

        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replayID = try #require(providers.providers.first { $0.driver == "replay" }).id
        let ownerRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
        })
        let ownerID = try #require(ThreadID(validating: ownerRes.threadID))

        let persistPath = (fixture.directory as NSString).appendingPathComponent("wait-jobs.json")
        func persistedRecords() -> [WaitJobRecord]? {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: persistPath)) else { return nil }
            return try? JSONDecoder().decode([WaitJobRecord].self, from: data)
        }

        let wakes = RecordingWakeBox()
        let first = WaitManager(
            processor: host.context.processor, taskBoard: host.context.taskBoard, observer: host.context.observer,
            armingWindow: .milliseconds(150), persistencePath: persistPath,
            wakeThread: { id, msg, _ in wakes.append(thread: id, message: msg) }
        )

        // A detached exec wait persists as running.
        let armed = try await first.startExec(threadID: ownerID, command: "sleep 30", cwd: "/tmp",
                                              environment: ProcessInfo.processInfo.environment, label: "long-build")
        guard case .armed = armed else {
            Issue.record("expected armed wait")
            client.close()
            await host.shutdown()
            return
        }
        #expect(persistedRecords()?.contains { $0.state == .running && $0.command == "sleep 30" } == true)

        // Graceful stop is not cancellation: the disk keeps the running state.
        await first.stop()
        #expect(persistedRecords()?.contains { $0.state == .running && $0.command == "sleep 30" } == true)

        // The next host generation wakes the owner once with a failed receipt.
        let wakes2 = RecordingWakeBox()
        let second = WaitManager(
            processor: host.context.processor, taskBoard: host.context.taskBoard, observer: host.context.observer,
            armingWindow: .milliseconds(150), persistencePath: persistPath,
            wakeThread: { id, msg, _ in wakes2.append(thread: id, message: msg) }
        )
        await second.recoverInterruptedJobs()
        #expect(wakes2.entries.contains {
            $0.thread == ownerID.rawValue && $0.message.contains("state=failed") && $0.message.contains("re-arm")
        })

        // Recovery is one-shot: terminal states replace the running ones on disk.
        await second.recoverInterruptedJobs()
        #expect(wakes2.entries.count == 1)
        #expect(persistedRecords()?.contains { $0.state == .failed } == true)

        await second.stop()
        let third = WaitManager(
            processor: host.context.processor, taskBoard: host.context.taskBoard, observer: host.context.observer,
            persistencePath: persistPath, wakeThread: { _, _, _ in Issue.record("a delivered wake must not replay") }
        )
        await third.recoverInterruptedJobs()
        #expect(await third.list(all: true).contains { $0.state == .failed && $0.label == "long-build" })
        await third.stop()
        client.close()
        await host.shutdown()
    }

    @Test func oneShotSecretApprovalFileCleanupAndRedaction() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let vault = InMemorySecretVault(["api_key": "super-secret-token-xyz"])
        var cfg = fixture.configuration()
        cfg.secretVault = vault
        cfg.keepAwakeBackend = NoopPowerBackend()
        let host = try await VeilHost.start(cfg)
        try await host.probeProviders()
        let client = try await fixture.client()

        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replayID = try #require(providers.providers.first { $0.driver == "replay" }).id
        let threadRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
            $0.runtimeMode = .fullAccess
        })
        let threadID = try #require(ThreadID(validating: threadRes.threadID))

        // Subscribe to thread requests to approve/decline opened high-risk secret prompts.
        let sub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadID.rawValue; $0.window = 20 })

        // Case A: Declined request must not run command.
        let deniedTask = Task {
            try await host.context.secretService.execute(
                threadID: threadID, secretName: "api_key", envVar: "API_KEY", asFile: false,
                command: "echo should-not-run", cwd: "/tmp", environment: ProcessInfo.processInfo.environment,
                observer: host.context.observer, approvalTimeout: .seconds(10), commandTimeout: .seconds(10)
            )
        }

        let deniedReqID = try await waitForOpenRequest(stream: sub.items, threadID: threadID.rawValue, expectedKind: .permissionApproval)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = deniedReqID
            $0.decision = .with { $0.kind = .decline }
        })
        let deniedOutcome = try await deniedTask.value
        #expect(!deniedOutcome.ok && deniedOutcome.denied)

        // Case B: Approved asFile verifies 0600 permissions, redaction, and temp file deletion.
        let approvedTask = Task {
            try await host.context.secretService.execute(
                threadID: threadID, secretName: "api_key", envVar: "SECRET_PATH", asFile: true,
                command: "stat -f '%Lp' \"$SECRET_PATH\" && cat \"$SECRET_PATH\"", cwd: "/tmp",
                environment: ProcessInfo.processInfo.environment, observer: host.context.observer,
                approvalTimeout: .seconds(10), commandTimeout: .seconds(10)
            )
        }
        let approvedReqID = try await waitForOpenRequest(stream: sub.items, threadID: threadID.rawValue, expectedKind: .permissionApproval)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = approvedReqID
            $0.decision = .with { $0.kind = .accept }
        })
        let approvedOutcome = try await approvedTask.value
        #expect(approvedOutcome.ok && approvedOutcome.exitCode == 0)
        #expect(approvedOutcome.output.contains("600"))
        #expect(approvedOutcome.output.contains("[REDACTED]"))
        #expect(!approvedOutcome.output.contains("super-secret-token-xyz"))

        let secretsDir = "\(fixture.directory)/runtime-secrets"
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: secretsDir)) ?? []
        #expect(leftovers.isEmpty)

        client.cancel(stream: sub.sid)
        client.close()
        await host.shutdown()
    }

    @Test func hostMCPServerListsAndInvokesHostToolsOverLoopback() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var cfg = fixture.configuration()
        cfg.secretVault = InMemorySecretVault()
        cfg.keepAwakeBackend = NoopPowerBackend()
        let host = try await VeilHost.start(cfg)
        try await host.probeProviders()
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replayID = try #require(providers.providers.first { $0.driver == "replay" }).id
        let threadRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = replayID }
            $0.runtimeMode = .fullAccess
        })
        let threadID = try #require(ThreadID(validating: threadRes.threadID))
        client.close()

        let mcp = try #require(host.context.mcp)
        let endpoint = mcp.issue(for: threadID)
        defer { mcp.revoke(endpoint.token) }

        let url = URL(string: endpoint.url)!
        let port = try #require(url.port)

        func rpc(body: String, origin: String? = nil) async throws -> (status: Int, json: JSONValue?) {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            req.setValue("127.0.0.1:\(port)", forHTTPHeaderField: "Host")
            if let origin { req.setValue(origin, forHTTPHeaderField: "Origin") }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(body.utf8)
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:]
            let (data, resp) = try await URLSession(configuration: config).data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = try? JSONValue.parse(data)
            return (code, parsed)
        }

        // Origin validation rejects untrusted cross-origin requests.
        let evil = try await rpc(body: #"{"jsonrpc":"2.0","method":"ping","id":1}"#, origin: "https://evil.example")
        #expect(evil.status == 403)

        // tools/list returns built-in host tools.
        let listed = try await rpc(body: #"{"jsonrpc":"2.0","method":"tools/list","id":2}"#)
        #expect(listed.status == 200)
        let toolNames = (listed.json?["result"]?["tools"]?.array ?? []).compactMap { $0["name"]?.string }
        #expect(toolNames.contains("veil_wait_start"))
        #expect(toolNames.contains("veil_window_run"))
        #expect(toolNames.contains("veil_task_create"))
        #expect(toolNames.contains("veil_share"))
        #expect(toolNames.contains("veil_secret_exec"))

        // Invoke veil_task_create and veil_window_run over HTTP MCP.
        let taskCall = try await rpc(body: #"{"jsonrpc":"2.0","method":"tools/call","id":3,"params":{"name":"veil_task_create","arguments":{"title":"MCP task"}}}"#)
        #expect(taskCall.status == 200)
        let createdTasks = try await host.context.taskBoard.list()
        #expect(createdTasks.contains { $0.title == "MCP task" })

        let windowCall = try await rpc(body: #"{"jsonrpc":"2.0","method":"tools/call","id":4,"params":{"name":"veil_window_run","arguments":{"kind":"heavy","command":"echo mcp-ok"}}}"#)
        #expect(windowCall.status == 200)
        let windowText = windowCall.json?["result"]?["content"]?.array?.first?["text"]?.string ?? ""
        #expect(windowText.contains("mcp-ok"))

        await host.shutdown()
    }
}

private func waitForOpenRequest(
    stream: AsyncThrowingStream<VPClient.StreamItem, any Error>,
    threadID: String,
    expectedKind: VPRequestKind
) async throws -> String {
    var model = ThreadModel()
    let resolved = try await follow(stream, into: model, timeout: .seconds(10), apply: { current, item in
        current.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
    }, until: { current in
        current.requests.values.contains { $0.kind == expectedKind && $0.threadID == threadID }
    })
    model = resolved
    return model.requests.values.first { $0.kind == expectedKind && $0.threadID == threadID }?.id ?? ""
}
