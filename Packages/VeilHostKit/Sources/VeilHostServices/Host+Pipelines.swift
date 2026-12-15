import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

extension HostContext {
    func startPipeline(_ request: VPPipelineStartRequest, commandID: String) async throws -> VPThreadCreateResponse {
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        guard let parent = try store.thread(id), let projectID = parent.projectID, mcp != nil else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "pipeline"])
        }
        let template: PipelineTemplate
        var customID: String? = nil
        var customStages: [PipelineStage]? = nil
        if let builtIn = PipelineTemplate(rawValue: request.template) {
            template = builtIn
        } else if let projectRoot = try store.project(projectID)?.rootPath,
                  let spec = CustomPipelineLoader.loadAll(projectRoot: projectRoot).first(where: { $0.id == request.template }) {
            var parsed = try spec.stages.map { raw -> PipelineStage in
                guard let stage = PipelineStage(rawValue: raw) else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "pipeline"])
                }
                return stage
            }
            guard !parsed.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "pipeline"])
            }
            if parsed.last != .delivery { parsed.append(.delivery) }
            template = .planBuildReviewVerify
            customID = spec.id
            customStages = parsed
        } else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "pipeline"])
        }
        let config = await profiles()
        let local = VPOrchestratorProfile.with { $0.roles = request.roles }
        try config.resolver.validate(local)
        let profile = RoleResolver.merge(try config.read(thread: id).effective, local)
        var roles = [String: RoleAssignment]()
        var stages = customStages ?? template.stages
        if !request.verifyDigest.isEmpty {
            guard try automation(projectID).actions.contains(where: { $0.id == "verify" && $0.digest == request.verifyDigest }) else {
                throw DomainError(VPErrorCode.workspaceFileConflict)
            }
            stages.removeAll { $0 == .verify || $0 == .regression }
        }
        // The coordinator owns the isolated checkout even when no stage edits code.
        var names = ["code"] + stages.compactMap(\.role)
        if !request.parallelReviewRole.isEmpty {
            guard !profile.hasMaxFanout || profile.maxFanout >= 2 else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "max_fanout"])
            }
            names.append(request.parallelReviewRole)
        }
        for name in names where roles[name] == nil {
            guard let role = profile.roles.first(where: { $0.id == name }) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "role_id", "role": name])
            }
            var assignment = try config.resolver.resolve(role, parent: parent.runtimeMode)
            guard let instance = config.resolver.instances[assignment.selection.instance],
                  instance.capabilities.mcp != .none,
                  !(await library.disabledBuiltinGroups(for: instance, projectID: projectID)).contains(.tasks) else {
                throw DomainError(VPErrorCode.providerUnsupported, ["role": name])
            }
            let model = instance.models.first { assignment.selection.model == nil ? $0.isDefault : $0.id == assignment.selection.model }
            guard model?.supportsExternalMCP != false else { throw DomainError(VPErrorCode.providerUnsupported) }
            if assignment.selection.model == nil { assignment.selection.model = model?.id }
            roles[name] = assignment
        }
        var run = PipelineRun(template: template, task: request.task, roles: roles,
                              maxRounds: request.maxRounds == 0 ? 3 : Int(request.maxRounds),
                              maxSeconds: profile.hasMaxSeconds ? Int(profile.maxSeconds) : 1800,
                              maxTokens: profile.hasMaxTokens ? profile.maxTokens : 200_000)
        run.customID = customID
        run.customStages = customStages
        if !request.verifyDigest.isEmpty { run.verifyDigest = request.verifyDigest }
        if !request.parallelReviewRole.isEmpty { run.parallelReviewRole = request.parallelReviewRole }
        let receipt = try await submit(.startPipeline(id, run), commandID: commandID, origin: .local)
        guard case let .thread(thread, _) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPThreadCreateResponse.with { $0.threadID = thread.rawValue }
    }

    func readPipeline(_ request: VPPipelineReadRequest) throws -> VPPipelineState {
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        guard let run = try store.thread(id)?.pipeline else { throw DomainError(VPErrorCode.threadNotFound) }
        return .with {
            $0.template = run.customID ?? run.template.rawValue
            $0.status = run.status.rawValue
            $0.stage = run.stage.rawValue
            $0.task = run.task
            $0.round = UInt32(run.round)
            $0.activeThreadID = run.active?.rawValue ?? ""
            $0.parallelThreadIds = run.parallel?.map(\.rawValue) ?? []
            $0.activeTerminalID = run.terminalID ?? ""
            $0.results = run.results.map { result in
                .with {
                    $0.stage = result.stage.rawValue
                    $0.threadID = result.threadID.rawValue
                    $0.round = UInt32(result.round)
                    $0.verdict = result.report?.verdict ?? ""
                    $0.summary = result.report?.summary ?? ""
                    $0.findings = result.report?.findings ?? []
                    $0.terminalID = result.terminalID ?? ""
                    if let code = result.exitCode {
                        $0.exitCode = code
                        $0.summary = ""
                    }
                }
            }
        }
    }
}
