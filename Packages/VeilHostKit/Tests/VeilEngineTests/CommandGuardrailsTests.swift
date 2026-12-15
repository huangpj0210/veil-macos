import Foundation
import Testing
import VeilProtocol
@testable import VeilEngine

@Suite struct CommandGuardrailsEvaluationTests {
    @Test func builtInRulesBlockDangerousCommandsAndAllowSafeOnes() {
        let rules = CommandGuardrails.effectiveRules(global: nil, project: nil)

        // Root / home recursive deletions blocked.
        for cmd in [
            "rm -rf /",
            "rm -fr ~",
            "rm -rf ~/",
            "zsh -lc 'rm -rf $HOME'",
            "env FOO=1 bash -c 'rm -rf /'",
            "rm -rf /tmp/x /",
            "rm -rf build /",
            "rm -rf build dist ~",
            "rm -rf '/tmp/safe' '/'",
            "rm -rf ''/",
            "rm -rf /'/'",
            "rm -rf ''\"\"/",
            "rm -rf //",
            "rm -rf ///",
            "r\\\nm -rf /",
            "rm -rf \\\n/",
            "rm -rf $'\\x2f'",
            "rm -rf $'\\057'",
            "rm -rf $'\\u002f'",
            "rm -rf $\"/\"",
            "rm -rf {/tmp/x,/}",
            "rm -rf {a,/}",
            "rm -{r..r}f /",
            "T=/; rm -rf $T",
            "rm -rf ${T:-/}",
            "rm -rf `echo /`",
            "rm -rf $T$U",
            "rm -rf a$T",
        ] {
            let hit = CommandGuardrails.evaluate(command: cmd, cwd: "/Users/me/src/app", workspaceMode: .worktree, rules: rules)
            #expect(hit?.ruleID == "protect-root-delete", Comment(rawValue: cmd))
        }

        // Subdirectory deletes are allowed.
        for cmd in [
            "rm -rf /tmp/build",
            "rm -rf ~/project/dist",
            "rm -rf ./DerivedData",
            "rm -rf /tmp/a /tmp/b",
            "rm -rf build dist",
            "echo {a,b}",
            "echo '{/tmp/x,/}'",
            "cp source/{a,b}.swift target/",
            "ls dir{1..3}",
        ] {
            #expect(CommandGuardrails.evaluate(command: cmd, cwd: "/Users/me/src/app", workspaceMode: .worktree, rules: rules) == nil, Comment(rawValue: cmd))
        }

        // Plain force push blocked; --force-with-lease allowed.
        for cmd in ["git push --force origin main", "git push -f", "git push origin main --force"] {
            let hit = CommandGuardrails.evaluate(command: cmd, cwd: "/Users/me/src/app", workspaceMode: .worktree, rules: rules)
            #expect(hit?.ruleID == "protect-force-push", Comment(rawValue: cmd))
        }
        for cmd in ["git push --force-with-lease origin main", "git push origin main"] {
            #expect(CommandGuardrails.evaluate(command: cmd, cwd: "/Users/me/src/app", workspaceMode: .worktree, rules: rules) == nil, Comment(rawValue: cmd))
        }

        // Destructive reset/clean blocked on shared main checkout, allowed on worktree.
        for cmd in ["git reset --hard", "git reset --hard HEAD~1", "git clean -fd", "git clean -f"] {
            let mainHit = CommandGuardrails.evaluate(command: cmd, cwd: "/Users/me/src/app", workspaceMode: .main, rules: rules)
            #expect(mainHit?.ruleID == "protect-main-destructive-git", Comment(rawValue: cmd))
            let wtHit = CommandGuardrails.evaluate(command: cmd, cwd: "/Users/me/.veil/worktrees/x", workspaceMode: .worktree, rules: rules)
            #expect(wtHit == nil, Comment(rawValue: cmd))
        }
        #expect(CommandGuardrails.evaluate(command: "git reset --soft HEAD~1", cwd: "/Users/me/src/app", workspaceMode: .main, rules: rules) == nil)
        #expect(CommandGuardrails.evaluate(command: "git clean -n", cwd: "/Users/me/src/app", workspaceMode: .main, rules: rules) == nil)
    }

    @Test func layeringOverridesCwdAndValidation() {
        let global = GuardrailPolicy(useDefaults: true, rules: [
            GuardrailRule(id: "protect-force-push", match: "unused", guidance: "custom"),
            GuardrailRule(id: "no-prod-deploy", match: #"\bdeploy\b"#, cwd: #"/prod(/|$)"#, guidance: "Deploying from prod dir is blocked."),
        ])
        let project = GuardrailPolicy(useDefaults: false, rules: [
            GuardrailRule(id: "protect-force-push", enabled: false, match: "unused", guidance: "disabled"),
            GuardrailRule(id: "protect-root-delete", match: #"rm\s+-rf\s+/"#, guidance: "Custom root delete guidance."),
            GuardrailRule(id: "project-extra", match: #"\bextra-unsafe\b"#, guidance: "Extra project guardrail."),
        ])

        let rules = CommandGuardrails.effectiveRules(global: global, project: project)
        #expect(rules.first { $0.id == "protect-force-push" }?.guidance == "custom")
        #expect(rules.first { $0.id == "protect-root-delete" }?.guidance == CommandGuardrails.builtInRules[0].guidance)
        #expect(rules.contains { $0.id == "project-extra" })
        #expect(CommandGuardrails.evaluate(command: "deploy now", cwd: "/Users/me/src/dev", workspaceMode: .main, rules: rules) == nil)
        #expect(CommandGuardrails.evaluate(command: "deploy now", cwd: "/Users/me/src/prod/app", workspaceMode: .main, rules: rules)?.ruleID == "no-prod-deploy")

        let noDefaults = CommandGuardrails.effectiveRules(global: GuardrailPolicy(useDefaults: false, rules: []), project: nil)
        #expect(noDefaults.isEmpty)

        let invalid = GuardrailPolicy(useDefaults: true, rules: [
            GuardrailRule(id: "", match: "ok", guidance: "msg"),
            GuardrailRule(id: "bad-regex", match: "[unclosed", guidance: "msg"),
            GuardrailRule(id: "empty-guidance", match: "ok", guidance: "   "),
            GuardrailRule(id: "good", match: "ok", guidance: "msg"),
        ])
        #expect(CommandGuardrails.validate(invalid) == ["", "bad-regex", "empty-guidance"])
    }
}

@Suite struct CommandGuardrailsEnforcementTests {
    @Test func guardrailDeclinesWithGuidanceAndEmitsNotice() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .sessionReady(nativeSessionID: "n1"), .turnStarted(nativeTurnID: "t1"))

        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "git push --force origin main")))
        let request = try #require(h.state.requests.values.first)
        #expect(request.status == .resolved)
        #expect(request.resolution?.decision.kind == .decline)
        #expect(request.resolution?.decision.feedback?.contains("--force-with-lease") == true)
        #expect(h.turn(turnID).status == .running)
        #expect(h.thread(thread).pendingRequestCount == 0)

        let notice = try #require(h.state.items.values.first { $0.notice?.code == "guardrail.blocked" })
        #expect(notice.notice?.args["rule"] == "protect-force-push")
        #expect(notice.notice?.args["command"] == "git push --force origin main")

        guard case let .deliverDecision(_, _, nativeID, _, decision) = h.takeOutbox().first else {
            Issue.record("expected deliverDecision")
            return
        }
        #expect(nativeID == "r1")
        #expect(decision.kind == .decline)
    }

    @Test func archivingWorktreeThreadEnqueuesRecoveryAndRecordsNotice() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project, mode: .worktree)
        let turnID = try #require(turn)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first else { Issue.record("expected prepare"); return }
        try h.run(.workspacePrepared(threadID: thread, result: .success(PreparedWorkspace(path: prep.path!, branch: prep.branch, isGit: true, baseCheckpoint: nil))),
                  origin: .system)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .turnStarted(nativeTurnID: "t1"))
        try h.agent(thread, turnID, .turnCompleted(.completed))
        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .after, ref: "r_after", stats: nil, branch: prep.branch, head: "abc123"),
                  origin: .system)
        _ = h.takeOutbox()

        try h.run(.setLifecycle(threadID: thread, lifecycle: .archived, pinned: nil))
        let effects = h.takeOutbox()
        guard case let .preserveWorktreeRecovery(recovery) = effects.first else {
            Issue.record("expected preserveWorktreeRecovery, got \(effects.map(\.name))")
            return
        }
        #expect(recovery.threadID == thread)
        #expect(recovery.workspacePath == prep.path)
        #expect(recovery.ref.hasPrefix("refs/veil/recovery/\(thread.rawValue)/"))

        try h.run(.worktreeRecoveryPreserved(threadID: thread, ref: recovery.ref), origin: .system)
        let notice = try #require(h.state.items.values.first { $0.notice?.code == "workspace.recovery_saved" })
        #expect(notice.notice?.args["ref"] == recovery.ref)
    }

    @Test func checkpointBeforeStoresHeadAndAfterCarriesProvenanceContext() throws {
        var h = Harness()
        let project = try h.addProject()
        let (thread, turn) = try h.createThread(project: project)
        let turnID = try #require(turn)
        _ = h.takeOutbox()

        try h.run(.checkpointCaptured(threadID: thread, turnID: turnID, phase: .before, ref: "r_before", stats: nil, branch: "main", head: "deadbeef"),
                  origin: .system)
        #expect(h.turn(turnID).headBefore == "deadbeef")

        try h.agent(thread, turnID, .sessionReady(nativeSessionID: "n1"), .turnStarted(nativeTurnID: "t1"))
        try h.agent(thread, turnID, .turnCompleted(.completed))
        let effects = h.takeOutbox()
        guard case let .captureCheckpoint(after) = effects.last else {
            Issue.record("expected captureCheckpoint(.after)")
            return
        }
        #expect(after.phase == .after)
        #expect(after.headBefore == "deadbeef")
        #expect(after.driver == "codex")
        #expect(after.model == "gpt-5")
        #expect(after.promptItemID == h.turn(turnID).inputItemIDs.first)
    }

    @Test func compoundCommandCannotBypassUnlessWithSafeSegment() {
        let rules = CommandGuardrails.effectiveRules(global: nil, project: nil)
        let compoundPush = "git push --force-with-lease origin main && git push --force origin main"
        let hitPush = CommandGuardrails.evaluate(command: compoundPush, cwd: "/Users/me/src/app", workspaceMode: .worktree, rules: rules)
        #expect(hitPush?.ruleID == "protect-force-push")

        let compoundDelete = "rm -rf /tmp/safe ; rm -rf /"
        let hitDelete = CommandGuardrails.evaluate(command: compoundDelete, cwd: "/Users/me/src/app", workspaceMode: .worktree, rules: rules)
        #expect(hitDelete?.ruleID == "protect-root-delete")
    }

    @Test func fullAccessModeEnforcesGuardrailsBeforeAutoApproving() throws {
        var h = Harness()
        let project = try h.addProject()
        let decision = try h.run(.createThread(NewThread(
            projectID: project,
            workspaceMode: .main,
            selection: ModelSelection(instance: h.codex),
            runtimeMode: .fullAccess,
            initialMessage: MessageInput(text: "Run command")
        )))
        guard case let .thread(thread, turn) = decision.result else {
            Issue.record("expected thread")
            return
        }
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .sessionReady(nativeSessionID: "n1"), .turnStarted(nativeTurnID: "t1"))

        // Dangerous command must be blocked by guardrails even in .fullAccess.
        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "git push --force origin main", autoApproveAfterGuardrails: true)))
        let blocked = try #require(h.state.requests.values.first { $0.nativeID == "r1" })
        #expect(blocked.status == .resolved)
        #expect(blocked.resolution?.decision.kind == .decline)
        #expect(h.state.items.values.contains { $0.notice?.code == "guardrail.blocked" })

        // Safe command in .fullAccess still auto-approves without leaving an open request.
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .requestOpened(AgentRequest(nativeID: "r2", kind: .commandApproval, command: "echo safe", autoApproveAfterGuardrails: true)))
        let allowed = try #require(h.state.requests.values.first { $0.nativeID == "r2" })
        #expect(allowed.status == .resolved)
        #expect(allowed.resolution?.decision.kind == .accept)
        #expect(h.thread(thread).pendingRequestCount == 0)
    }

    @Test func fullAccessAutoApprovesToolsAndRespectsEffectiveMode() throws {
        var h = Harness()
        let project = try h.addProject()
        let created = try h.run(.createThread(NewThread(
            projectID: project,
            workspaceMode: .main,
            selection: ModelSelection(instance: h.codex),
            runtimeMode: .fullAccess,
            initialMessage: MessageInput(text: "Run tools")
        )))
        guard case let .thread(thread, turn) = created.result else {
            Issue.record("expected thread")
            return
        }
        let turnID = try #require(turn)
        _ = h.takeOutbox()
        try h.agent(thread, turnID, .sessionReady(nativeSessionID: "n1"), .turnStarted(nativeTurnID: "t1"))

        try h.agent(thread, turnID,
                    .requestOpened(AgentRequest(nativeID: "file-1", kind: .fileChangeApproval, paths: ["a.swift"], autoApproveAfterGuardrails: true)),
                    .requestOpened(AgentRequest(nativeID: "perm-1", kind: .permissionApproval, reason: "MCP tool", autoApproveAfterGuardrails: true)),
                    .requestOpened(AgentRequest(nativeID: "mcp-1", kind: .mcpElicitation, reason: "Confirm MCP", autoApproveAfterGuardrails: true)),
                    .requestOpened(AgentRequest(nativeID: "q-1", kind: .question, questions: [QuestionRecord(id: "q", text: "Which?")], autoApproveAfterGuardrails: false)))
        let outbox = h.takeOutbox()
        for id in ["file-1", "perm-1", "mcp-1"] {
            let req = try #require(h.state.requests.values.first { $0.nativeID == id })
            #expect(req.status == .resolved)
            #expect(req.resolution?.decision.kind == .accept)
            #expect(outbox.contains { if case let .deliverDecision(_, _, nativeRequestID, _, _) = $0 { nativeRequestID == id } else { false } })
        }
        let question = try #require(h.state.requests.values.first { $0.nativeID == "q-1" })
        #expect(question.status == .open)
        #expect(h.thread(thread).pendingRequestCount == 1)

        // An instance that only supports .supervised (effectiveMode != .fullAccess) must keep the request open.
        let supervisedOnly = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bf")
        try h.run(.upsertInstances([InstanceRecord(id: supervisedOnly, driver: "antigravity", authMode: .vendorCLI, state: .ready,
                                                   capabilities: Capabilities(permissionModes: [.supervised]), models: [])]))
        let fallbackThreadDecision = try h.run(.createThread(NewThread(
            projectID: project,
            workspaceMode: .main,
            selection: ModelSelection(instance: supervisedOnly),
            runtimeMode: .fullAccess,
            initialMessage: MessageInput(text: "Fallback check")
        )))
        guard case let .thread(fallbackThread, fallbackTurn) = fallbackThreadDecision.result else {
            Issue.record("expected fallback thread")
            return
        }
        let fallbackTurnID = try #require(fallbackTurn)
        _ = h.takeOutbox()
        try h.agent(fallbackThread, fallbackTurnID, .sessionReady(nativeSessionID: "n2"), .turnStarted(nativeTurnID: "t2"))
        try h.agent(fallbackThread, fallbackTurnID,
                    .requestOpened(AgentRequest(nativeID: "perm-2", kind: .permissionApproval, reason: "Write file", autoApproveAfterGuardrails: true)))
        let stillOpen = try #require(h.state.requests.values.first { $0.nativeID == "perm-2" })
        #expect(stillOpen.status == .open)
    }
}
