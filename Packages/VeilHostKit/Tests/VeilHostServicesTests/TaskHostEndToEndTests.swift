import Foundation
import GRDB
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

@Suite struct TaskHostEndToEndTests {
    private func cleanup(_ fixture: Fixture) {
        try? FileManager.default.removeItem(atPath: fixture.socket)
        try? FileManager.default.removeItem(atPath: fixture.directory)
    }

    // MARK: QA-02, HS-01..06, VP-03, VP-05: Full task workflow over socket + version check + concurrency

    @Test func endToEndTaskLifecycleApprovalVersionCheckAndIdempotency() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let script = ReplayScript(turns: [
            [
                .command(id: "cmd-1", command: "echo hi", approval: true, exitCode: 0, output: "hi"),
                .message(id: "m-1", text: "Implemented initial fix."),
            ],
            [
                .writeFile(id: "wf-2", path: "agent.txt", content: "agent-edit\n", approval: false),
                .command(id: "cmd-2", command: "echo tests", approval: false, exitCode: 0, output: "ok"),
                .message(id: "m-2", text: "Applied requested changes."),
            ],
        ])
        let host = try await fixture.start(script: script)
        let client = try await fixture.client()
        let secondClient = try await fixture.client()
        defer {
            client.close()
            secondClient.close()
            Task { await host.shutdown() }
        }

        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList, VPEmpty())
        let instanceID = try #require(providers.providers.first?.id)

        // Start a shell subscription to verify QA-03 same-frame & live updates.
        let shellStream = client.subscribe(.shellSubscribe, VPEmpty())
        var shell = ShellModel()
        let applyShell: @Sendable (inout ShellModel, VPClient.StreamItem) throws -> Void = { m, item in
            m.apply(try VPShellUpdate(serializedBytes: item.payload), seq: item.seq)
        }

        // 1. Create Todo task with same command_id twice -> idempotent!
        let cmdID = CommandID.make().rawValue
        let createReq = VPTaskCreateRequest.with {
            $0.projectID = project.projectID
            $0.title = "Fix auth"
            $0.requirements = "Fix auth flow"
            $0.acceptanceCriteria = "Unit tests pass"
            $0.assigneeSelection = .with { $0.instanceID = instanceID }
            $0.startNow = false
        }
        let created1: VPTaskResponse = try await client.call(.taskCreate, createReq, commandID: cmdID)
        let created2: VPTaskResponse = try await client.call(.taskCreate, createReq, commandID: cmdID)
        #expect(created1.task.summary.id == created2.task.summary.id)
        let taskID = created1.task.summary.id
        #expect(created1.task.summary.stage == .todo)
        #expect(created1.task.summary.launch.workspaceMode == .worktree) // HS-05 Git default

        // 2. Start task -> hits command approval -> needsYou.
        let started: VPTaskResponse = try await client.call(.taskStart, VPTaskStartRequest.with { $0.taskID = taskID })
        let threadID = started.task.summary.threadID
        #expect(!threadID.isEmpty)

        shell = try await follow(shellStream.items, into: shell, apply: applyShell, until: {
            $0.tasks[taskID]?.stage == .needsYou
        })
        let blockedTask = try #require(shell.tasks[taskID])
        #expect(blockedTask.substate == .needsApproval)
        #expect(!blockedTask.blockingRequestID.isEmpty)
        // Same-frame invariant: thread is also present in shell.
        #expect(shell.threads[threadID]?.taskID == taskID)

        // 3. Approve request -> settles into awaitingReview with command evidence (HS-08).
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = blockedTask.blockingRequestID
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        shell = try await follow(shellStream.items, into: shell, apply: applyShell, until: {
            $0.tasks[taskID]?.stage == .awaitingReview
        })
        let detail1: VPTaskResponse = try await client.call(.taskGet, VPTaskGetRequest.with { $0.taskID = taskID })
        #expect(detail1.task.deliveries.count == 1)
        let delivery1ID = detail1.task.summary.currentDelivery.id
        #expect(!delivery1ID.isEmpty)

        // 4. Request changes -> round 2 settles into awaitingReview.
        let rev1: VPTaskReviewResponse = try await client.call(.taskReview, VPTaskReviewRequest.with {
            $0.taskID = taskID
            $0.deliveryID = delivery1ID
            $0.verdict = .changesRequested
            $0.comment = "Please also add test coverage"
        })
        #expect(rev1.task.summary.stage == .inProgress)
        shell = try await follow(shellStream.items, into: shell, apply: applyShell, until: {
            $0.tasks[taskID]?.stage == .awaitingReview
                && $0.tasks[taskID]?.roundCount == 2
                && $0.tasks[taskID]?.currentDelivery.evidenceLevel == .turnCommands
        })
        let detail2: VPTaskResponse = try await client.call(.taskGet, VPTaskGetRequest.with { $0.taskID = taskID })
        let delivery2ID = detail2.task.summary.currentDelivery.id
        #expect(delivery2ID != delivery1ID)
        let delivery2Command = try #require(detail2.task.currentDelivery.commandEvidence.first)
        #expect(delivery2Command.command == "echo tests")
        #expect(delivery2Command.exitCode == 0)
        #expect(delivery2Command.afterLastFileChange)

        // 5. HS-06: manually modify a file in the worktree -> accept MUST fail with task.delivery_stale!
        let worktreePath = detail2.task.workspacePath
        #expect(!worktreePath.isEmpty)
        try "dirty-edit\n".write(toFile: "\(worktreePath)/manual.txt", atomically: true, encoding: .utf8)
        do {
            let _: VPTaskReviewResponse = try await client.call(.taskReview, VPTaskReviewRequest.with {
                $0.taskID = taskID
                $0.deliveryID = delivery2ID
                $0.verdict = .accepted
            })
            Issue.record("expected task.delivery_stale")
        } catch let err as VPRemoteError {
            #expect(err.error.code == VPErrorCode.taskDeliveryStale)
        }

        // 6. Manual `task.deliver` snapshots current state -> stale turn command evidence is downgraded,
        //    history is preserved, and accept succeeds!
        let redelivered: VPTaskResponse = try await client.call(.taskDeliver, VPTaskDeliverRequest.with { $0.taskID = taskID })
        let delivery3ID = redelivered.task.summary.currentDelivery.id
        #expect(delivery3ID != delivery2ID)
        #expect(redelivered.task.currentDelivery.commandEvidence.count == 1)
        let delivery3Command = try #require(redelivered.task.currentDelivery.commandEvidence.first)
        #expect(delivery3Command.itemID == delivery2Command.itemID)
        #expect(delivery3Command.command == "echo tests")
        #expect(delivery3Command.exitCode == 0)
        #expect(!delivery3Command.afterLastFileChange)
        let historicalDelivery2 = try #require(redelivered.task.deliveries.first { $0.id == delivery2ID })
        #expect(historicalDelivery2.commandEvidence.first?.afterLastFileChange == true)

        // Two clients concurrently accepting same delivery: both observe done,
        // and exactly one gets alreadyApplied = true (CAS idempotency).
        let acceptReq = VPTaskReviewRequest.with {
            $0.taskID = taskID
            $0.deliveryID = delivery3ID
            $0.verdict = .accepted
        }
        async let accepted1Call: VPTaskReviewResponse = client.call(.taskReview, acceptReq)
        async let accepted2Call: VPTaskReviewResponse = secondClient.call(.taskReview, acceptReq)
        let (accepted1, accepted2) = try await (accepted1Call, accepted2Call)
        #expect(accepted1.task.summary.stage == .done)
        #expect(accepted2.task.summary.stage == .done)
        #expect(accepted1.alreadyApplied != accepted2.alreadyApplied)

        // Active set eviction: task disappears from shell.tasks via inactiveTaskIds (ENG-13).
        shell = try await follow(shellStream.items, into: shell, apply: applyShell, until: {
            $0.tasks[taskID] == nil
        })

        // Terminal task is still retrievable via task.list(onlyTerminal: true).
        let listed: VPTaskListResponse = try await client.call(.taskList, VPTaskListRequest.with {
            $0.onlyTerminal = true
        })
        #expect(listed.tasks.contains { $0.id == taskID && $0.stage == .done })
    }

    // MARK: HS-07: Project verify trust confirmation, pass, fail, and command change re-confirm

    @Test func taskVerifyTrustsRunsAndRequiresReconfirmationOnCommandChange() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let script = ReplayScript(turns: [[.message(id: "m1", text: "Ready.")]])
        let host = try await fixture.start(script: script)
        let client = try await fixture.client()
        defer { client.close(); Task { await host.shutdown() } }

        let repo = try await fixture.repository()
        let veilDir = "\(repo)/.veil"
        try FileManager.default.createDirectory(atPath: veilDir, withIntermediateDirectories: true)
        let configPath = "\(veilDir)/project.json"
        try #"{"verify":"echo verify-ok"}"#.write(toFile: configPath, atomically: true, encoding: .utf8)

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList, VPEmpty())
        let instanceID = try #require(providers.providers.first?.id)

        let shellStream = client.subscribe(.shellSubscribe, VPEmpty())
        let applyShell: @Sendable (inout ShellModel, VPClient.StreamItem) throws -> Void = { m, item in
            m.apply(try VPShellUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let created: VPTaskResponse = try await client.call(.taskCreate, VPTaskCreateRequest.with {
            $0.projectID = project.projectID
            $0.title = "Verify test"
            $0.requirements = "Run verify"
            $0.assigneeSelection = .with { $0.instanceID = instanceID }
            $0.launch = .with { $0.workspaceMode = .main }
            $0.startNow = true
        })
        let taskID = created.task.summary.id
        _ = try await follow(shellStream.items, into: ShellModel(), apply: applyShell, until: {
            $0.tasks[taskID]?.stage == .awaitingReview
        })

        // 1. First verify without trustDigest -> requiresTrust with command & digest.
        let prompt1: VPTaskVerifyResponse = try await client.call(.taskVerify, VPTaskVerifyRequest.with { $0.taskID = taskID })
        #expect(prompt1.requiresTrust)
        #expect(prompt1.commandText == "echo verify-ok")
        let digest = prompt1.commandDigest
        #expect(!digest.isEmpty)

        // 2. Confirm with trustDigest -> executes and succeeds.
        let passed: VPTaskVerifyResponse = try await client.call(.taskVerify, VPTaskVerifyRequest.with {
            $0.taskID = taskID
            $0.trustDigest = digest
        })
        #expect(!passed.requiresTrust)
        #expect(passed.task.currentDelivery.hasHostVerification)
        #expect(passed.task.currentDelivery.hostVerification.exitCode == 0)
        #expect(!passed.task.currentDelivery.hostVerification.invalidated)

        // 3. Change verify command in .veil/project.json -> must require re-confirmation, then run failing command!
        try #"{"verify":"exit 7"}"#.write(toFile: configPath, atomically: true, encoding: .utf8)
        let prompt2: VPTaskVerifyResponse = try await client.call(.taskVerify, VPTaskVerifyRequest.with { $0.taskID = taskID })
        #expect(prompt2.requiresTrust)
        let newDigest = prompt2.commandDigest
        #expect(!newDigest.isEmpty)
        #expect(newDigest != digest)

        let failed: VPTaskVerifyResponse = try await client.call(.taskVerify, VPTaskVerifyRequest.with {
            $0.taskID = taskID
            $0.trustDigest = newDigest
        })
        #expect(!failed.requiresTrust)
        #expect(failed.task.currentDelivery.hasHostVerification)
        #expect(failed.task.currentDelivery.hostVerification.exitCode == 7)
    }

    // MARK: HOST-08: IncompatibleDatabaseGate refuses operations & archives on confirm

    @Test func incompatibleDatabaseGateProtectsOldDBUntilConfirmedArchive() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        try FileManager.default.createDirectory(atPath: fixture.directory, withIntermediateDirectories: true)
        let dbPath = "\(fixture.directory)/state.sqlite"
        do {
            let db = try DatabaseQueue(path: dbPath)
            try await db.write { conn in
                try conn.execute(sql: "CREATE TABLE legacy (id TEXT); INSERT INTO legacy VALUES ('keep-me');")
                try conn.execute(sql: "PRAGMA user_version = 0")
            }
        }
        let originalBytes = try Data(contentsOf: URL(fileURLWithPath: dbPath))

        let err = DatabaseFormatError(path: dbPath, found: 0, expected: EngineStore.formatVersion)
        let gateTask = Task {
            try await IncompatibleDatabaseGate.serveUntilArchived(
                error: err, dataDirectory: fixture.directory, socketPath: fixture.socket, appVersion: "test"
            )
        }
        // Wait briefly for socket bind.
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: fixture.socket) {
            try await Task.sleep(for: .milliseconds(20))
        }

        let client = try await fixture.client()
        defer { client.close() }

        // Regular RPC returns host.database_incompatible without modifying DB.
        do {
            let _: VPProjectListResponse = try await client.call(.projectList, VPEmpty())
            Issue.record("expected host.database_incompatible")
        } catch let callErr as VPRemoteError {
            #expect(callErr.error.code == VPErrorCode.hostDatabaseIncompatible)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: dbPath)) == originalBytes)

        // Confirming archive renames old DB and exits gate cleanly.
        let archived: VPHostDatabaseArchiveResponse = try await client.call(.hostDatabaseArchive, VPEmpty())
        #expect(!archived.archivedPath.isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: archived.archivedPath)) == originalBytes)
        #expect(!FileManager.default.fileExists(atPath: dbPath))
        _ = try await gateTask.value
    }
}
