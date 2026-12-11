import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
import VeilWorkspace
@testable import VeilHostServices

private struct CommittingDriver: ProviderDriver {
    let kind = "committer"

    func probe(_ context: ProbeContext) async -> ProbeResult {
        ProbeResult(state: .ready, version: "1", capabilities: Capabilities(permissionModes: [.supervised, .autoAcceptEdits]),
                    models: [ModelInfo(id: "commit-model", displayName: "Commit Model", isDefault: true)])
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        CommittingSession(workspace: request.workspacePath)
    }
}

private final class CommittingSession: ProviderSession {
    let capabilities = Capabilities(permissionModes: [.supervised, .autoAcceptEdits])
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let workspace: String

    init(workspace: String) {
        self.workspace = workspace
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
        continuation.yield(SessionEvent(.sessionReady(nativeSessionID: "committer-1")))
    }

    func startTurn(_ turn: TurnStart) async throws {
        let workspace = workspace
        Task.detached { [continuation] in
            continuation.yield(SessionEvent(.turnStarted(nativeTurnID: "t-1"), nativeTurnID: "t-1"))
            let fileURL = URL(fileURLWithPath: workspace).appendingPathComponent("feature.swift")
            try? "let lineOne = 1\nlet attributedLine = 42\n".write(to: fileURL, atomically: true, encoding: .utf8)
            let git = GitClient(environment: ProcessInfo.processInfo.environment)
            _ = try? await git.run(["config", "user.email", "agent@example.com"], in: workspace)
            _ = try? await git.run(["config", "user.name", "Agent"], in: workspace)
            _ = try? await git.run(["add", "feature.swift"], in: workspace)
            _ = try? await git.run(["commit", "-q", "-m", "Add feature.swift"], in: workspace)
            continuation.yield(SessionEvent(.turnCompleted(.completed), nativeTurnID: "t-1"))
        }
    }

    func steer(_ input: TurnInput) async throws {}
    func interrupt() async throws {}
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {}
    func close() async { continuation.finish() }
}

@Suite(.serialized) struct WorkspaceSafetyAndProvenanceTests {
    @Test func projectGuardrailHotReloadsAndInterceptsMatchingApproval() async throws {
        let fixture = Fixture()
        let script = ReplayScript(turns: [[
            .command(id: "c1", command: "deploy-prod --force", approval: true, exitCode: 0, output: ""),
            .message(id: "m1", text: "Handled."),
        ]])
        let host = try await fixture.start(script: script)
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }

        let repo = try await fixture.repository()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "replay" }).id

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = instance }
        })

        // Add .veil/guardrails.json AFTER project/thread creation to verify hot reload on turn.send.
        let veilDir = "\(repo)/.veil"
        try FileManager.default.createDirectory(atPath: veilDir, withIntermediateDirectories: true)
        let policy = """
        {
          "useDefaults": true,
          "rules": [
            {
              "id": "block-deploy-prod",
              "match": "deploy-prod",
              "guidance": "Production deploys must run from CI."
            }
          ]
        }
        """
        try policy.write(toFile: "\(veilDir)/guardrails.json", atomically: true, encoding: .utf8)

        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID; $0.window = 20 })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let before = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.hasSnapshot })

        let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = created.threadID
            $0.message = .with { $0.text = "Deploy now" }
        })
        let done = try await follow(stream.items, into: before, apply: apply, until: { $0.turns[sent.turnID]?.status == .completed })

        #expect(done.requests.values.allSatisfy { $0.status != .open })
        let notice = try #require(done.items.values.first { $0.kind == .notice && $0.notice.code == "guardrail.blocked" })
        #expect(notice.notice.args["rule"] == "block-deploy-prod")
        #expect(notice.notice.args["command"] == "deploy-prod --force")
    }

    @Test func commitProvenanceAndGitWhyOverSocket() async throws {
        let fixture = Fixture()
        let host = try await fixture.start(others: [CommittingDriver()])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }

        let repo = try await fixture.repository()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let committer = try #require(providers.providers.first { $0.driver == "committer" }).id

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = committer }
            $0.initialMessage = .with { $0.text = "Implement attributedLine in feature.swift" }
        })

        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID; $0.window = 20 })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        _ = try await follow(stream.items, into: ThreadModel(), apply: apply, until: {
            $0.turns[created.turnID]?.status == .completed && $0.thread?.status != .preparing
        })
        // Poll git.why by threadID briefly while the async checkpoint settles.
        var byThread = VPGitWhyResponse()
        for _ in 0..<20 {
            byThread = try await client.call(.gitWhy, VPGitWhyRequest.with {
                $0.path = repo
                $0.threadID = created.threadID
            })
            if !byThread.attributions.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let first = try #require(byThread.attributions.first)
        #expect(first.subject == "Add feature.swift")
        #expect(first.provenance.threadID == created.threadID)
        #expect(first.provenance.driver == "committer")
        #expect(first.provenance.model == "commit-model")
        #expect(first.provenance.prompt == "Implement attributedLine in feature.swift")

        let byLine: VPGitWhyResponse = try await client.call(.gitWhy, VPGitWhyRequest.with {
            $0.path = repo
            $0.file = "feature.swift"
            $0.line = 2
        })
        let lineAttr = try #require(byLine.attributions.first)
        #expect(lineAttr.sha == first.sha)
        #expect(lineAttr.line == 2)
        #expect(lineAttr.lineText == "let attributedLine = 42")
        #expect(lineAttr.provenance.threadID == created.threadID)
    }

    @Test func worktreesListAndSafeCleanupOverSocket() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }

        let repo = try await fixture.repository()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" }).id

        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .worktree
            $0.selection = .with { $0.instanceID = replay }
        })

        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID; $0.window = 20 })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let ready = try await follow(stream.items, into: ThreadModel(), apply: apply, until: {
            !($0.thread?.workspacePath.isEmpty ?? true)
        })
        let worktreePath = try #require(ready.thread?.workspacePath)
        try "dirty edit\n".write(toFile: "\(worktreePath)/wip.txt", atomically: true, encoding: .utf8)

        let listed: VPWorkspaceWorktreesResponse = try await client.call(.workspaceWorktrees, VPWorkspaceWorktreesRequest.with {
            $0.projectID = project.projectID
        })
        let wtInfo = try #require(listed.worktrees.first { $0.threadID == created.threadID })
        #expect(!wtInfo.isMain)
        #expect(wtInfo.dirty)

        let cleaned: VPWorkspaceCleanupResponse = try await client.call(.workspaceCleanup, VPWorkspaceCleanupRequest.with {
            $0.threadID = created.threadID
            $0.deleteBranch = true
        })
        #expect(!cleaned.recoveryRef.isEmpty)
        #expect(cleaned.recoveryCommit.count == 40)
        #expect(!FileManager.default.fileExists(atPath: worktreePath))

        let afterList: VPWorkspaceWorktreesResponse = try await client.call(.workspaceWorktrees, VPWorkspaceWorktreesRequest.with {
            $0.projectID = project.projectID
        })
        #expect(afterList.recoveryRefs.contains(cleaned.recoveryRef))
        #expect(!afterList.worktrees.contains { $0.threadID == created.threadID })
    }
}
