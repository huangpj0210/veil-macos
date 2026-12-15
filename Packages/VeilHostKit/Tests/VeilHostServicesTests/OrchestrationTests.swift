import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite(.serialized) struct OrchestrationTests {
    private func configure(_ client: VPClient, worker: String) async throws -> VPOrchestratorProfile {
        let list: VPProviderListResponse = try await client.call(.providerList)
        let lead = try #require(list.providers.first { $0.driver == "replay" })
        let target = try #require(list.providers.first { $0.driver == worker })
        let profile = VPOrchestratorProfile.with {
            $0.name = "test"
            $0.primary.instanceID = lead.id
            $0.roles = [.with {
                $0.id = "verify"
                $0.selection.instanceID = target.id
                $0.selection.model = "absent"
                $0.fallbacks = [.with { $0.instanceID = target.id; $0.model = "replay" }]
                $0.ceiling = .supervised
                $0.workspace = .shared
                $0.maxConcurrent = 1
            }]
        }
        let _: VPEmpty = try await client.call(.orchestratorPut, VPOrchestratorPutRequest.with {
            $0.settings.active = profile.name
            $0.settings.presets = [profile]
            $0.settings.defaultMode = .direct
        })
        return profile
    }

    @Test(arguments: [VPRuntimeMode.supervised, .fullAccess])
    func supervisedSingleTurnRequiresApproval(parent: VPRuntimeMode) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let script = ReplayScript(turns: [[.writeFile(id: "edit", path: "probe.txt", content: "test", approval: true)]])
        let host = try await fixture.start(script: script)
        let client = try await fixture.client()
        let profile = try await configure(client, worker: "replay")
        let path = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.selection = profile.primary
            $0.projectID = project.projectID
            $0.runtimeMode = parent
            $0.roleID = "verify"
            $0.initialMessage.text = "test"
        })
        let id = try #require(ThreadID(validating: created.threadID))
        for _ in 0..<200 {
            if let turn = try host.context.store.turns(in: id).first,
               turn.status == .waitingRequest || turn.status.isTerminal { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(try host.context.store.thread(id)?.runtimeMode == (parent == .fullAccess ? .fullAccess : .supervised))
        #expect(try host.context.store.thread(id)?.pendingRequestCount == 1)
        #expect(!FileManager.default.fileExists(atPath: path + "/probe.txt"))
        client.close()
        await host.shutdown()
    }

    @Test func customReviewPipelineUsesCoordinatorWithoutCodeStage() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "m", text: "review")]]))
        let client = try await fixture.client()
        let profile = try await configure(client, worker: "replay")
        let path = try await fixture.repository()
        let directory = path + "/.veil/pipelines"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try #"{"id":"audit-pass","name":"Audit Pass","stages":["review","verify"]}"#
            .write(toFile: directory + "/audit.json", atomically: true, encoding: .utf8)
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        let source: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.selection = profile.primary
        })
        let created: VPThreadCreateResponse = try await client.call(.pipelineStart, VPPipelineStartRequest.with {
            $0.threadID = source.threadID
            $0.template = "audit-pass"
            $0.task = "audit"
            $0.roles = ["review", "verify", "code"].map { name in
                .with {
                    $0.id = name
                    $0.selection = profile.primary
                    $0.ceiling = .supervised
                    $0.workspace = name == "code" ? .worktree : .shared
                }
            }
        })
        let id = try #require(ThreadID(validating: created.threadID))
        let run = try #require(try host.context.store.thread(id)?.pipeline)
        #expect(run.roles["code"]?.isolated == true)
        #expect(run.customStages == [.review, .verify, .delivery])
        client.close()
        await host.shutdown()
    }

    @Test func realMCPRoundTripReturnsOnceAndUsesConfiguredCandidate() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let lead = ReplayScript(turns: [
            [.tool(id: "d", name: "veil_delegate_task", arguments: #"{"role":"verify","task":"check"}"#)],
            [.message(id: "summary", text: "Done")]
        ])
        let worker = ReplayDriver(script: ReplayScript(turns: [[.message(id: "check", text: "verified")]]),
                                  pace: .milliseconds(2), kind: "worker")
        let host = try await fixture.start(script: lead, others: [worker])
        let client = try await fixture.client()
        let profile = try await configure(client, worker: "worker")
        let config: VPOrchestratorState = try await client.call(.orchestratorGet, VPOrchestratorScope())
        #expect(config.effective == profile)
        #expect(config.issues["verify"] == "fallback")
        let create: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workMode = .orchestrated
            $0.selection = profile.primary
            $0.initialMessage.text = "start"
        })
        let id = try #require(ThreadID(validating: create.threadID))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while clock.now < deadline {
            let turns = try host.context.store.turns(in: id)
            if turns.count >= 2, turns.last?.status.isTerminal == true { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let result: VPDelegationList = try await client.call(.delegationList, VPDelegationListRequest.with { $0.threadID = create.threadID })
        let turns = try host.context.store.turns(in: id)
        #expect(turns.map(\.status) == [.completed, .completed])
        #expect(result.children.count == 1)
        #expect(result.children.first?.driver == "worker")
        #expect(result.children.first?.runtimeMode == .supervised)
        #expect(result.children.first?.roleID == "verify")
        #expect(result.children.first?.usedFallback == true)
        #expect(result.threadUsage["verify"]?.inputTokens == 1200)
        #expect(result.projectUsage.isEmpty)
        client.close()
        await host.shutdown()
    }

    @Test func pipelineProjectCommandRunsOnlyInIsolatedCheckout() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let lead = ReplayScript(turns: [[
            .writeFile(id: "w", path: "revision.txt", content: "ok", approval: false),
            .tool(id: "r", name: "veil_stage_report", arguments: #"{"verdict":"complete","summary":"Fixed"}"#)
        ]])
        let reproduce = ReplayScript(turns: [[
            .tool(id: "a", name: "veil_stage_report", arguments: #"{"verdict":"reproduced","summary":"Confirmed"}"#)
        ]])
        let host = try await fixture.start(script: lead, others: [ReplayDriver(script: reproduce, kind: "worker")])
        let client = try await fixture.client()
        let profile = try await configure(client, worker: "worker")
        let path = try await fixture.repository()
        try FileManager.default.createDirectory(atPath: path + "/.veil", withIntermediateDirectories: true)
        try #"{"verify":"test -f revision.txt && printf tested > output.tmp"}"#
            .write(toFile: path + "/.veil/project.json", atomically: true, encoding: .utf8)
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        let automation: VPProjectAutomation = try await client.call(.projectAutomation, VPProjectAutomationRequest.with {
            $0.projectID = project.projectID
        })
        let source: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.selection = profile.primary
        })
        var request = VPPipelineStartRequest.with {
            $0.threadID = source.threadID
            $0.template = "bug-fix"
            $0.task = "Fix and verify"
            $0.roles = [.with {
                $0.id = "code"
                $0.selection = profile.primary
                $0.workspace = .worktree
                $0.ceiling = .supervised
            }]
            $0.verifyDigest = "outdated"
        }
        await #expect(throws: VPRemoteError.self) {
            let _: VPThreadCreateResponse = try await client.call(.pipelineStart, request)
        }
        request.verifyDigest = try #require(automation.actions.first?.digest)
        let created: VPThreadCreateResponse = try await client.call(.pipelineStart, request)
        let id = try #require(ThreadID(validating: created.threadID))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while clock.now < deadline {
            if try host.context.store.thread(id)?.pipeline?.status != .running { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let run: VPPipelineState = try await client.call(.pipelineRead, VPPipelineReadRequest.with { $0.threadID = created.threadID })
        #expect(run.status == "waiting")
        #expect(run.results.map(\.verdict) == ["reproduced", "complete", "pass"])
        #expect(run.results.last?.hasExitCode == true)
        #expect(run.results.last?.terminalID.isEmpty == false)
        let worktree = try #require(try host.context.store.thread(id)?.workspace.path)
        #expect(try String(contentsOfFile: worktree + "/output.tmp", encoding: .utf8) == "tested")
        #expect(!FileManager.default.fileExists(atPath: path + "/output.tmp"))
        let diff: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with {
            $0.threadID = created.threadID
            $0.source = .thread
        })
        #expect(diff.files.map(\.path) == ["revision.txt"])
        client.close()
        await host.shutdown()
    }

    @Test func pipelineChecksReportsAndWithholdsPatchUntilDelivery() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let lead = ReplayScript(turns: [[
            .writeFile(id: "w", path: "change.txt", content: "ready\n", approval: false),
            .tool(id: "r", name: "veil_stage_report", arguments: #"{"verdict":"complete","summary":"Built"}"#)
        ]])
        let review = ReplayScript(turns: [[
            .tool(id: "a", name: "veil_stage_report", arguments: #"{"verdict":"approve","summary":"Checked"}"#)
        ]], models: [ModelInfo(id: "independent", isDefault: true)])
        let host = try await fixture.start(script: lead, others: [ReplayDriver(script: review, kind: "reviewer")])
        let client = try await fixture.client()
        let list: VPProviderListResponse = try await client.call(.providerList)
        let coder = try #require(list.providers.first { $0.driver == "replay" })
        let reviewer = try #require(list.providers.first { $0.driver == "reviewer" })
        let path = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        let source: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.selection.instanceID = coder.id
        })
        let create: VPThreadCreateResponse = try await client.call(.pipelineStart, VPPipelineStartRequest.with {
            $0.threadID = source.threadID
            $0.template = "cross-review"
            $0.task = "Write and review"
            $0.roles = [.with {
                $0.id = "code"
                $0.selection.instanceID = coder.id
                $0.workspace = .worktree
                $0.ceiling = .supervised
            }, .with {
                $0.id = "review"
                $0.selection.instanceID = reviewer.id
                $0.workspace = .shared
                $0.ceiling = .supervised
            }]
        })
        let id = try #require(ThreadID(validating: create.threadID))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while clock.now < deadline {
            if try host.context.store.thread(id)?.pipeline?.status != .running { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let run: VPPipelineState = try await client.call(.pipelineRead, VPPipelineReadRequest.with { $0.threadID = create.threadID })
        #expect(run.status == "waiting")
        #expect(run.stage == "delivery")
        #expect(run.results.map(\.summary) == ["Built", "Checked"])
        let read = VPDiffReadRequest.with { $0.threadID = create.threadID; $0.source = .thread }
        let preview: VPDiffReadResponse = try await client.call(.diffRead, read)
        #expect(preview.files.map(\.path) == ["change.txt"])
        #expect(preview.delegationCheckpoint.isEmpty)
        let root = try #require(try host.context.store.thread(id))
        let gate = try #require(root.pipeline?.gate)
        let target = try #require(root.lastCheckpoint)
        await #expect(throws: VPRemoteError.self) {
            let _: VPDelegationApplyResponse = try await client.call(.delegationApply, VPDelegationApplyRequest.with {
                $0.threadID = create.threadID
                $0.parentThreadID = source.threadID
                $0.checkpoint = target
            })
        }
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = gate.rawValue
            $0.decision = .with { $0.kind = .accept; $0.optionID = "approve" }
        })
        let approved: VPDiffReadResponse = try await client.call(.diffRead, read)
        #expect(approved.delegationCheckpoint == target)
        #expect(!FileManager.default.fileExists(atPath: path + "/change.txt"))
        client.close()
        await host.shutdown()
    }

    @Test func isolatedResultRequiresReviewedCheckpointAndLocalConfirmation() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let lead = ReplayScript(turns: [
            [.tool(id: "d", name: "veil_delegate_task", arguments: #"{"role":"verify","workspace":"worktree","task":"write"}"#)],
            [.message(id: "summary", text: "Done")]
        ])
        let script = ReplayScript(turns: [[.writeFile(id: "w", path: "revision.txt", content: "new\n", approval: false)]])
        let host = try await fixture.start(script: lead, others: [ReplayDriver(script: script, kind: "worker")])
        let client = try await fixture.client()
        let profile = try await configure(client, worker: "worker")
        let path = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        let create: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workMode = .orchestrated
            $0.selection = profile.primary
            $0.initialMessage.text = "start"
        })
        let id = try #require(ThreadID(validating: create.threadID))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        while clock.now < deadline {
            let turns = try host.context.store.turns(in: id)
            if turns.count == 2, turns.last?.status.isTerminal == true, try host.context.store.thread(id)?.settlingTurnID == nil { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let list: VPDelegationList = try await client.call(.delegationList, VPDelegationListRequest.with { $0.threadID = create.threadID })
        let child = try #require(list.children.first)
        let diff: VPDiffReadResponse = try await client.call(.diffRead, VPDiffReadRequest.with { $0.threadID = child.id; $0.source = .thread })
        #expect(diff.files.map(\.path) == ["revision.txt"])
        #expect(!diff.delegationCheckpoint.isEmpty)
        let file = path + "/revision.txt"
        #expect(!FileManager.default.fileExists(atPath: file))
        var apply = VPDelegationApplyRequest.with {
            $0.threadID = child.id
            $0.parentThreadID = create.threadID
            $0.checkpoint = "stale"
        }
        await #expect(throws: VPRemoteError.self) {
            let _: VPDelegationApplyResponse = try await client.call(.delegationApply, apply)
        }
        #expect(!FileManager.default.fileExists(atPath: file))
        apply.checkpoint = diff.delegationCheckpoint
        let commandID = TypeID.make("cmd")
        let receipt: VPDelegationApplyResponse = try await client.call(.delegationApply, apply, commandID: commandID)
        #expect(!receipt.recoveryCheckpoint.isEmpty)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "new\n")
        let again: VPDelegationApplyResponse = try await client.call(.delegationApply, apply, commandID: commandID)
        #expect(receipt == again)
        await #expect(throws: VPRemoteError.self) {
            let _: VPDelegationApplyResponse = try await client.call(.delegationApply, apply)
        }
        client.close()
        await host.shutdown()
    }

    @Test func scopeOverridesResetAndFirstMessageRouteIsTemporary() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let script = ReplayScript(turns: [[.message(id: "msg", text: "ok")]])
        let host = try await fixture.start(script: script, others: [ReplayDriver(script: script, kind: "worker")])
        let client = try await fixture.client()
        let profile = try await configure(client, worker: "worker")
        let path = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        try FileManager.default.createDirectory(atPath: path + "/.veil", withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: path + "/.veil/orchestrator.json")
        let overlay = VPOrchestratorProfile.with { $0.maxFanout = 1; $0.instructions = "project" }
        try overlay.jsonUTF8Data().write(to: url)
        let create: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workMode = .direct
            $0.selection = profile.primary
            $0.initialMessage.text = "first"
            $0.roleID = "verify"
        })
        let id = try #require(ThreadID(validating: create.threadID))
        let thread = try #require(try host.context.store.thread(id))
        let turn = try #require(try host.context.store.turns(in: id).first)
        #expect(thread.selection.instance.rawValue == profile.primary.instanceID)
        #expect(turn.selection.instance.rawValue == profile.roles[0].selection.instanceID)
        #expect(turn.role?.fallback == true)
        #expect(turn.isRouted)
        let scope = VPOrchestratorScope.with { $0.threadID = create.threadID }
        let _: VPEmpty = try await client.call(.orchestratorPut, VPOrchestratorPutRequest.with {
            $0.threadID = create.threadID
            $0.profile.instructions = "temporary"
        })
        let current: VPOrchestratorState = try await client.call(.orchestratorGet, scope)
        #expect(current.effective.instructions == "temporary")
        #expect(current.effective.maxFanout == 1)
        #expect(current.effective.roles == profile.roles)
        let _: VPEmpty = try await client.call(.orchestratorPut, VPOrchestratorPutRequest.with { $0.threadID = create.threadID })
        let reset: VPOrchestratorState = try await client.call(.orchestratorGet, scope)
        #expect(reset.effective.instructions == "project")
        #expect(!reset.hasOverrides)
        client.close()
        await host.shutdown()
    }

    @Test func unavailableTargetDoesNotUseUnlistedOrSameVendorAccount() throws {
        let a = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bd")
        let b = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0be")
        let resolver = RoleResolver(instances: [
            a: InstanceRecord(id: a, driver: "test", authMode: .vendorCLI, state: .notLoggedIn,
                              capabilities: ReplayDriver.capabilities, models: []),
            b: InstanceRecord(id: b, driver: "test", authMode: .vendorCLI, state: .ready,
                              capabilities: ReplayDriver.capabilities, models: [])
        ], now: Date())
        var role = VPRoleProfile.with {
            $0.id = "test"
            $0.workspace = .shared
            $0.ceiling = .supervised
            $0.selection.instanceID = a.rawValue
        }
        #expect(throws: DomainError.self) { try resolver.resolve(role, parent: .supervised) }
        role.fallbacks = [.with { $0.instanceID = b.rawValue }]
        #expect(throws: DomainError(VPErrorCode.invalidArgument, ["field": "fallbacks"])) {
            try resolver.resolve(role, parent: .supervised)
        }
    }
}
