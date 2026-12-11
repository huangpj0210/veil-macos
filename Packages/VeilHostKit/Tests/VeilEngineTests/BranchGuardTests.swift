import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct BranchGuardDetectionTests {
    @Test func branchSwitchesAreDetected() {
        for command in [
            "git switch main",
            "git switch -c feature",
            "git checkout main",
            "git checkout -b feature",
            "git checkout -B feature",
            "git checkout --detach abc123",
            "git checkout -qb feature",
            "git checkout abc123",
            "git -C /tmp/repo checkout main",
            "git -c core.editor=true switch main",
            "git checkout main && echo done",
            "echo hi; git switch main",
            "zsh -lc 'git checkout main'",
            "bash -l -c 'git checkout main'",
            "env GIT_EDITOR=true git checkout main",
            "FOO=1 git switch other",
            "echo 1&&git switch other",
            "git checkout -",
        ] {
            #expect(BranchGuard.switchesBranch(command: command), Comment(rawValue: command))
        }
    }

    @Test func fileRestorationAndOtherGitWorkIsNotASwitch() {
        for command in [
            "git checkout -- file.txt",
            "git checkout -- .",
            "git checkout main -- file.txt",
            "git checkout -q -- file.txt",
            "git restore file.txt",
            "git restore --source=main file.txt",
            "git checkout",
            "git status",
            "git commit -m message",
            "git reset --hard HEAD",
            "git rebase main",
            "git branch -d feature",
            "git clone https://example.com/repo",
            "pnpm install",
            "echo git checkout main",
        ] {
            #expect(!BranchGuard.switchesBranch(command: command), Comment(rawValue: command))
        }
    }

    @Test func unparseableCommandsAreNotProofOfASwitch() {
        #expect(!BranchGuard.switchesBranch(command: "git checkout `whoami`"))
        #expect(!BranchGuard.switchesBranch(command: "git checkout $(x)"))
    }
}

@Suite struct BranchGuardEnforcementTests {
    @Test func aBranchSwitchOnTheMainCheckoutIsDeclinedByTheHost() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .sessionReady(nativeSessionID: "n1"), .turnStarted(nativeTurnID: "t1"))

        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "git checkout -b feature")))
        let request = try #require(h.state.requests.values.first)
        // Resolved on the spot: the user is never asked, the turn never blocks.
        #expect(request.status == .resolved)
        #expect(request.resolution?.decision.kind == .decline)
        #expect(request.resolution?.decision.feedback?.isEmpty == false)
        #expect(request.resolution?.deviceID == nil)
        #expect(h.turn(turnID).status == .running)
        #expect(h.thread(thread).pendingRequestCount == 0)
        guard case let .deliverDecision(_, _, nativeID, _, decision) = h.takeOutbox().first else {
            Issue.record("expected the decline to go back to the agent")
            return
        }
        #expect(nativeID == "r1")
        #expect(decision.kind == .decline)
    }

    @Test func fileRestorationOnTheMainCheckoutStillReachesTheUser() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))

        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r2", kind: .commandApproval, command: "git checkout -- README.md")))
        let request = try #require(h.state.requests.values.first)
        #expect(request.status == .open)
        #expect(h.turn(turnID).status == .waitingRequest)
    }

    @Test func worktreeThreadsMaySwitchBranches() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project, mode: .worktree)
        let turnID = try #require(turn)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first else { Issue.record("expected prepare"); return }
        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: prep.path!, branch: prep.branch, isGit: true,
                                                                                        baseCheckpoint: nil))), origin: .system)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))
        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r3", kind: .commandApproval, command: "git checkout -b feature")))
        #expect(h.state.requests.values.first?.status == .open)
    }

    @Test func sessionsOnTheMainCheckoutHearTheBranchRule() throws {
        var h = Harness()
        let project = try h.addProject()
        let (_, turn) = try h.createThread(project: project)
        _ = try #require(turn)
        guard case let .startTurn(start) = h.takeOutbox().last else { Issue.record("expected startTurn"); return }
        #expect(start.systemInstructions?.contains("shared main checkout") == true)
    }

    @Test func worktreeSessionsCarryNoBranchRule() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, _) = try h.createThread(project: project, mode: .worktree)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first else { Issue.record("expected prepare"); return }
        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: prep.path!, branch: prep.branch, isGit: true,
                                                                                        baseCheckpoint: nil))), origin: .system)
        guard case let .startTurn(start) = h.takeOutbox().last else { Issue.record("expected startTurn"); return }
        #expect(start.systemInstructions == nil)
    }

    @Test func branchDriftIsReportedAndTracked() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))
        try h.agent(thread, turnID, .turnCompleted(.completed))
        _ = h.takeOutbox()

        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .after, ref: "r1", stats: nil, branch: "feature"),
                  origin: .system)
        #expect(h.thread(thread).workspace == .ready(path: "/Users/me/src/app", branch: "feature", isGit: true))
        let notice = try #require(h.state.items.values.first { $0.notice?.code == "workspace.branch_changed" })
        #expect(notice.notice?.args == ["from": "main", "to": "feature"])

        // Once recorded, the same branch is the new normal: no repeated notice.
        let count = h.state.items.values.count
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .before, ref: "r2", stats: nil, branch: "feature"),
                  origin: .system)
        #expect(h.state.items.values.count == count)
    }

    @Test func theSameBranchIsNotDrift() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .before, ref: "r1", stats: nil, branch: "main"),
                  origin: .system)
        #expect(h.state.items.values.allSatisfy { $0.notice?.code != "workspace.branch_changed" })
    }
}
