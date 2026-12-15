import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct PipelineTests {
    private func start(_ h: inout Harness, _ template: PipelineTemplate = .planBuildReviewVerify, same: Bool = false,
                       parallel: Bool = false, command: Bool = false) throws -> ThreadID {
        let project = try h.addProject()
        let (parent, _) = try h.createThread(project: project, message: nil)
        var roles = [String: RoleAssignment]()
        for key in template.stages.compactMap(\.role) {
            let review = key == "review" && !same
            roles[key] = .init(id: key, selection: .init(instance: review ? h.kiro : h.codex, model: review ? "other" : "gpt-5"),
                               ceiling: .supervised, readOnly: false, isolated: key == "code", instructions: "",
                               concurrent: 1, fallback: false)
        }
        if parallel {
            h.state.instances[h.kiro]?.capabilities.supervisedReadOnly = true
            h.state.instances[h.codex]?.capabilities.supervisedReadOnly = true
            roles["review"]?.readOnly = true
            roles["explore"] = .init(id: "explore", selection: .init(instance: h.codex), ceiling: .supervised,
                                     readOnly: true, isolated: false, instructions: "", concurrent: 1, fallback: false)
        }
        var run = PipelineRun(template: template, task: "Improve the app", roles: roles, maxRounds: 2, maxSeconds: 1800, maxTokens: 200_000)
        if parallel { run.parallelReviewRole = "explore" }
        if command { run.verifyDigest = String(repeating: "a", count: 64) }
        guard case let .thread(root, _) = try h.run(.startPipeline(parent, run)).result else { throw CancellationError() }
        #expect(h.thread(root).pipeline?.active == nil)
        let iso = PreparedWorkspace(path: "/tmp/iso", branch: "veil/iso", isGit: true, baseCheckpoint: "base")
        try h.run(.workspacePrepared(threadID: root, result: .success(iso)), origin: .system)
        return root
    }

    private func finish(_ h: inout Harness, _ root: ThreadID, _ stage: PipelineStage, _ verdict: String?) throws {
        let run = try #require(h.thread(root).pipeline)
        #expect(run.stage == stage)
        let child = try #require(run.active)
        let turn = try #require(h.thread(child).activeTurnID)
        #expect(h.thread(child).workspace == h.thread(root).workspace)
        try h.agent(child, turn, .turnStarted(nativeTurnID: nil))
        if let verdict {
            let report = PipelineReport(verdict: verdict, summary: "Done", findings: verdict == "changes" ? ["Please add tests"] : [])
            let session = h.session(of: turn)
            let command = Command.stageReport(child, session, report)
            #expect(throws: DomainError.self) { try h.run(command, origin: .agent(root)) }
            #expect(throws: DomainError.self) { try h.run(.stageReport(child, SessionID.make(), report), origin: .agent(child)) }
            #expect(throws: DomainError.self) {
                try h.run(.stageReport(child, session, .init(verdict: "changes", summary: "")), origin: .agent(child))
            }
            try h.run(command, origin: .agent(child))
            try h.run(command, origin: .agent(child))
            #expect(h.thread(root).pipeline?.active == child)
        }
        try h.agent(child, turn, .turnCompleted(.completed))
        let stats = ChangeStats(files: 1, additions: 1, deletions: 0)
        try h.run(.checkpointCaptured(threadID: child, turnID: turn, phase: .after, ref: "sha-\(stage.rawValue)",
                                      stats: stats, turnStats: stats), origin: .system)
    }

    private func resolve(_ h: inout Harness, _ root: ThreadID, _ kind: DecisionKind) throws {
        let req = try #require(h.thread(root).pipeline?.gate)
        let choice = RequestDecision(kind: kind, feedback: kind == .decline ? "Please add tests" : nil)
        try h.run(.respondToRequest(requestID: req, decision: choice))
    }

    @Test func durableGatesAndReviewLoop() throws {
        var h = Harness()
        let root = try start(&h)
        try finish(&h, root, .plan, "complete")
        let gate = try #require(h.thread(root).pipeline?.gate)
        #expect(h.state.requests[gate]?.reason == "pipeline.plan")
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.thread(root).pipeline?.status == .waiting)
        #expect(h.thread(root).pipeline?.results.count == 1)
        #expect(h.state.requests.values.filter { $0.status == .open }.count == 1)
        try resolve(&h, root, .accept)
        try finish(&h, root, .code, "complete")
        try finish(&h, root, .review, "changes")
        #expect(h.thread(root).pipeline?.round == 2)
        try finish(&h, root, .code, "complete")
        try finish(&h, root, .review, "approve")
        try finish(&h, root, .verify, "pass")
        #expect(h.thread(root).pipeline?.stage == .delivery)
        #expect(h.thread(root).delegation?.returned == false)
        try resolve(&h, root, .accept)
        #expect(h.thread(root).pipeline?.status == .completed)
        #expect(h.thread(root).lastCheckpoint == "sha-verify")
        #expect(h.thread(root).delegation?.returned == true)
        #expect(h.thread(h.thread(root).parentThreadID!).activeTurnID == nil)
    }

    @Test func missingReportHasOneReminderAndCannotAutoAdvance() throws {
        var h = Harness()
        let root = try start(&h, .bugFix)
        let child = try #require(h.thread(root).pipeline?.active)
        try finish(&h, root, .reproduce, nil)
        #expect(h.thread(root).pipeline?.active == child)
        try finish(&h, root, .reproduce, nil)
        #expect(h.thread(root).pipeline?.status == .paused)
        try resolve(&h, root, .accept)
        try finish(&h, root, .reproduce, "not_reproduced")
        #expect(h.thread(root).pipeline?.status == .paused)
        try h.run(.interruptTurn(threadID: root))
        #expect(h.thread(root).pipeline?.status == .cancelled)
        #expect(h.state.requests.values.allSatisfy { $0.status != .open })
    }

    @Test func parallelReviewJoinsAllReadOnlyReportsAndRequiresUnanimity() throws {
        var h = Harness()
        let root = try start(&h, .crossReview, parallel: true)
        try finish(&h, root, .code, "complete")
        let peer = try #require(h.thread(root).pipeline?.parallel?.first)
        let turn = try #require(h.thread(peer).activeTurnID)
        try h.agent(peer, turn, .turnStarted(nativeTurnID: nil))
        try finish(&h, root, .review, "approve")
        #expect(h.thread(root).pipeline?.stage == .review)
        #expect(h.thread(root).pipeline?.gate == nil)
        let report = PipelineReport(verdict: "changes", summary: "Review", findings: ["Missing test"])
        try h.run(.stageReport(peer, h.session(of: turn), report), origin: .agent(peer))
        try h.agent(peer, turn, .turnCompleted(.completed))
        try h.run(.checkpointCaptured(threadID: peer, turnID: turn, phase: .after, ref: "peer", stats: nil), origin: .system)
        #expect(h.thread(root).pipeline?.stage == .code)
        #expect(h.thread(root).pipeline?.round == 2)
        #expect(h.thread(root).pipeline?.results.compactMap { $0.report?.verdict } == ["complete", "approve", "changes"])
    }

    @Test func commandIsNotReplayedAfterRestartAndIgnoresLateExit() throws {
        var h = Harness()
        let root = try start(&h, .bugFix, command: true)
        try finish(&h, root, .reproduce, "reproduced")
        try finish(&h, root, .code, "complete")
        let first = try #require(h.thread(root).pipeline?.commandAttempt)
        #expect(h.takeOutbox().contains(.verifyPipeline(root, first)))
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.thread(root).pipeline?.status == .paused)
        try resolve(&h, root, .accept)
        let next = try #require(h.thread(root).pipeline?.commandAttempt)
        #expect(first != next)
        try h.run(.pipelineVerified(root, first, 0), origin: .system)
        #expect(h.thread(root).pipeline?.commandAttempt == next)
        try h.run(.pipelineVerified(root, next, 1), origin: .system)
        #expect(h.thread(root).pipeline?.stage == .code)
        #expect(h.thread(root).pipeline?.results.last?.exitCode == 1)
    }

    @Test func crossReviewAndRevisionBound() throws {
        var h = Harness()
        #expect(throws: DomainError.self) { try start(&h, .crossReview, same: true) }
        let root = try start(&h, .crossReview)
        try finish(&h, root, .code, "complete")
        try finish(&h, root, .review, "approve")
        try resolve(&h, root, .decline)
        #expect(h.thread(root).pipeline?.feedback == "Please add tests")
        try finish(&h, root, .code, "complete")
        try finish(&h, root, .review, "changes")
        #expect(h.thread(root).pipeline?.status == .paused)
        try resolve(&h, root, .cancel)
        #expect(h.thread(root).pipeline?.status == .cancelled)
    }

    @Test func customStagesPipelineValidatesAndAdvances() throws {
        var h = Harness()
        let project = try h.addProject()
        let (parent, _) = try h.createThread(project: project, message: nil)
        let roles: [String: RoleAssignment] = [
            "plan": .init(
                id: "plan",
                selection: .init(instance: h.kiro),
                ceiling: .supervised,
                readOnly: false,
                isolated: false,
                instructions: "",
                concurrent: 1,
                fallback: false
            ),
            "code": .init(
                id: "code",
                selection: .init(instance: h.codex),
                ceiling: .supervised,
                readOnly: false,
                isolated: true,
                instructions: "",
                concurrent: 1,
                fallback: false
            ),
            "verify": .init(
                id: "verify",
                selection: .init(instance: h.kiro),
                ceiling: .supervised,
                readOnly: false,
                isolated: false,
                instructions: "",
                concurrent: 1,
                fallback: false
            ),
        ]
        var run = PipelineRun(template: .planBuildReviewVerify, task: "Security audit", roles: roles, maxRounds: 2, maxSeconds: 1800, maxTokens: 100_000)
        run.customID = "sec-audit"
        run.customStages = [.plan, .code, .verify, .delivery]
        guard case let .thread(root, _) = try h.run(.startPipeline(parent, run)).result else { throw CancellationError() }
        try h.run(.workspacePrepared(threadID: root, result: .success(PreparedWorkspace(path: "/tmp/iso", branch: "veil/iso", isGit: true, baseCheckpoint: "base"))), origin: .system)

        try finish(&h, root, .plan, "complete")
        try finish(&h, root, .code, "complete")
        try finish(&h, root, .verify, "pass")
        #expect(h.thread(root).pipeline?.stage == .delivery)
        #expect(h.thread(root).pipeline?.customID == "sec-audit")
    }
}

extension PipelineTests {
    @Test func reviewProjectDeleteGate() throws {
        var h = Harness()
        let root = try start(&h)
        try finish(&h, root, .plan, "complete")
        let project = try #require(h.thread(root).projectID)
        try h.run(.deleteProject(id: project))
        #expect(h.thread(root).lifecycle == .archived)
        #expect(h.thread(root).pipeline?.isRunning == false)
        #expect(h.thread(root).pipeline?.status == .cancelled)
        #expect(h.state.openRequests(presentedIn: root).isEmpty)
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.state.openRequests(presentedIn: root).isEmpty)
    }

    @Test func reviewProjectDeleteVerification() throws {
        var h = Harness()
        let root = try start(&h, .bugFix, command: true)
        try finish(&h, root, .reproduce, "reproduced")
        try finish(&h, root, .code, "complete")
        let attempt = try #require(h.thread(root).pipeline?.commandAttempt)
        let project = try #require(h.thread(root).projectID)
        #expect(throws: DomainError(VPErrorCode.projectInUse, ["project": project.rawValue])) {
            try h.run(.deleteProject(id: project))
        }
        #expect(h.thread(root).pipeline?.isRunning == true)

        try h.run(.setLifecycle(threadID: root, lifecycle: .archived, pinned: nil))
        try h.run(.pipelineVerified(root, attempt, 0), origin: .system)
        #expect(h.thread(root).pipeline?.isRunning == false)
        #expect(h.thread(root).pipeline?.status == .cancelled)
        #expect(h.state.openRequests(presentedIn: root).isEmpty)
    }
}
