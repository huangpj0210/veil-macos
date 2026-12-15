import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

extension HostContext {
    func profiles() async -> OrchestrationStore {
        OrchestrationStore(store: store, resolver: RoleResolver(instances: await instanceMap(), now: Date()))
    }

    func orchestration(_ scope: VPOrchestratorScope) async throws -> VPOrchestratorState {
        try await profiles().read(thread: scope.threadID.isEmpty ? nil : Self.id(scope.threadID, "thread_id"),
                                  project: scope.projectID.isEmpty ? nil : Self.id(scope.projectID, "project_id"))
    }

    func primary(_ profile: VPOrchestratorProfile, using resolver: RoleResolver, mode: RuntimeMode, project: ProjectID?) async throws -> ModelSelection {
        guard profile.hasPrimary else { throw DomainError(VPErrorCode.invalidArgument, ["field": "primary"]) }
        let (selection, instance) = try resolver.target(profile.primary)
        let disabled = await library.disabledBuiltinGroups(for: instance, projectID: project)
        let model = instance.models.first { selection.model == nil ? $0.isDefault : $0.id == selection.model }
        guard instance.capabilities.mcp != .none, mcp != nil, model?.supportsExternalMCP != false,
              !disabled.contains(.tasks) else { throw DomainError(VPErrorCode.providerUnsupported) }
        guard instance.capabilities.permissionModes.contains(mode) else {
            throw DomainError(VPErrorCode.providerUnsupportedMode, ["driver": instance.driver, "mode": mode.rawValue])
        }
        return selection
    }

    func prepareOrchestration(_ request: VPThreadCreateRequest, spec: inout NewThread) async throws {
        if request.hasInitialRoute {
            guard spec.initialMessage != nil else { throw DomainError(VPErrorCode.invalidArgument, ["field": "initial_route"]) }
            spec.initialRoute = try VPMap.selection(request.initialRoute)
        }
        guard spec.workMode == .orchestrated || !request.roleID.isEmpty else { return }
        let config = await profiles()
        let current = try config.read(project: spec.projectID, mode: spec.runtimeMode)
        if spec.workMode == .orchestrated {
            spec.selection = try await primary(current.effective, using: config.resolver, mode: spec.runtimeMode, project: spec.projectID)
            spec.orchestrationPrompt = current.prompt
        }
        if !request.roleID.isEmpty {
            guard !request.hasInitialRoute, spec.initialMessage != nil else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "role_id"])
            }
            spec.initialMessage?.role = try config.route(request.roleID, project: spec.projectID, mode: spec.runtimeMode)
        }
    }

    func testRole(_ request: VPRoleTestRequest, commandID: String, origin: Origin) async throws -> VPThreadCreateResponse {
        let config = await profiles()
        let role = try config.route(request.roleID,
                                    thread: request.scope.threadID.isEmpty ? nil : Self.id(request.scope.threadID, "thread_id"),
                                    project: request.scope.projectID.isEmpty ? nil : Self.id(request.scope.projectID, "project_id"),
                                    mode: .supervised)
        var message = MessageInput(text: "Reply with OK. Do not use any tools or change files.")
        message.role = role
        let spec = NewThread(projectID: nil, title: role.id, workspaceMode: .scratch,
                             selection: role.selection, runtimeMode: .supervised, initialMessage: message)
        let receipt = try await submit(.createThread(spec), commandID: commandID, origin: origin)
        guard case let .thread(id, turn) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPThreadCreateResponse.with { $0.threadID = id.rawValue; $0.turnID = turn?.rawValue ?? "" }
    }

    func delegations(_ request: VPDelegationListRequest) async throws -> VPDelegationList {
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        let (threads, instances) = await processor.read { ($0.threads, $0.instances) }
        guard let parent = threads[id] else { throw DomainError(VPErrorCode.threadNotFound) }
        var result = VPDelegationList()
        func accumulate(_ usage: Usage, _ row: inout VPUsage) {
            row.inputTokens &+= usage.inputTokens
            row.cachedInputTokens &+= usage.cachedInputTokens
            row.outputTokens &+= usage.outputTokens
            row.reasoningTokens &+= usage.reasoningTokens
        }
        let children = Dictionary(grouping: threads.values.filter { $0.parentThreadID != nil }, by: \.parentThreadID)
        result.children = (children[id] ?? []).sorted { $0.id < $1.id }.map { VPMap.thread($0, instances: instances) }
        var members: Set<ThreadID> = [id]
        var pending = [id]
        while let current = pending.popLast() {
            for child in children[current] ?? [] where members.insert(child.id).inserted { pending.append(child.id) }
        }
        let totals = try store.roleUsage(project: parent.projectID, threadIDs: members)
        for (threadID, roles) in totals {
            for (role, usage) in roles {
                if members.contains(threadID) { accumulate(usage, &result.threadUsage[role, default: VPUsage()]) }
                if threads[threadID]?.parentThreadID == id {
                    accumulate(usage, &result.childUsage[threadID.rawValue, default: VPUsage()])
                }
                if parent.projectID != nil { accumulate(usage, &result.projectUsage[role, default: VPUsage()]) }
            }
        }
        return result
    }
}
