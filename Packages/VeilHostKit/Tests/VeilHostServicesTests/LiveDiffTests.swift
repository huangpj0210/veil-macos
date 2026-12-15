import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilWorkspace
@testable import VeilHostServices

private final class MutatingCommandSession: ProviderSession, @unchecked Sendable {
    let capabilities = ReplayDriver.capabilities
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let workspace: String
    private let onReadOnlyCommand: @Sendable () -> Void
    private let approvalGate = OSAllocatedUnfairLock<CheckedContinuation<RequestDecision, Never>?>(initialState: nil)
    private let taskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(workspace: String, onReadOnlyCommand: @escaping @Sendable () -> Void) {
        self.workspace = workspace
        self.onReadOnlyCommand = onReadOnlyCommand
        let (stream, continuation) = AsyncStream<SessionEvent>.makeStream()
        self.events = stream
        self.continuation = continuation
        continuation.yield(SessionEvent(.sessionReady(nativeSessionID: "mutator-\(UUID().uuidString.prefix(8))")))
    }

    func startTurn(_ turn: TurnStart) async throws {
        let nativeTurn = "native-\(turn.turnID.rawValue)"
        continuation.yield(SessionEvent(.turnStarted(nativeTurnID: nativeTurn), nativeTurnID: nativeTurn))
        let task = Task { [self] in
            await play(nativeTurn: nativeTurn)
        }
        taskBox.withLock { $0 = task }
    }

    private func emit(_ event: AgentEvent, _ nativeTurn: String) {
        continuation.yield(SessionEvent(event, nativeTurnID: nativeTurn))
    }

    private func play(nativeTurn: String) async {
        // 1. Read-only command during which an unrelated external edit lands.
        let roID = "cmd-ro-\(nativeTurn)"
        emit(.itemStarted(AgentItem(
            nativeID: roID, kind: .command, status: .inProgress, command: CommandDetails(command: "ls -la")
        )), nativeTurn)
        onReadOnlyCommand()
        try? await Task.sleep(for: .milliseconds(30))
        emit(.itemCompleted(AgentItem(
            nativeID: roID, kind: .command, status: .completed, command: CommandDetails(command: "ls -la", exitCode: 0)
        )), nativeTurn)
        // Wait past the EventPump batch window (33 ms) so the read-only phase settles before the mutating command runs.
        try? await Task.sleep(for: .milliseconds(80))

        // 2. Mutating command that writes generated.swift directly on disk without a fileChange item.
        let rwID = "cmd-rw-\(nativeTurn)"
        let cmd = "python3 -c 'open(\"generated.swift\",\"w\").write(\"let ok = true\\n\")'"
        emit(.itemStarted(AgentItem(
            nativeID: rwID, kind: .command, status: .inProgress, command: CommandDetails(command: cmd)
        )), nativeTurn)
        try? "let ok = true\n".write(toFile: workspace + "/generated.swift", atomically: true, encoding: .utf8)
        try? await Task.sleep(for: .milliseconds(30))
        emit(.itemCompleted(AgentItem(
            nativeID: rwID, kind: .command, status: .completed, command: CommandDetails(command: cmd, exitCode: 0)
        )), nativeTurn)

        // 3. Pause on approval so tests can verify live stats & diff before settlement.
        let pauseID = "cmd-pause-\(nativeTurn)"
        emit(.itemStarted(AgentItem(
            nativeID: pauseID, kind: .command, status: .inProgress, command: CommandDetails(command: "echo verify")
        )), nativeTurn)
        _ = await withCheckedContinuation { cont in
            approvalGate.withLock { $0 = cont }
            emit(.requestOpened(AgentRequest(
                nativeID: "req-\(nativeTurn)",
                kind: .commandApproval,
                nativeItemID: pauseID,
                command: "echo verify",
                options: [DecisionOption(id: "accept", kind: .accept)]
            )), nativeTurn)
        }
        emit(.itemCompleted(AgentItem(
            nativeID: pauseID, kind: .command, status: .completed, command: CommandDetails(command: "echo verify", exitCode: 0)
        )), nativeTurn)
        emit(.turnCompleted(.completed), nativeTurn)
    }

    func steer(_ input: TurnInput) async throws {}
    func interrupt() async throws {
        taskBox.withLock { $0?.cancel(); $0 = nil }
        approvalGate.withLock {
            let cont = $0
            $0 = nil
            return cont
        }?.resume(returning: RequestDecision(kind: .cancel))
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        approvalGate.withLock {
            let cont = $0
            $0 = nil
            return cont
        }?.resume(returning: decision)
    }

    func compact() async throws {}
    func close() async {
        taskBox.withLock { $0?.cancel(); $0 = nil }
        continuation.finish()
    }
}

private final class MutatingCommandDriver: ProviderDriver, @unchecked Sendable {
    let kind = "mutator"
    let onReadOnlyCommand: @Sendable () -> Void
    var descriptor: DriverDescriptor { DriverDescriptor(isSynthetic: false) }

    init(onReadOnlyCommand: @escaping @Sendable () -> Void) {
        self.onReadOnlyCommand = onReadOnlyCommand
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        ProbeResult(state: .ready, version: "1", capabilities: ReplayDriver.capabilities,
                    models: [ModelInfo(id: "mutator", displayName: "Mutator", isDefault: true)])
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        MutatingCommandSession(workspace: request.workspacePath, onReadOnlyCommand: onReadOnlyCommand)
    }
}

@Suite struct LiveDiffTests {
    @Test func delayedReadOnlyScanPreservesLaterEditsAndAdditionsForTheNextWindow() async throws {
        let fixture = Fixture()
        let root = try await fixture.repository()
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        let key = "existing.swift"
        try "before".write(toFile: root + "/" + key, atomically: true, encoding: .utf8)
        let original = try await service.worktreeFingerprints(workspace: root)
        var scan = original
        let cutoff = Date(timeIntervalSince1970: 1_800_000_000)
        var unrelated = try #require(original[key])
        unrelated.mtimeSec = 1_799_999_999
        var later = unrelated
        later.mtimeSec = 1_800_000_000
        later.mtimeNsec = 50_000_000
        scan["external.swift"] = unrelated
        scan[key] = later
        scan["generated.swift"] = later
        let baseline = LiveChangeStatsTracker.baseline(scan, previous: original, through: cutoff)
        #expect(baseline["external.swift"] == unrelated)
        #expect(baseline[key] == original[key])
        #expect(baseline["generated.swift"] == nil)
    }

    @Test func runningTurnUpdatesLiveChangeStatsAndLiveThreadDiff() async throws {
        let fixture = Fixture()
        let repo = try await fixture.repository()
        let script = ReplayScript(turns: [[
            .writeFile(id: "w1", path: "notes/live.md", content: "line 1\nline 2\n", approval: false),
            .command(id: "c1", command: "echo verify", approval: true, exitCode: 0, output: "ok\n"),
            .message(id: "m1", text: "done"),
        ]])
        var configuration = fixture.configuration(script: script)
        configuration.liveChangeStatsDebounce = .milliseconds(50)
        configuration.liveChangeStatsMinInterval = .milliseconds(50)
        configuration.liveChangeStatsPollInterval = .milliseconds(150)

        let host = try await VeilHost.start(configuration)
        try await host.probeProviders()
        let client = try await fixture.client()
        defer { Task { client.close(); await host.shutdown() } }

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "replay" }?.id)

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .worktree
            $0.selection = .with { $0.instanceID = instance }
            $0.initialMessage = .with { $0.text = "Create live file" }
        })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })

        // Wait until paused on command approval AND live changeStats reflects the 1 written file.
        let live1 = try await follow(stream.items, into: ThreadModel(), timeout: .seconds(10), apply: apply, until: { model in
            model.thread?.status == .waitingApproval && model.thread?.changeStats.files == 1
        })
        let thread1 = try #require(live1.thread)
        #expect(thread1.changeStats.files == 1)
        #expect(thread1.changeStats.additions == 2)
        #expect(thread1.changeStats.deletions == 0)
        #expect(live1.turns.values.first?.hasChangeStats == false)

        let liveDiff1: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .thread
        })
        #expect(liveDiff1.files.map(\.path) == ["notes/live.md"])
        #expect(liveDiff1.stats == thread1.changeStats)

        // Simulate a shell command modifying/adding another file without emitting a fileChange item;
        // the active-turn poll must pick it up automatically.
        try "extra line\n".write(toFile: thread1.workspacePath + "/notes/shell.txt", atomically: true, encoding: .utf8)
        let resumed2 = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID }, resume: live1.cursor)
        // An atomic write briefly exposes its empty temporary file before the
        // rename. Wait for the complete two-file result, not just its count.
        let live2 = try await follow(resumed2.items, into: live1, timeout: .seconds(10), apply: apply, until: { model in
            model.thread?.changeStats.files == 2 && model.thread?.changeStats.additions == 3
        })
        let thread2 = try #require(live2.thread)
        #expect(thread2.changeStats.additions == 3)

        let liveDiff2: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .thread
        })
        #expect(Set(liveDiff2.files.map(\.path)) == Set(["notes/live.md", "notes/shell.txt"]))
        #expect(liveDiff2.stats == thread2.changeStats)

        // Approve the paused command so the turn settles and captures its after-checkpoint.
        let request = try #require(live2.openRequests.first)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request.id
            $0.decision = .with {
                $0.kind = .accept
                if let acceptID = request.options.first(where: { $0.kind == .accept })?.id {
                    $0.optionID = acceptID
                }
            }
        })
        let resumed3 = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID }, resume: live2.cursor)
        let settled = try await follow(resumed3.items, into: live2, timeout: .seconds(10), apply: apply, until: { model in
            model.thread?.status == .idle && model.turns.values.first?.hasChangeStats == true
        })

        // Post-settlement edits on disk must not leak into settled `.thread` diff.
        let worktreePath = try #require(settled.thread?.workspacePath)
        try "external\n".write(toFile: worktreePath + "/external.txt", atomically: true, encoding: .utf8)
        let settledDiff: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .thread
        })
        #expect(Set(settledDiff.files.map(\.path)) == Set(["notes/live.md", "notes/shell.txt"]))
        #expect(settledDiff.stats == settled.thread?.changeStats)
    }

    @Test func sharedMainCheckoutIsolatesConcurrentThreadsAndExternalEdits() async throws {
        let fixture = Fixture()
        let repo = try await fixture.repository()
        let driverA = ReplayDriver(script: ReplayScript(turns: [[
            .writeFile(id: "wa", path: "a.swift", content: "let a = 1\n", approval: false),
            .command(id: "ca", command: "echo pause-a", approval: true, exitCode: 0, output: ""),
        ]]), pace: .milliseconds(1), kind: "replay-a", isSynthetic: false)
        let driverB = ReplayDriver(script: ReplayScript(turns: [[
            .writeFile(id: "wb", path: "b.swift", content: "let b = 1\nlet b2 = 2\n", approval: false),
            .command(id: "cb", command: "echo pause-b", approval: true, exitCode: 0, output: ""),
        ]]), pace: .milliseconds(1), kind: "replay-b", isSynthetic: false)

        var configuration = fixture.configuration(others: [driverA, driverB])
        configuration.liveChangeStatsDebounce = .milliseconds(40)
        configuration.liveChangeStatsMinInterval = .milliseconds(40)
        configuration.liveChangeStatsPollInterval = .milliseconds(120)

        let host = try await VeilHost.start(configuration)
        try await host.probeProviders()
        let client = try await fixture.client()
        defer { Task { client.close(); await host.shutdown() } }

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instA = try #require(providers.providers.first { $0.driver == "replay-a" }?.id)
        let instB = try #require(providers.providers.first { $0.driver == "replay-b" }?.id)

        let threadA: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instA }
            $0.initialMessage = .with { $0.text = "Write a.swift" }
        })
        let threadB: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instB }
            $0.initialMessage = .with { $0.text = "Write b.swift" }
        })

        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let streamA = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadA.threadID })
        let streamB = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadB.threadID })

        let pausedA = try await follow(streamA.items, into: ThreadModel(), timeout: .seconds(10), apply: apply, until: {
            $0.thread?.status == .waitingApproval && $0.thread?.changeStats.files == 1
        })
        let pausedB = try await follow(streamB.items, into: ThreadModel(), timeout: .seconds(10), apply: apply, until: {
            $0.thread?.status == .waitingApproval && $0.thread?.changeStats.files == 1
        })

        // External write while both shared-checkout threads are paused (waitingApproval / read-only idle).
        try "let ext = 1\n".write(toFile: repo + "/external.swift", atomically: true, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(300))

        let liveDiffA: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = threadA.threadID
            $0.source = .thread
        })
        let liveDiffB: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = threadB.threadID
            $0.source = .thread
        })
        let uncommitted: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = threadA.threadID
            $0.source = .uncommitted
        })
        #expect(liveDiffA.files.map(\.path) == ["a.swift"])
        #expect(liveDiffA.stats == VPChangeStats.with { $0.files = 1; $0.additions = 1; $0.deletions = 0 })
        #expect(liveDiffB.files.map(\.path) == ["b.swift"])
        #expect(liveDiffB.stats == VPChangeStats.with { $0.files = 1; $0.additions = 2; $0.deletions = 0 })
        #expect(Set(uncommitted.files.map(\.path)) == Set(["a.swift", "b.swift", "external.swift"]))

        for req in [pausedA.openRequests.first, pausedB.openRequests.first] {
            let request = try #require(req)
            let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
                $0.requestID = request.id
                $0.decision = .with {
                    $0.kind = .accept
                    if let acceptID = request.options.first(where: { $0.kind == .accept })?.id { $0.optionID = acceptID }
                }
            })
        }

        let resA = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadA.threadID }, resume: pausedA.cursor)
        let resB = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadB.threadID }, resume: pausedB.cursor)
        let settledA = try await follow(resA.items, into: pausedA, timeout: .seconds(10), apply: apply, until: {
            $0.thread?.status == .idle && $0.turns.values.first?.hasChangeStats == true
        })
        let settledB = try await follow(resB.items, into: pausedB, timeout: .seconds(10), apply: apply, until: {
            $0.thread?.status == .idle && $0.turns.values.first?.hasChangeStats == true
        })

        #expect(settledA.thread?.changeStats.files == 1)
        #expect(settledA.thread?.changeStats.additions == 1)
        #expect(settledB.thread?.changeStats.files == 1)
        #expect(settledB.thread?.changeStats.additions == 2)
    }

    @Test func sharedMainCheckoutAttributesMutatingCommandAndIgnoresExternalEditsDuringReadOnlyWork() async throws {
        let fixture = Fixture()
        let repo = try await fixture.repository()
        let driver = MutatingCommandDriver {
            try? "let unrelated = true\n".write(toFile: repo + "/unrelated.swift", atomically: true, encoding: .utf8)
        }
        var configuration = fixture.configuration(others: [driver])
        configuration.liveChangeStatsDebounce = .milliseconds(40)
        configuration.liveChangeStatsMinInterval = .milliseconds(40)
        configuration.liveChangeStatsPollInterval = .milliseconds(120)

        let host = try await VeilHost.start(configuration)
        try await host.probeProviders()
        let client = try await fixture.client()
        defer { Task { client.close(); await host.shutdown() } }

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "mutator" }?.id)

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instance }
            $0.initialMessage = .with { $0.text = "Run script" }
        })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })

        let paused = try await follow(stream.items, into: ThreadModel(), timeout: .seconds(10), apply: apply, until: {
            $0.thread?.status == .waitingApproval && $0.thread?.changeStats.files == 1
        })
        #expect(paused.thread?.changeStats.files == 1)
        #expect(paused.thread?.changeStats.additions == 1)

        let liveDiff: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .thread
        })
        #expect(liveDiff.files.map(\.path) == ["generated.swift"])

        let request = try #require(paused.openRequests.first)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        let resumed = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID }, resume: paused.cursor)
        let settled = try await follow(resumed.items, into: paused, timeout: .seconds(10), apply: apply, until: {
            $0.thread?.status == .idle && $0.turns.values.first?.hasChangeStats == true
        })
        #expect(settled.thread?.changeStats.files == 1)
        #expect(settled.thread?.changeStats.additions == 1)

        let settledDiff: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .thread
        })
        #expect(settledDiff.files.map(\.path) == ["generated.swift"])

        let uncommitted: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .uncommitted
        })
        #expect(Set(uncommitted.files.map(\.path)) == Set(["generated.swift", "unrelated.swift"]))
    }
}
