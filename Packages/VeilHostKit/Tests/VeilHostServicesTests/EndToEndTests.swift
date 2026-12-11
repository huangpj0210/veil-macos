import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilTransport
@testable import VeilHostServices

struct Fixture {
    let directory: String
    let socket: String

    init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-e2e-\(UUID().uuidString.prefix(8))").path
        socket = "/tmp/veil-e2e-\(UUID().uuidString.prefix(8)).sock"
    }

    /// `others`: more agents next to the replay one, for switching between agents.
    func configuration(script: ReplayScript? = nil, pace: Duration = .milliseconds(1), others: [any ProviderDriver] = []) -> VeilHost.Configuration {
        VeilHost.Configuration(dataDirectory: directory, socketPath: socket, worktreesRoot: "\(directory)/worktrees", scratchRoot: "\(directory)/scratch",
                               drivers: [ReplayDriver(script: script, pace: pace)] + others, resolveLoginShell: false, appVersion: "test",
                               probeOnStart: false)
    }

    func start(script: ReplayScript? = nil, pace: Duration = .milliseconds(1), others: [any ProviderDriver] = []) async throws -> VeilHost {
        let host = try await VeilHost.start(configuration(script: script, pace: pace, others: others))
        try await host.probeProviders()
        return host
    }

    func client() async throws -> VPClient {
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        let hello = try await client.handshake(kind: .cli, appVersion: "test")
        #expect(hello.scope == .full)
        return client
    }

    func repository() async throws -> String {
        let path = "\(directory)/repo"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let environment = ProcessInfo.processInfo.environment
        for arguments in [["init", "-q", "-b", "main"], ["-c", "user.name=T", "-c", "user.email=t@e", "commit", "-q", "--allow-empty", "-m", "init"]] {
            _ = try await CommandRunner.run("/usr/bin/git", arguments, environment: environment, directory: path)
        }
        return path
    }
}

/// Consumes a subscription until `done` holds, with a deadline.
func follow<Model: Sendable>(_ items: AsyncThrowingStream<VPClient.StreamItem, any Error>, into model: Model, timeout: Duration = .seconds(10),
                                     apply: @escaping @Sendable (inout Model, VPClient.StreamItem) throws -> Void,
                                     onUpdate: @escaping @Sendable (Model) async throws -> Void = { _ in },
                                     until done: @escaping @Sendable (Model) -> Bool) async throws -> Model {
    try await withThrowingTaskGroup(of: Model?.self) { group in
        group.addTask {
            var current = model
            for try await item in items {
                try apply(&current, item)
                try await onUpdate(current)
                if done(current) { return current }
            }
            return current
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            return nil
        }
        let first = try await group.next()!
        group.cancelAll()
        guard let result = first else { throw CancellationError() }
        return result
    }
}

private func replayInstance(_ client: VPClient) async throws -> String {
    let providers: VPProviderListResponse = try await client.call(.providerList)
    let replay = try #require(providers.providers.first { $0.driver == "replay" })
    #expect(replay.state == .ready)
    return replay.id
}

@Suite(.serialized) struct EndToEndTests {
    @Test func sessionContextSurvivesReconnectAndRestart() async throws {
        let fixture = Fixture()
        let reading = ContextUsage(usedTokens: 31415, windowTokens: 100000, autoCompactTokens: 85000)
        let host = try await fixture.start(script: ReplayScript(turns: [[.context(reading)]]))
        let client = try await fixture.client()
        let instance = try await replayInstance(client)
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = instance }
        })
        let request = VPThreadSubscribeRequest.with { $0.threadID = created.threadID; $0.window = 1 }
        let stream = client.subscribe(.threadSubscribe, request)
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let before = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.hasSnapshot })
        #expect(before.thread?.hasContextUsage == false)
        let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Measure" }
        })
        let done = try await follow(stream.items, into: before, apply: apply, until: { $0.turns[sent.turnID]?.status == .completed })
        let usage = try #require(done.thread?.contextUsage)
        #expect(usage.usedTokens == 31415)
        #expect(usage.windowTokens == 100000)
        #expect(usage.autoCompactTokens == 85000)
        #expect(usage.reportedAtMs > 0)
        #expect(done.turns[sent.turnID]?.usage.inputTokens == 1200)
        client.close()
        await host.shutdown()

        let restarted = try await fixture.start()
        defer { Task { await restarted.shutdown() } }
        let fresh = try await fixture.client()
        defer { fresh.close() }
        let resumed = fresh.subscribe(.threadSubscribe, request)
        let snapshot = try await follow(resumed.items, into: ThreadModel(), apply: apply, until: { $0.hasSnapshot })
        #expect(snapshot.thread?.contextUsage == usage)
    }

    @Test func publishedModelCatalogReachesClients() async throws {
        let fixture = Fixture()
        let catalog = [
            ModelInfo(id: "swift", displayName: "Swift One", isDefault: true, efforts: ["low", "high"], defaultEffort: "low",
                      serviceTiers: [.init(id: "priority", displayName: "Fast", description: "Quicker, more usage")],
                      providerID: "p1", providerName: "Provider One"),
            ModelInfo(id: "legacy", displayName: "Legacy", hidden: true, defaultServiceTier: "priority"),
        ]
        let host = try await fixture.start(script: ReplayScript(turns: [], models: catalog))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" })
        #expect(replay.models.map(\.id) == ["swift", "legacy"])
        #expect(replay.models[0].providerID == "p1")
        #expect(replay.models[0].providerName == "Provider One")
        #expect(replay.models[1].providerID.isEmpty)
        #expect(replay.models[0].efforts == ["low", "high"])
        #expect(replay.models[0].serviceTiers.map(\.id) == ["priority"])
        #expect(replay.models[0].serviceTiers.first?.displayName == "Fast")
        #expect(replay.models[0].serviceTiers.first?.description_p == "Quicker, more usage")
        #expect(replay.models[0].defaultServiceTier.isEmpty)
        #expect(!replay.models[0].hidden)
        #expect(replay.models[1].hidden)
        #expect(replay.models[1].defaultServiceTier == "priority")
        client.close()
    }

    @Test func turnWithApprovalOverTheUnixSocket() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let instance = try await replayInstance(client)

        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        #expect(!project.alreadyExisted)

        let shell = client.subscribe(.shellSubscribe)
        let commandID = TypeID.make("cmd")
        let create = VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instance }
            $0.runtimeMode = .autoAcceptEdits
            $0.initialMessage = .with { $0.text = "Tidy up the README"; $0.clientMessageID = "local-1" }
        }
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, create, commandID: commandID)
        let again: VPThreadCreateResponse = try await client.call(.threadCreate, create, commandID: commandID)
        #expect(again.threadID == created.threadID)

        let thread = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let waiting = try await follow(thread.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { !$0.openRequests.isEmpty })
        let request = try #require(waiting.openRequests.first)
        #expect(request.kind == .commandApproval)
        #expect(request.command == "ls")
        #expect(waiting.thread?.status == .waitingApproval)

        let sidebar = try await follow(shell.items, into: ShellModel(), apply: { model, item in
            model.apply(try VPShellUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.counts.needsYou == 1 })
        #expect(sidebar.threads[created.threadID]?.group == .needsYou)
        #expect(sidebar.projects[project.projectID]?.isGitRepo == true)

        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        await #expect(throws: VPRemoteError.self) {
            let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
                $0.requestID = request.id
                $0.decision = .with { $0.kind = .decline }
            })
        }

        let resumed = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID }, resume: waiting.cursor)
        let finished = try await follow(resumed.items, into: waiting, apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.thread?.status == .idle && $0.turns.values.allSatisfy { $0.status == .completed } })
        let timeline = finished.timeline
        #expect(timeline.first?.kind == .userMessage)
        #expect(timeline.first?.text == "Tidy up the README")
        #expect(timeline.first?.clientMessageID == "local-1")
        #expect(timeline.contains { $0.kind == .assistantMessage && $0.text == "Looking into: Tidy up the README" })
        #expect(timeline.contains { $0.kind == .command && $0.status == .completed && $0.command.exitCode == 0 })
        #expect(timeline.allSatisfy { $0.status != .inProgress })
        #expect(finished.openRequests.isEmpty)

        // A fresh snapshot agrees with the incrementally built model.
        let fresh = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let snapshot = try await follow(fresh.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.hasSnapshot })
        #expect(snapshot.timeline.map(\.text) == timeline.map(\.text))
        #expect(snapshot.timeline.map(\.status) == timeline.map(\.status))

        let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
            $0.threadID = created.threadID
            $0.beforeOrdinal = timeline.last!.ordinal
            $0.limit = 2
        })
        #expect(page.items.map(\.ordinal) == timeline.dropLast().suffix(2).map(\.ordinal))
        #expect(page.hasMoreBefore_p)
        client.close()
    }

    @Test func turnChangesAreReviewableAsDiffs() async throws {
        let fixture = Fixture()
        let script = ReplayScript(turns: [
            [.writeFile(id: "f", path: "notes/todo.md", content: "- ship it\n- celebrate\n", approval: false),
             .message(id: "m", text: "Wrote the notes.")],
            [.writeFile(id: "f", path: "notes/todo.md", content: "- ship it\n", approval: false)],
        ])
        let host = try await fixture.start(script: script)
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let instance = try await replayInstance(client)
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .worktree
            $0.selection = .with { $0.instanceID = instance }
            $0.initialMessage = .with { $0.text = "Write release notes" }
        })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let review = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.thread?.status == .needsReview })
        #expect(review.thread?.weakAttention == true)
        #expect(review.thread?.group == .needsYou)
        #expect(review.thread?.turnStartedAtMs ?? 0 > 0)
        #expect(review.thread?.turnCompletedAtMs ?? 0 >= review.thread?.turnStartedAtMs ?? 0)
        let turn = try #require(review.turns.values.first)
        #expect(turn.changeStats.files == 1 && turn.changeStats.additions == 2)

        let diff: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = created.threadID; $0.source = .turn })
        #expect(diff.turnID == turn.id)
        #expect(diff.files.map(\.path) == ["notes/todo.md"])
        #expect(diff.files.first?.kind == .add)
        #expect(diff.files.first?.hunks.first?.lines.map(\.text) == ["- ship it", "- celebrate"])
        #expect(diff.stats.additions == 2)

        let uncommitted: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .uncommitted
        })
        #expect(uncommitted.files.map(\.path) == ["notes/todo.md"])
        let base: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = created.threadID; $0.source = .base })
        #expect(base.baseRef == "main")
        #expect(base.files.map(\.path) == ["notes/todo.md"])
        let commits: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = created.threadID; $0.source = .commit })
        #expect(commits.commits.map(\.subject) == ["init"])
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "source"])) {
            let _: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = created.threadID })
        }

        let _: VPEmpty = try await client.call(.threadMarkReviewed, VPThreadMarkReviewedRequest.with { $0.threadID = created.threadID })
        let resumed = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID }, resume: review.cursor)
        let settled = try await follow(resumed.items, into: review, apply: apply, until: { $0.thread?.status == .idle })
        #expect(settled.thread?.group == .inProgress)

        // Removing one of two new lines is -1 for this turn, +1 for the
        // thread. Subsequent edits outside the thread belong to neither.
        let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Keep just the first line" }
        })
        let updates = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID }, resume: settled.cursor)
        let edited = try await follow(updates.items, into: settled, apply: apply, until: {
            $0.turns.count == 2 && $0.thread?.status == .needsReview
        })
        let summary = try #require(edited.thread)
        try "unrelated\n".write(toFile: summary.workspacePath + "/external.txt", atomically: true, encoding: .utf8)
        let net: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = created.threadID; $0.source = .thread })
        #expect(net.source == .thread && net.turnID.isEmpty)
        #expect(net.files.map(\.path) == ["notes/todo.md"])
        #expect(net.stats == summary.changeStats)
        #expect(net.stats.additions == 1 && net.stats.deletions == 0)
        let latest: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = created.threadID; $0.source = .turn })
        #expect(latest.stats.additions == 0 && latest.stats.deletions == 1)

        // A scratch thread has no repository to diff.
        let scratch: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = instance }
        })
        let scratchStream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = scratch.threadID })
        _ = try await follow(scratchStream.items, into: ThreadModel(), apply: apply, until: { $0.thread?.workspacePath.isEmpty == false })
        await #expect(throws: VPRemoteError.self) {
            let _: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = scratch.threadID; $0.source = .turn })
        }

        // HOST-03: the scratch folder becomes a project in place.
        let promoted: VPProjectAddResponse = try await client.call(.threadPromote, VPThreadPromoteRequest.with {
            $0.threadID = scratch.threadID
            $0.name = "Sketches"
        })
        let projects: VPProjectListResponse = try await client.call(.projectList)
        let sketches = try #require(projects.projects.first { $0.id == promoted.projectID })
        #expect(sketches.name == "Sketches")
        let moved = try await follow(client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = scratch.threadID }).items,
                                     into: ThreadModel(), apply: apply, until: { $0.hasSnapshot })
        #expect(moved.thread?.projectID == promoted.projectID)
        #expect(moved.thread?.workspaceMode == .main)
        #expect(moved.thread?.workspacePath == sketches.rootPath)
        client.close()
    }

    @Test func restartInterruptsTheRunningTurn() async throws {
        let fixture = Fixture()
        let slow = ReplayScript(turns: [[.message(id: "m", text: String(repeating: "word ", count: 400))]])
        let firstHost = try await fixture.start(script: slow, pace: .milliseconds(20))
        let firstClient = try await fixture.client()
        let instance = try await replayInstance(firstClient)
        let created: VPThreadCreateResponse = try await firstClient.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = instance }
            $0.initialMessage = .with { $0.text = "Write a long essay" }
        })
        let stream = firstClient.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        _ = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.thread?.status == .running && $0.timeline.contains { $0.kind == .assistantMessage && !$0.text.isEmpty } })
        firstClient.close()
        await firstHost.shutdown()

        let host = try await fixture.start(script: slow)
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let after = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let recovered = try await follow(after.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.hasSnapshot })
        #expect(recovered.thread?.status == .interrupted)
        #expect(recovered.thread?.group == .needsYou)
        #expect(recovered.thread?.statusError.code == VPErrorCode.turnInterruptedByRestart)
        #expect(recovered.timeline.first { $0.kind == .assistantMessage }?.status == .interrupted)
        client.close()
    }

    @Test func attachmentsAreStoredOnTheHostAndShownOnTheMessage() async throws {
        let fixture = Fixture()
        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "m", text: "Seen.")]]))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let instance = try await replayInstance(client)

        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let uploaded: VPAttachment = try await client.call(.blobPut, VPBlobPutRequest.with {
            $0.fileName = "../../Screen Shot.png"
            $0.mediaType = "image/png"
            $0.data = png
        })
        #expect(uploaded.blobID.count == 64)
        #expect(uploaded.fileName == "Screen Shot.png")
        #expect(uploaded.byteSize == UInt64(png.count))
        #expect(uploaded.path.isEmpty)
        let stored = "\(fixture.directory)/blobs/\(uploaded.blobID)/Screen Shot.png"
        #expect(FileManager.default.contents(atPath: stored) == png)
        let again: VPAttachment = try await client.call(.blobPut, VPBlobPutRequest.with { $0.fileName = "Screen Shot.png"; $0.data = png })
        #expect(again.blobID == uploaded.blobID)

        let referenced = "\(fixture.directory)/notes.md"
        try "# Notes\n".write(toFile: referenced, atomically: true, encoding: .utf8)
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = .with { $0.instanceID = instance }
            $0.initialMessage = .with {
                $0.text = "What do you see?"
                $0.attachments = [uploaded, .with { $0.path = referenced }]
            }
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let model = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.timeline.contains { $0.kind == .userMessage } })
        let message = try #require(model.timeline.first { $0.kind == .userMessage })
        #expect(message.attachments.map(\.fileName) == ["Screen Shot.png", "notes.md"])
        #expect(message.attachments.allSatisfy { $0.path.isEmpty }, "host paths stay on the host")

        await #expect(throws: VPRemoteError(code: VPErrorCode.attachmentNotFound, args: ["name": "ghost.png"])) {
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.message = .with { $0.attachments = [.with { $0.blobID = String(repeating: "a", count: 64); $0.fileName = "ghost.png" }] }
            })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.attachmentTooLarge, args: ["limit_mb": "6"])) {
            let _: VPAttachment = try await client.call(.blobPut, VPBlobPutRequest.with { $0.fileName = "big.bin"; $0.data = Data(count: 6 * 1024 * 1024 + 1) })
        }
        client.close()
    }

    @Test func hostSettingsLiveOnTheHostAndSurviveRestarts() async throws {
        let fixture = Fixture()
        let firstHost = try await fixture.start()
        let client = try await fixture.client()
        let repo = try await fixture.repository()
        let veilDir = URL(fileURLWithPath: repo).appendingPathComponent(".veil")
        try FileManager.default.createDirectory(at: veilDir, withIntermediateDirectories: true)
        try #"{"browser":{"access":"deny"},"defaults":{"driver":"replay","runtimeMode":"supervised"},"actions":[{"id":"test","name":"Run Checks","command":"swift test"}]}"#
            .write(to: veilDir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        let added: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })

        let scope = SurfaceAccessStore.scope(projectID: ProjectID(added.projectID), workspacePath: nil)
        firstHost.context.browser?.accessStore.grant(kind: .browser, scope: scope)

        let defaults: VPHostSettings = try await client.call(.settingsGet)
        #expect(defaults.globalConcurrency == 8 && defaults.perProjectConcurrency == 4)
        #expect(defaults.browserAccess == .ask && defaults.deviceAccess == .ask)
        #expect(defaults.replyLanguage == .system)
        #expect(defaults.surfaceGrants.contains { $0.kind == "browser" && $0.scope == scope && $0.projectID == added.projectID })
        let overview = try #require(defaults.projectConfigs.first { $0.projectID == added.projectID })
        #expect(overview.hasConfigFile_p)
        #expect(overview.browserOverride == .deny)
        #expect(overview.defaultDriver == "replay")
        #expect(overview.defaultRuntimeMode == .supervised)
        #expect(overview.actionNames == ["Run Checks"])

        let updated: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings = .with {
                $0.globalConcurrency = 3
                $0.perProjectConcurrency = 2
                $0.browserAccess = .allow
                $0.deviceAccess = .deny
                $0.replyLanguage = .zhHans
            }
            $0.revokeGrants = [.with {
                $0.kind = "browser"
                $0.scope = scope
            }]
        })
        #expect(updated.globalConcurrency == 3 && updated.perProjectConcurrency == 2)
        #expect(updated.browserAccess == .allow && updated.deviceAccess == .deny)
        #expect(updated.replyLanguage == .zhHans)
        #expect(!updated.surfaceGrants.contains { $0.kind == "browser" && $0.scope == scope })
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "concurrency"])) {
            let _: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
                $0.settings = .with { $0.globalConcurrency = 99; $0.perProjectConcurrency = 2 }
            })
        }
        client.close()
        await firstHost.shutdown()

        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let again = try await fixture.client()
        let restored: VPHostSettings = try await again.call(.settingsGet)
        #expect(restored.globalConcurrency == 3 && restored.perProjectConcurrency == 2)
        #expect(restored.browserAccess == .allow && restored.deviceAccess == .deny)
        #expect(restored.replyLanguage == .zhHans)
        #expect(!restored.surfaceGrants.contains { $0.kind == "browser" && $0.scope == scope })
        again.close()
    }

    @Test func callsAreAuthorizedOneByOne() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }

        let (hostSide, clientSide) = InMemoryTransport.pair()
        host.serve(hostSide, origin: .device(DeviceID.make()), scope: .readOnly)
        let client = VPClient(transport: clientSide)

        await #expect(throws: VPRemoteError(code: VPErrorCode.protocolHelloRequired)) {
            let _: VPHostInfo = try await client.call(.hostInfo)
        }
        let hello = try await client.handshake(kind: .iosApp, appVersion: "test")
        #expect(hello.scope == .readOnly)
        #expect(!hello.hostID.isEmpty)
        let info: VPHostInfo = try await client.call(.hostInfo)
        #expect(info.hostID == hello.hostID)
        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": "turn.send"])) {
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with { $0.threadID = "thr_x" })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": "request.respond"])) {
            let _: VPEmpty = try await client.call(.requestRespond)
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": "surface.prewarm"])) {
            let _: VPEmpty = try await client.call(.surfacePrewarm)
        }
        client.close()
    }

    @Test func protocolErrorsAreCodes() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()

        await #expect(throws: VPRemoteError(code: VPErrorCode.projectPathNotFound, args: ["path": "/definitely/missing"])) {
            let _: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = "/definitely/missing" })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.threadNotFound, args: ["thread": "thr_01jf3q6z9ve2s8x4tqk5m7c0bd"])) {
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = "thr_01jf3q6z9ve2s8x4tqk5m7c0bd"
                $0.message = .with { $0.text = "hi" }
            })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.protocolMissingCommandID)) {
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest(), commandID: "not-a-command-id")
        }
        let missing = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = "thr_01jf3q6z9ve2s8x4tqk5m7c0bd" })
        await #expect(throws: VPRemoteError.self) { for try await _ in missing.items {} }

        let doctor: VPDoctorRunResponse = try await client.call(.doctorRun)
        #expect(doctor.checks.contains { $0.id == "base.git" && $0.status == .ok })
        #expect(doctor.checks.contains { $0.id == "provider.replay" && $0.status == .ok })
        client.close()
    }

    @Test func worktreeThreadsGetTheirOwnCheckoutAndCheckpoints() async throws {
        let fixture = Fixture()
        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "m", text: "ok")]]))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let instance = try await replayInstance(client)
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .worktree
            $0.selection = .with { $0.instanceID = instance }
            $0.initialMessage = .with { $0.text = "Add a changelog" }
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let done = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.thread?.status == .idle && $0.turns.values.contains { $0.status == .completed } })
        let summary = try #require(done.thread)
        #expect(summary.workspaceMode == .worktree)
        #expect(summary.branch.hasPrefix("veil/add-a-changelog-"))
        #expect(summary.workspacePath.hasPrefix("\(fixture.directory)/worktrees/repo/add-a-changelog-"))
        #expect(FileManager.default.fileExists(atPath: summary.workspacePath))

        // Both checkpoints land as hidden refs once the turn settles.
        var refs = ""
        for _ in 0..<100 {
            refs = try await CommandRunner.run("/usr/bin/git", ["for-each-ref", "refs/veil/checkpoints/"], environment: [:], directory: repo).stdout
            if refs.contains("-after") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(refs.contains("0001-before"))
        #expect(refs.contains("0001-after"))
        client.close()
    }

    @Test func blobsSafeNameAndResolveRejectSymlinksAndOversizeImages() throws {
        let dir = NSTemporaryDirectory() + "veil-blobs-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let blobs = Blobs(root: dir + "/blobs")

        #expect(Blobs.safeName("../../..//evil\0\n.png") == "evil__.png")
        #expect(!Blobs.safeName("../..").contains(".."))
        #expect(Blobs.safeName("..") == "attachment")
        #expect(Blobs.safeName("a/b\\c\n.txt") == "c_.txt")
        #expect(Blobs.safeName("../../Screen Shot.png") == "Screen Shot.png")

        let outside = dir + "/secret.png"
        FileManager.default.createFile(atPath: outside, contents: Data(repeating: 0x41, count: Blobs.maxBytes + 1))
        #expect(throws: DomainError.self) {
            _ = try blobs.resolve([VPAttachment.with {
                $0.fileName = "big.png"
                $0.mediaType = "image/png"
                $0.path = outside
            }])
        }

        let stored = try blobs.put(fileName: "ok.txt", mediaType: "text/plain", data: Data("hi".utf8))
        let blobDir = (blobs.root as NSString).appendingPathComponent(stored.blobID)
        let linkName = "link.txt"
        try FileManager.default.createSymbolicLink(atPath: (blobDir as NSString).appendingPathComponent(linkName), withDestinationPath: "/etc/hosts")
        #expect(throws: DomainError.self) {
            _ = try blobs.resolve([VPAttachment.with {
                $0.blobID = stored.blobID
                $0.fileName = linkName
                $0.mediaType = "text/plain"
            }])
        }
    }

    @Test func remoteDeviceIsDeniedLocalOnlyHostOperations() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let (hostSide, clientSide) = InMemoryTransport.pair()
        host.serve(hostSide, origin: .device(DeviceID.make()), scope: .full)
        let remote = VPClient(transport: clientSide)
        _ = try await remote.handshake(kind: .iosApp, appVersion: "test")

        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": VPOperation.projectAdd.rawValue])) {
            let _: VPProjectAddResponse = try await remote.call(.projectAdd, VPProjectAddRequest.with { $0.path = fixture.directory })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": VPOperation.projectUpdate.rawValue])) {
            let _: VPProjectUpdateResponse = try await remote.call(.projectUpdate, VPProjectUpdateRequest.with {
                $0.projectID = "prj_01jf3q6z9ve2s8x4tqk5m7c0zz"
                $0.name = "Remote Rename"
            })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": VPOperation.projectDelete.rawValue])) {
            let _: VPEmpty = try await remote.call(.projectDelete, VPProjectDeleteRequest.with { $0.projectID = "prj_01jf3q6z9ve2s8x4tqk5m7c0zz" })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": VPOperation.settingsPut.rawValue])) {
            let _: VPHostSettings = try await remote.call(.settingsPut, VPSettingsPutRequest())
        }
        remote.close()
    }

    @Test func shellSubscriptionCatchUpFiltersUnrelatedEvents() async throws {
        let fixture = Fixture()
        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "m", text: "ok")]]))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let instance = try await replayInstance(client)
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = instance }
            $0.initialMessage = .with { $0.text = "Hello" }
        })
        let threadStream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        _ = try await follow(threadStream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns.values.contains { $0.status == .completed } })
        let _: VPEmpty = try await client.call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
            $0.threadID = created.threadID
            $0.pinned = true
        })

        let page = try #require(try host.context.store.events(after: 1, limit: 5000))
        let sub = ShellSubscription(host: host.context, send: { _, _ in })
        let lastNonRelevantSeq = try #require(page.events.last { !sub.isRelevant($0.payload) }?.seq)
        let resumed = client.subscribe(.shellSubscribe, resume: lastNonRelevantSeq)
        var iterator = resumed.items.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first != nil)
        client.close()
    }

    @Test func deletingProjectUpdatesShellPersistsAcrossRestartAndPreservesFilesOnDisk() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        let client = try await fixture.client()
        let instance = try await replayInstance(client)
        let repo = try await fixture.repository()

        let added: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = added.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instance }
        })

        let stream = client.subscribe(.shellSubscribe)
        let apply: @Sendable (inout ShellModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPShellUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let initial = try await follow(stream.items, into: ShellModel(), apply: apply, until: {
            $0.hasSnapshot && $0.projects[added.projectID] != nil && $0.threads[created.threadID] != nil
        })
        #expect(initial.setup.hasProject_p)

        let _: VPEmpty = try await client.call(.projectDelete, VPProjectDeleteRequest.with { $0.projectID = added.projectID })
        let afterDelete = try await follow(stream.items, into: initial, apply: apply, until: {
            $0.projects[added.projectID] == nil && $0.threads[created.threadID] == nil
        })
        #expect(!afterDelete.setup.hasProject_p)

        let listAfter: VPProjectListResponse = try await client.call(.projectList)
        #expect(listAfter.projects.isEmpty)
        #expect(FileManager.default.fileExists(atPath: repo))

        client.close()
        await host.shutdown()

        let restarted = try await fixture.start()
        defer { Task { await restarted.shutdown() } }
        let fresh = try await fixture.client()
        defer { fresh.close() }
        let listRestarted: VPProjectListResponse = try await fresh.call(.projectList)
        #expect(listRestarted.projects.isEmpty)
        #expect(FileManager.default.fileExists(atPath: repo))
    }

    @Test func renamingProjectUpdatesShellPersistsAcrossRestartAndPreservesFolderOnDisk() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        let client = try await fixture.client()
        let repo = try await fixture.repository()

        let added: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let stream = client.subscribe(.shellSubscribe)
        let apply: @Sendable (inout ShellModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPShellUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let initial = try await follow(stream.items, into: ShellModel(), apply: apply, until: {
            $0.hasSnapshot && $0.projects[added.projectID] != nil
        })
        let initialRootPath = try #require(initial.projects[added.projectID]?.rootPath)

        let updated: VPProjectUpdateResponse = try await client.call(.projectUpdate, VPProjectUpdateRequest.with {
            $0.projectID = added.projectID
            $0.name = "Renamed Repo"
        })
        #expect(updated.project.id == added.projectID)
        #expect(updated.project.name == "Renamed Repo")
        #expect(updated.project.rootPath == initialRootPath)

        let afterRename = try await follow(stream.items, into: initial, apply: apply, until: {
            $0.projects[added.projectID]?.name == "Renamed Repo"
        })
        #expect(afterRename.projects[added.projectID]?.rootPath == initialRootPath)

        let listAfter: VPProjectListResponse = try await client.call(.projectList)
        #expect(listAfter.projects.first(where: { $0.id == added.projectID })?.name == "Renamed Repo")
        #expect(FileManager.default.fileExists(atPath: repo))

        client.close()
        await host.shutdown()

        let restarted = try await fixture.start()
        defer { Task { await restarted.shutdown() } }
        let fresh = try await fixture.client()
        defer { fresh.close() }
        let listRestarted: VPProjectListResponse = try await fresh.call(.projectList)
        #expect(listRestarted.projects.first(where: { $0.id == added.projectID })?.name == "Renamed Repo")
        #expect(listRestarted.projects.first(where: { $0.id == added.projectID })?.rootPath == initialRootPath)
        #expect(FileManager.default.fileExists(atPath: repo))
    }

    @Test func switchingToFullAccessResolvesOpenApprovalAndStopsPrompts() async throws {
        let fixture = Fixture()
        let script = ReplayScript(turns: [[
            .command(id: "c1", command: "echo one", approval: true, exitCode: 0, output: "one\n"),
            .command(id: "c2", command: "echo two", approval: true, exitCode: 0, output: "two\n"),
            .message(id: "m", text: "All commands finished"),
        ]])
        let host = try await fixture.start(script: script)
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let instance = try await replayInstance(client)
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instance }
            $0.runtimeMode = .supervised
            $0.initialMessage = .with { $0.text = "Run both commands" }
        })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let waiting = try await follow(stream.items, into: ThreadModel(), apply: apply, until: {
            $0.thread?.status == .waitingApproval && $0.openRequests.count == 1
        })
        #expect(waiting.openRequests.first?.command == "echo one")

        // Switch runtime mode to .fullAccess without manually clicking Approve:
        // the open approval settles immediately and c2 runs with zero prompt!
        let _: VPEmpty = try await client.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = created.threadID
            $0.runtimeMode = .fullAccess
        })
        let resumed = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID }, resume: waiting.cursor)
        let finished = try await follow(resumed.items, into: waiting, apply: apply, until: {
            $0.thread?.status == .idle && $0.turns.values.allSatisfy { $0.status == .completed }
        })
        let commands = finished.timeline.filter { $0.kind == .command }
        #expect(commands.count == 2)
        #expect(commands.allSatisfy { $0.status == .completed })
        #expect(finished.openRequests.isEmpty)
        client.close()
    }

    @Test func interruptingTurnWhileStartingSettlesWithoutLaunchingTurn() async throws {
        let fixture = Fixture()
        let script = ReplayScript(turns: [[
            .command(id: "c1", command: "echo never-run", approval: true, exitCode: 0, output: "bad\n"),
            .message(id: "m", text: "Should not run"),
        ]])
        let host = try await fixture.start(script: script, pace: .milliseconds(10))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let instance = try await replayInstance(client)
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .worktree
            $0.selection = .with { $0.instanceID = instance }
            $0.runtimeMode = .supervised
            $0.initialMessage = .with { $0.text = "Cancel before launch" }
        })
        // Immediately interrupt while worktree/before-checkpoint/openLiveSession is running in .starting.
        let _: VPEmpty = try await client.call(.turnInterrupt, VPTurnInterruptRequest.with { $0.threadID = created.threadID })

        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let settled = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[created.turnID]?.status == .interrupted && $0.thread?.status == .idle })
        #expect(settled.turns[created.turnID]?.status == .interrupted)
        #expect(settled.openRequests.isEmpty)
        client.close()
    }
}
