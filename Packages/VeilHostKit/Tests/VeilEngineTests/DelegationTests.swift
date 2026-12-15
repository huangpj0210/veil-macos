import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct DelegationTests {
    private func start(_ h: inout Harness, git: Bool = false) throws -> (ThreadID, TurnID) {
        let project = try h.addProject(git: git)
        var spec = NewThread(projectID: project, workMode: .orchestrated, workspaceMode: .main,
                             selection: .init(instance: h.codex), initialMessage: .init(text: "Lead"))
        spec.orchestrationPrompt = "Use roles"
        guard case let .thread(id, turn?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        try h.agent(id, turn, .sessionReady(nativeSessionID: "lead"), .turnStarted(nativeTurnID: "t1"))
        return (id, turn)
    }

    private func child(_ h: inout Harness, _ parent: ThreadID, _ source: TurnID, isolated: Bool = false,
                       readOnly: Bool = false, maxDepth: Int = 2, fanout: Int = 4, limit: Int = 600,
                       mode: RuntimeMode = .supervised) throws -> (ThreadID, TurnID) {
        let role = RoleAssignment(id: "code", selection: .init(instance: h.codex), ceiling: mode, readOnly: readOnly,
                                  isolated: isolated, instructions: "Test", concurrent: 1, fallback: true)
        var spec = NewThread(projectID: h.thread(parent).projectID, title: "Worker", workspaceMode: isolated ? .worktree : .main,
                             selection: role.selection, runtimeMode: mode, initialMessage: .init(text: "Do it"))
        spec.delegation = Delegation(parent: parent, source: source, role: role, maxSeconds: limit, maxTokens: 500)
        guard case let .thread(id, turn?) = try h.run(.delegate(spec, maxDepth: maxDepth, maxFanout: fanout), origin: .agent(parent)).result
        else { throw CancellationError() }
        return (id, turn)
    }

    @Test func permissionsApprovalsSlotsAndSingleReturn() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        #expect(throws: DomainError.self) { try child(&h, parent, lead, mode: .fullAccess) }
        let (id, first) = try child(&h, parent, lead)
        let (next, second) = try child(&h, parent, lead)
        #expect(h.thread(id).workspace == h.thread(parent).workspace)
        #expect(h.turn(first).status == .starting)
        #expect(h.turn(second).status == .queued)
        #expect(throws: DomainError.self) { try child(&h, parent, lead, fanout: 2) }
        #expect(throws: DomainError.self) { try child(&h, id, first, maxDepth: 1) }
        #expect(throws: DomainError.self) {
            try h.run(.setSelection(threadID: id, selection: nil, runtimeMode: .fullAccess, workMode: nil))
        }
        try h.agent(id, first, .turnStarted(nativeTurnID: nil),
                    .requestOpened(AgentRequest(nativeID: "test", kind: .commandApproval, command: "make")))
        let approval = try #require(h.state.requests.values.first)
        #expect(approval.presentThreadID == parent)
        #expect(approval.threadID == id)
        #expect(approval.sourceLabel == "Worker")
        try h.run(.respondToRequest(requestID: approval.id, decision: .init(kind: .accept)))
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(id).delegation?.returned == true)
        #expect(h.thread(next).activeTurnID == second)
        let returned = try #require(h.thread(parent).queuedTurnIDs.first)
        #expect(h.turn(returned).pendingInput.first?.threadRefs == [id])
        #expect(h.state.items[h.turn(returned).inputItemIDs[0]]?.notice?.code == "role.returned")
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(parent).queuedTurnIDs == [returned])
        try h.agent(parent, lead, .turnCompleted(.completed))
        #expect(h.thread(parent).activeTurnID == returned)
    }

    @Test func oneOffRoleCapsGuardrailAndMCPApprovalsAndDeclineFeedback() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let role = RoleAssignment(id: "verify", selection: .init(instance: h.kiro), ceiling: .supervised, readOnly: false,
                                  isolated: false, instructions: "Review", concurrent: 1, fallback: false)
        var message = MessageInput(text: "Review")
        message.role = role
        let spec = NewThread(projectID: project, workspaceMode: .main, selection: .init(instance: h.codex),
                             runtimeMode: .fullAccess, initialMessage: message)
        guard case let .thread(id, turn?) = try h.run(.createThread(spec)).result else { throw CancellationError() }
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil),
                    .requestOpened(.init(nativeID: "shell", kind: .commandApproval, command: "make", autoApproveAfterGuardrails: true)),
                    .requestOpened(.init(nativeID: "tool", kind: .mcpElicitation, builtinVeilMCP: true)))
        let pending = h.state.openRequests(presentedIn: id)
        #expect(pending.count == 2)
        let shell = try #require(pending.first { $0.nativeID == "shell" })
        try h.run(.respondToRequest(requestID: shell.id, decision: .init(kind: .decline, feedback: "Skip")))
        let followUp = try #require(h.thread(id).queuedTurnIDs.first)
        #expect(h.turn(followUp).isRouted)
        #expect(h.turn(followUp).role == role)
    }

    @Test func stoppedGrandchildReleasesCompletedWorkerOnce() throws {
        var h = Harness()
        let (root, lead) = try start(&h)
        let (worker, first) = try child(&h, root, lead)
        try h.agent(worker, first, .turnStarted(nativeTurnID: nil))
        let (leaf, second) = try child(&h, worker, first)
        try h.agent(root, lead, .turnCompleted(.completed))
        try h.agent(worker, first, .turnCompleted(.completed))
        #expect(h.thread(worker).delegation?.returned == false)
        try h.agent(leaf, second, .turnStarted(nativeTurnID: nil))
        try h.run(.interruptTurn(threadID: leaf))
        try h.agent(leaf, second, .turnCompleted(.interrupted))
        #expect(h.thread(leaf).delegation?.cancelled == true)
        #expect(h.thread(worker).delegation?.returned == true)
        #expect(h.thread(root).activeTurnID != nil)
        #expect(h.state.items.values.filter { $0.notice?.code == "role.returned" }.count == 1)
    }

    @Test func stopInvalidatesAlreadyQueuedAutomaticReturn() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        let (id, turn) = try child(&h, parent, lead)
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil), .turnCompleted(.completed))
        let pending = try #require(h.thread(parent).queuedTurnIDs.first)
        try h.run(.interruptTurn(threadID: parent))
        try h.agent(parent, lead, .turnCompleted(.interrupted))
        #expect(h.thread(parent).activeTurnID == nil)
        #expect(h.turn(pending).status == .interrupted)
    }

    @Test func cascadeCancelsQueuedJobsAndLateCallbacks() throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        let (id, first) = try child(&h, parent, lead)
        let (queued, second) = try child(&h, parent, lead)
        try h.agent(id, first, .turnStarted(nativeTurnID: nil))
        _ = h.takeOutbox()
        try h.run(.interruptTurn(threadID: parent))
        #expect(h.turn(second).status == .interrupted)
        #expect(h.thread(queued).delegation?.cancelled == true)
        #expect(h.takeOutbox().filter { if case .interruptTurn = $0 { true } else { false } }.count == 2)
        #expect(throws: DomainError.self) { try child(&h, parent, lead) }
        try h.agent(id, first, .turnCompleted(.completed))
        #expect(h.thread(parent).queuedTurnIDs.isEmpty)
    }

    @Test func isolationWaitsForWorkspaceAndRejectsUncertifiedReadOnly() throws {
        var h = Harness()
        let (parent, lead) = try start(&h, git: true)
        #expect(throws: DomainError.self) { try child(&h, parent, lead, readOnly: true) }
        _ = h.takeOutbox()
        let (id, queued) = try child(&h, parent, lead, isolated: true)
        guard case let .prepareWorkspace(prep)? = h.takeOutbox().first else { throw CancellationError() }
        #expect(prep.parentPath == h.thread(parent).workspace.path)
        #expect(h.turn(queued).status == .queued)
        try h.run(.workspacePrepared(threadID: id, result: .failure(.init(VPErrorCode.workspaceWorktreeFailed))), origin: .system)
        #expect(h.thread(id).delegation?.returned == true)
        #expect(h.thread(parent).queuedTurnIDs.count == 1)
    }

    @Test func readOnlyRoleDeclinesNativeEscalation() throws {
        var h = Harness()
        h.state.instances[h.codex]?.capabilities.supervisedReadOnly = true
        let (parent, lead) = try start(&h)
        let (id, turn) = try child(&h, parent, lead, readOnly: true)
        try h.agent(id, turn, .turnStarted(nativeTurnID: nil),
                    .requestOpened(AgentRequest(nativeID: "p", kind: .permissionApproval)))
        let request = try #require(h.state.requests.values.first)
        #expect(request.resolution?.decision.kind == .decline)
    }

    @Test(arguments: [true, false])
    func budgetWaitsForInterruptAndHumanDecision(tokens: Bool) throws {
        var h = Harness()
        let (parent, lead) = try start(&h)
        let (id, first) = try child(&h, parent, lead, limit: 10)
        try h.agent(id, first, .turnStarted(nativeTurnID: nil))
        if tokens {
            try h.agent(id, first, .usageUpdated(Usage(inputTokens: 301, outputTokens: 200)))
        } else {
            h.clock.addTimeInterval(15)
            #expect(h.state.delegationDue(at: h.clock))
            try h.run(.checkDelegationBudgets, origin: .system)
        }
        #expect(h.state.requests.isEmpty)
        try h.agent(id, first, .turnCompleted(.interrupted))
        let gate = try #require(h.state.requests.values.first)
        #expect(gate.presentThreadID == parent)
        #expect(gate.reason == (tokens ? "role.tokens" : "role.timeout"))
        #expect(h.thread(parent).queuedTurnIDs.isEmpty)
        try h.run(.recoverAfterRestart, origin: .system)
        #expect(h.state.requests[gate.id]?.status == .open)
        #expect(h.thread(id).delegation?.limitRequest == gate.id)
        let current = try #require(h.thread(id).delegation?.limitRequest)
        #expect(h.state.requests.values.filter { $0.status == .open }.map(\.id) == [current])
        try h.run(.respondToRequest(requestID: current, decision: .init(kind: tokens ? .accept : .decline)))
        #expect((h.thread(id).activeTurnID != nil) == tokens)
        #expect(h.thread(id).delegation?.cancelled == !tokens)
        #expect(h.thread(id).delegation?.limitRequest == nil)
    }
}
