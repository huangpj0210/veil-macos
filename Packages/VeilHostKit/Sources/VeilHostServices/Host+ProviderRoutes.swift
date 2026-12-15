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
    /// Routes for agent instances, keys, usage and setup plans.
    static func registerProviders(_ routes: inout HostRouter.Builder) {
        routes.on(.providerList) { host, request, call in try await host.handleProviderList(request, call) }
        routes.on(.providerCreate) { host, request, call in try await host.handleProviderCreate(request, call) }
        routes.on(.providerUpdate) { host, request, call in try await host.handleProviderUpdate(request, call) }
        routes.on(.providerDelete) { host, request, call in try await host.handleProviderDelete(request, call) }
        routes.on(.providerAPIKeyPut) { host, request, call in try await host.handleProviderAPIKeyPut(request, call) }
        routes.on(.providerAPIKeyDelete) { host, request, call in try await host.handleProviderAPIKeyDelete(request, call) }
        routes.on(.providerCloudConfigPut) { host, request, call in try await host.handleProviderCloudConfigPut(request, call) }
        routes.on(.providerCloudConfigDelete) { host, request, call in try await host.handleProviderCloudConfigDelete(request, call) }
        routes.on(.providerUsage) { host, request, call in try await host.handleProviderUsage(request, call) }
        routes.on(.providerRefresh) { host, request, call in try await host.handleProviderRefresh(request, call) }
        routes.on(.providerManifestRefresh) { host, request, call in try await host.handleProviderManifestRefresh(request, call) }
        routes.on(.providerSetupPlan) { host, request, call in try await host.handleProviderSetupPlan(request, call) }
    }

    func handleProviderList(_ _: VPEmpty, _ call: CallContext) async throws -> VPProviderListResponse {
        return VPProviderListResponse.with { $0.providers = (try? store.instances())?.map(VPMap.instance) ?? [] }
    }

    func handleProviderCreate(_ request: VPProviderCreateRequest, _ call: CallContext) async throws -> VPProviderCreateResponse {
        guard let driver = drivers[request.driver], !driver.descriptor.isPlaceholder, !driver.descriptor.isSynthetic else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": request.driver])
        }
        let receipt = try await submit(.createInstance(driver: request.driver, displayName: request.displayName),
                                       commandID: call.commandID, origin: .local)
        guard case let .instance(id) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        if let created = await processor.read({ $0.instances[id] }) {
            try await processor.submit(.environmentRevisions(await library.revisions([created])))
        }
        try? await probe(only: id)
        guard let updated = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        return VPProviderCreateResponse.with { $0.provider = VPMap.instance(updated) }
    }

    func handleProviderUpdate(_ request: VPProviderUpdateRequest, _ call: CallContext) async throws -> VPProviderUpdateResponse {
        let id: InstanceID = try Self.id(request.instanceID, "instance_id")
        let displayName: String?? = request.hasDisplayName ? .some(request.displayName) : .none
        let isDefault: Bool? = request.hasIsDefault ? request.isDefault : nil
        var preferences: InstancePreferences? = request.hasPreferences ? VPMap.preferences(request.preferences) : nil
        if request.hasPreferences, !request.preferences.hasCompactWindow {
            let prior = await processor.read { $0.instances[id]?.preferences.compactWindow }
            preferences?.compactWindow = prior
        }
        _ = try await submit(.updateInstance(id: id, displayName: displayName, isDefault: isDefault, preferences: preferences),
                             commandID: call.commandID, origin: .local)
        guard let updated = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        if updated.isDefault {
            try? store.setSetting("instance.\(updated.driver)", updated.id.rawValue)
        }
        return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(updated) }
    }

    func handleProviderDelete(_ request: VPProviderDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        let id: InstanceID = try Self.id(request.instanceID, "instance_id")
        guard !(await setup.isRunning(id)) else {
            throw DomainError(VPErrorCode.providerInstanceInUse, ["instance": id.rawValue])
        }
        let existing = await processor.read { $0.instances[id] }
        let commandID = call.commandID
        let receipt = try await team.whileUnassigned(id) {
            try await self.submit(.deleteInstance(id: id), commandID: commandID, origin: .local)
        }
        guard case let .instance(fallbackID) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        if let existing, existing.isDefault {
            try? store.setSetting("instance.\(existing.driver)", fallbackID.rawValue)
        }
        if let closer = instanceCloser.withLock({ $0 }) { await closer(id) }
        if let driver = existing?.driver { await drivers[driver]?.closeInstance(id) }
        await harvester.forget(id)
        await setup.forget(id)
        try? await library.removeInstance(id)
        if let replacement = await processor.read({ $0.instances[fallbackID] }), replacement.state == .checking {
            try await processor.submit(.environmentRevisions(await library.revisions([replacement])))
            try? await probe(only: fallbackID)
        }
        return VPEmpty()
    }

    func handleProviderAPIKeyPut(_ request: VPProviderAPIKeyPutRequest, _ call: CallContext) async throws -> VPProviderUpdateResponse {
        return try await putProviderAPIKey(
            request, commandID: call.commandID, origin: .local
        )
    }

    func handleProviderAPIKeyDelete(_ request: VPProviderAPIKeyDeleteRequest, _ call: CallContext) async throws -> VPProviderUpdateResponse {
        return try await deleteProviderAPIKey(
            request, commandID: call.commandID, origin: .local
        )
    }

    func handleProviderCloudConfigPut(_ request: VPProviderCloudConfigPutRequest, _ call: CallContext) async throws -> VPProviderUpdateResponse {
        return try await putProviderCloudConfig(
            request, commandID: call.commandID, origin: .local
        )
    }

    func handleProviderCloudConfigDelete(_ request: VPProviderCloudConfigDeleteRequest, _ call: CallContext) async throws -> VPProviderUpdateResponse {
        return try await deleteProviderCloudConfig(
            request, commandID: call.commandID, origin: .local
        )
    }

    func handleProviderManifestRefresh(_ request: VPProviderManifestRefreshRequest, _ call: CallContext) async throws -> VPProviderManifestRefreshResponse {
        return try await refreshManifest(request)
    }

    func handleProviderUsage(_ request: VPProviderUsageRequest, _ call: CallContext) async throws -> VPProviderUsageResponse {
        try await accountUsage(Self.id(request.instanceID, "instance_id"))
    }

    func handleProviderRefresh(_ request: VPProviderRefreshRequest, _ call: CallContext) async throws -> VPProviderListResponse {
        var failures = [String]()
        if request.refreshModelCatalog {
            try await harvester.refresh(Self.id(request.instanceID, "instance_id"))
        } else {
            await environment.refresh()
            let id: InstanceID? = request.instanceID.isEmpty ? nil : try Self.id(request.instanceID, "instance_id")
            failures = try await probeAndCheck(only: id, checkUpdates: request.checkUpdates)
        }
        let providers = try store.instances().map(VPMap.instance)
        return VPProviderListResponse.with {
            $0.providers = providers
            $0.updateCheckFailures = failures
        }
    }

    func handleProviderSetupPlan(_ request: VPProviderSetupPlanRequest, _ call: CallContext) async throws -> VPProviderSetupPlanResponse {
        let plan = try await setup.plan(try Self.id(request.instanceID, "instance_id"), loginTarget: request.loginTarget, forUpdate: request.forUpdate)
        return VPProviderSetupPlanResponse.with { if let plan { $0.plan = VPMap.plan(plan) } }
    }
}
