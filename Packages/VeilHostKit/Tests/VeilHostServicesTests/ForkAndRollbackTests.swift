import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

private final class RollbackRecordingSession: ProviderSession, @unchecked Sendable {
    let capabilities: Capabilities
    var events: AsyncStream<SessionEvent> { inner.events }
    private let inner: any ProviderSession
    private let delay: Duration?
    private let onRollback: @Sendable (Int) -> Void

    init(inner: any ProviderSession, capabilities: Capabilities, delay: Duration?, onRollback: @escaping @Sendable (Int) -> Void) {
        self.inner = inner
        self.capabilities = capabilities
        self.delay = delay
        self.onRollback = onRollback
    }

    func startTurn(_ turn: TurnStart) async throws { try await inner.startTurn(turn) }
    func steer(_ input: TurnInput) async throws { try await inner.steer(input) }
    func interrupt() async throws { try await inner.interrupt() }
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        try await inner.respond(nativeRequestID: nativeRequestID, kind: kind, decision: decision)
    }
    func compact() async throws { try await inner.compact() }
    func rollback(turns: Int) async throws {
        onRollback(turns)
        if let delay { try await Task.sleep(for: delay) }
    }
    func close() async { await inner.close() }
}

private final class RollbackRecordingDriver: ProviderDriver, @unchecked Sendable {
    let kind: String
    private let replay: ReplayDriver
    private let delay: Duration?
    let rollbackCalls = OSAllocatedUnfairLock(initialState: [Int]())

    var descriptor: DriverDescriptor { replay.descriptor }

    init(kind: String = "rollback-test", script: ReplayScript? = nil, delay: Duration? = nil) {
        self.kind = kind
        self.replay = ReplayDriver(script: script, pace: .milliseconds(1), kind: kind, isSynthetic: false)
        self.delay = delay
    }

    private var capabilities: Capabilities {
        var caps = ReplayDriver.capabilities
        caps.rollback = true
        caps.resume = true
        return caps
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        var result = await replay.probe(context)
        result.capabilities = capabilities
        return result
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        let inner = try await replay.openSession(request)
        return RollbackRecordingSession(inner: inner, capabilities: capabilities, delay: delay) { [weak self] turns in
            self?.rollbackCalls.withLock { $0.append(turns) }
        }
    }
}

@Suite(.serialized) struct ForkAndRollbackTests {
    @Test func forkCarriesSourceHistoryIntoFirstTurnAndRollbackRejectsUnsupportedBeforeTouchingFiles() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var cfg = fixture.configuration()
        cfg.keepAwakeBackend = nil
        let host = try await VeilHost.start(cfg)
        try await host.probeProviders()
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replayID = try #require(providers.providers.first { $0.driver == "replay" }).id

        // Create a git project so checkpoint & workspace invariants are exercised.
        let repo = "\(fixture.directory)/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let workspaceService = host.context.workspace()
        try await workspaceService.git.run(["init", "-q", "-b", "main"], in: repo)
        try await workspaceService.git.run(["config", "user.email", "test@example.com"], in: repo)
        try await workspaceService.git.run(["config", "user.name", "Test"], in: repo)
        try "initial\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        try await workspaceService.git.run(["add", "."], in: repo)
        try await workspaceService.git.run(["commit", "-q", "-m", "init"], in: repo)
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repo
            $0.name = "Demo"
        })

        // Create source thread with a completed turn.
        let sourceRes: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.runtimeMode = .fullAccess
            $0.selection = .with { $0.instanceID = replayID }
            $0.initialMessage = .with { $0.text = "Original seed task" }
        })
        let sourceID = sourceRes.threadID
        let sourceSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = sourceID; $0.window = 50 })
        var sourceModel = ThreadModel()
        sourceModel = try await follow(sourceSub.items, into: sourceModel, timeout: .seconds(10), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { model in
            model.turns[sourceRes.turnID]?.status == .completed
                && model.turns[sourceRes.turnID]?.hasChangeStats == true
        })
        client.cancel(stream: sourceSub.sid)

        // Rollback on replay (does not declare rollback capability) must fail BEFORE touching files.
        try "keep-this-edit\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        do {
            let _: VPThreadRollbackResponse = try await client.call(.threadRollback, VPThreadRollbackRequest.with {
                $0.threadID = sourceID
                $0.targetTurnID = sourceRes.turnID
                $0.restoreFiles = true
            })
            Issue.record("expected turn.rollback_unsupported")
        } catch let error as VPRemoteError {
            #expect(error.error.code == VPErrorCode.turnRollbackUnsupported)
        }
        #expect(try String(contentsOfFile: "\(repo)/app.txt", encoding: .utf8) == "keep-this-edit\n")

        // Fork the source thread and send a first message on the fork.
        let forkRes: VPThreadCreateResponse = try await client.call(.threadFork, VPThreadForkRequest.with {
            $0.sourceThreadID = sourceID
        })
        #expect(!forkRes.threadID.isEmpty && forkRes.threadID != sourceID)

        let forkSub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = forkRes.threadID; $0.window = 50 })
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = forkRes.threadID
            $0.message = .with { $0.text = "Explore alternative approach" }
        })
        var forkModel = ThreadModel()
        forkModel = try await follow(forkSub.items, into: forkModel, timeout: .seconds(10), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { model in
            model.turns.values.contains { $0.status == .completed }
                && model.items.values.contains { $0.kind == .agentSwitch && $0.status == .completed }
        })
        client.cancel(stream: forkSub.sid)

        let switchItem = try #require(forkModel.items.values.first { $0.kind == .agentSwitch })
        let body: VPItemBodyResponse = try await client.call(.itemBody, VPItemBodyRequest.with { $0.itemID = switchItem.id })
        #expect(body.text.contains("Original seed task"))

        client.close()
        await host.shutdown()
    }

    @Test func rollbackIsIdempotentAcrossSequentialConcurrentAndRestartRetries() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let driver = RollbackRecordingDriver(delay: .milliseconds(150))
        var cfg = fixture.configuration(others: [driver])
        cfg.keepAwakeBackend = nil
        let host1 = try await VeilHost.start(cfg)
        try await host1.probeProviders()
        let client1 = try await fixture.client()

        let providers: VPProviderListResponse = try await client1.call(.providerList)
        let instanceID = try #require(providers.providers.first { $0.driver == driver.kind }).id
        let repo = try await fixture.repository()
        try "*.log\n".write(toFile: "\(repo)/.gitignore", atomically: true, encoding: .utf8)
        try "v0\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        let ws = host1.context.workspace()
        try await ws.git.run(["add", "."], in: repo)
        try await ws.git.run(["commit", "-q", "-m", "seed"], in: repo)
        let project: VPProjectAddResponse = try await client1.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repo
            $0.name = "Demo"
        })

        let created: VPThreadCreateResponse = try await client1.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.runtimeMode = .fullAccess
            $0.selection = .with { $0.instanceID = instanceID }
            $0.initialMessage = .with { $0.text = "Turn 1" }
        })
        let sub = client1.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        var model = try await follow(sub.items, into: ThreadModel(), timeout: .seconds(10), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[created.turnID]?.status == .completed && $0.turns[created.turnID]?.hasChangeStats == true })

        try "v2-dirty\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        let cmdID = TypeID.make("cmd")
        let req = VPThreadRollbackRequest.with {
            $0.threadID = created.threadID
            $0.targetTurnID = created.turnID
            $0.restoreFiles = true
        }

        // Concurrent retries with identical commandID must invoke the driver once.
        async let firstCall: VPThreadRollbackResponse = client1.call(.threadRollback, req, commandID: cmdID)
        async let secondCall: VPThreadRollbackResponse = client1.call(.threadRollback, req, commandID: cmdID)
        let (first, second) = try await (firstCall, secondCall)
        #expect(first == second)
        #expect(first.rolledBackTurns == 1)
        #expect(driver.rollbackCalls.withLock { $0 } == [1])
        #expect(try String(contentsOfFile: "\(repo)/app.txt", encoding: .utf8) == "v0\n")

        // Sequential retry with same commandID must not re-invoke driver or re-restore files.
        try "post-rollback-local\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        let third: VPThreadRollbackResponse = try await client1.call(.threadRollback, req, commandID: cmdID)
        #expect(third == first)
        #expect(driver.rollbackCalls.withLock { $0 } == [1])
        #expect(try String(contentsOfFile: "\(repo)/app.txt", encoding: .utf8) == "post-rollback-local\n")

        client1.cancel(stream: sub.sid)
        client1.close()
        await host1.shutdown()

        // Retry with same commandID after host restart still hits committed receipt.
        let host2 = try await VeilHost.start(cfg)
        try await host2.probeProviders()
        let client2 = try await fixture.client()
        let fourth: VPThreadRollbackResponse = try await client2.call(.threadRollback, req, commandID: cmdID)
        #expect(fourth == first)
        #expect(driver.rollbackCalls.withLock { $0 } == [1])
        client2.close()
        await host2.shutdown()
    }

    @Test func rollbackEarlierColdTurnAfterHostRestartAndRejectConflictingIgnoredFilesEarly() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let driver = RollbackRecordingDriver()
        var cfg = fixture.configuration(others: [driver])
        cfg.keepAwakeBackend = nil
        let host1 = try await VeilHost.start(cfg)
        try await host1.probeProviders()
        let client1 = try await fixture.client()

        let providers: VPProviderListResponse = try await client1.call(.providerList)
        let instanceID = try #require(providers.providers.first { $0.driver == driver.kind }).id
        let repo = try await fixture.repository()
        try "*.log\n".write(toFile: "\(repo)/.gitignore", atomically: true, encoding: .utf8)
        try "turn1-before\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        let ws = host1.context.workspace()
        try await ws.git.run(["add", "."], in: repo)
        try await ws.git.run(["commit", "-q", "-m", "seed"], in: repo)
        let project: VPProjectAddResponse = try await client1.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repo
            $0.name = "Demo"
        })

        // Turn 1
        let t1: VPThreadCreateResponse = try await client1.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.runtimeMode = .fullAccess
            $0.selection = .with { $0.instanceID = instanceID }
            $0.initialMessage = .with { $0.text = "Turn 1" }
        })
        let sub1 = client1.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = t1.threadID })
        var model1 = try await follow(sub1.items, into: ThreadModel(), timeout: .seconds(10), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[t1.turnID]?.status == .completed && $0.turns[t1.turnID]?.hasChangeStats == true })

        // Modify file before Turn 2 so Turn 2 captures a different checkpoint.
        try "turn2-dirty\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        let t2: VPTurnSendResponse = try await client1.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = t1.threadID
            $0.message = .with { $0.text = "Turn 2" }
        })
        model1 = try await follow(sub1.items, into: model1, timeout: .seconds(10), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[t2.turnID]?.status == .completed && $0.turns[t2.turnID]?.hasChangeStats == true })
        client1.cancel(stream: sub1.sid)
        client1.close()
        await host1.shutdown()

        // Restart host so Turn 1 is cold in SQLite.
        let host2 = try await VeilHost.start(cfg)
        try await host2.probeProviders()
        let client2 = try await fixture.client()

        // Conflict with git-ignored directory/file must fail BEFORE invoking provider rollback.
        try FileManager.default.removeItem(atPath: "\(repo)/app.txt")
        try FileManager.default.createDirectory(atPath: "\(repo)/app.txt", withIntermediateDirectories: true)
        try "keep-me\n".write(toFile: "\(repo)/app.txt/secret.log", atomically: true, encoding: .utf8)
        do {
            let _: VPThreadRollbackResponse = try await client2.call(.threadRollback, VPThreadRollbackRequest.with {
                $0.threadID = t1.threadID
                $0.targetTurnID = t1.turnID
                $0.restoreFiles = true
            })
            Issue.record("expected workspace.git_failed on ignored path conflict")
        } catch let error as VPRemoteError {
            #expect(error.error.code == VPErrorCode.workspaceGitFailed)
        }
        #expect(driver.rollbackCalls.withLock { $0 }.isEmpty)
        #expect(try String(contentsOfFile: "\(repo)/app.txt/secret.log", encoding: .utf8) == "keep-me\n")

        // Remove the ignored conflict and roll back to cold Turn 1 across restart.
        try FileManager.default.removeItem(atPath: "\(repo)/app.txt")
        try "turn2-after\n".write(toFile: "\(repo)/app.txt", atomically: true, encoding: .utf8)
        let response: VPThreadRollbackResponse = try await client2.call(.threadRollback, VPThreadRollbackRequest.with {
            $0.threadID = t1.threadID
            $0.targetTurnID = t1.turnID
            $0.restoreFiles = true
        })
        #expect(response.rolledBackTurns == 2)
        #expect(driver.rollbackCalls.withLock { $0 } == [2])
        #expect(try String(contentsOfFile: "\(repo)/app.txt", encoding: .utf8) == "turn1-before\n")

        let persistedTurns = try host2.context.store.turns(in: ThreadID(t1.threadID))
        #expect(persistedTurns.count == 2)
        #expect(persistedTurns.allSatisfy { $0.status == .interrupted })

        let sub2 = client2.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = t1.threadID })
        let rolledModel = try await follow(sub2.items, into: ThreadModel(), timeout: .seconds(10), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.items.values.contains { $0.kind == .notice && $0.notice.code == "thread.rolled_back" } })
        let notice = try #require(rolledModel.items.values.first { $0.kind == .notice && $0.notice.code == "thread.rolled_back" })
        #expect(notice.notice.args["turns"] == "2")

        client2.cancel(stream: sub2.sid)
        client2.close()
        await host2.shutdown()
    }
}
