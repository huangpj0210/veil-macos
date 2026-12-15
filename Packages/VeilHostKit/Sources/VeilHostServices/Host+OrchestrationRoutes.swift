import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilToolchain
import VeilWorkspace

extension HostContext {
    /// Routes for orchestration, pipelines, roles and delegation.
    static func registerOrchestration(_ routes: inout HostRouter.Builder) {
        routes.on(.pipelineStart) { host, request, call in try await host.handlePipelineStart(request, call) }
        routes.on(.pipelineRead) { host, request, call in try await host.handlePipelineRead(request, call) }
        routes.on(.orchestratorGet) { host, request, call in try await host.handleOrchestratorGet(request, call) }
        routes.on(.orchestratorPut) { host, request, call in try await host.handleOrchestratorPut(request, call) }
        routes.on(.delegationApply) { host, request, call in try await host.handleDelegationApply(request, call) }
        routes.on(.delegationList) { host, request, call in try await host.handleDelegationList(request, call) }
        routes.on(.roleTest) { host, request, call in try await host.handleRoleTest(request, call) }
    }

    func handleOrchestratorGet(_ request: VPOrchestratorScope, _ call: CallContext) async throws -> VPOrchestratorState {
        return try await orchestration(request)
    }

    func handleOrchestratorPut(_ update: VPOrchestratorPutRequest, _ call: CallContext) async throws -> VPEmpty {
        try await profiles().save(update)
        return VPEmpty()
    }

    func handlePipelineStart(_ request: VPPipelineStartRequest, _ call: CallContext) async throws -> VPThreadCreateResponse {
        return try await startPipeline(request, commandID: call.commandID)
    }

    func handlePipelineRead(_ request: VPPipelineReadRequest, _ call: CallContext) async throws -> VPPipelineState {
        try readPipeline(request)
    }

    func handleRoleTest(_ request: VPRoleTestRequest, _ call: CallContext) async throws -> VPThreadCreateResponse {
        return try await testRole(request, commandID: call.commandID, origin: .local)
    }

    func handleDelegationList(_ request: VPDelegationListRequest, _ call: CallContext) async throws -> VPDelegationList {
        return try await delegations(request)
    }

    func handleDelegationApply(_ request: VPDelegationApplyRequest, _ call: CallContext) async throws -> VPDelegationApplyResponse {
        return try await applyDelegation(request, commandID: call.commandID)
    }
}
