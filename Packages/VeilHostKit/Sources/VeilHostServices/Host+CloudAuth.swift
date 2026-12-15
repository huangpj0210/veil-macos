import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders

extension HostContext {
    // MARK: Cloud Provider Authentication (PRV-11)

    func putProviderCloudConfig(
        _ request: VPProviderCloudConfigPutRequest,
        commandID: String,
        origin: Origin
    ) async throws -> VPProviderUpdateResponse {
        let id: InstanceID = try Self.id(request.instanceID, "instance_id")
        guard let record = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        guard let driver = drivers[record.driver], !driver.descriptor.isPlaceholder, !driver.descriptor.isSynthetic,
              let support = driver.descriptor.cloudProviderSupport else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        guard !(await setup.isRunning(id)) else {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }
        let provider = request.cloudProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !provider.isEmpty, support.providers.contains(provider) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "cloud_provider"])
        }
        let config = AgentLibrary.CloudCredentialConfig(
            provider: provider,
            region: request.region.trimmingCharacters(in: .whitespacesAndNewlines),
            projectID: request.projectID.trimmingCharacters(in: .whitespacesAndNewlines),
            awsProfile: request.awsProfile.trimmingCharacters(in: .whitespacesAndNewlines),
            endpoint: request.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let secret = request.credentialSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !secret.isEmpty, (secret.contains("\0") || secret.contains("\r") || secret.contains("\n")) {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "credential_secret"])
        }
        if provider == "azure", config.endpoint.isEmpty {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "endpoint"])
        }
        try await library.setCloudConfig(config, secret: secret.isEmpty ? nil : secret, for: id)
        _ = try await submit(.setInstanceAuthMode(id: id, authMode: .cloudProvider, cloudProvider: provider),
                               commandID: commandID, origin: origin)
        return try await finishCloudAuthMutation(id: id, driver: driver)
    }

    func deleteProviderCloudConfig(
        _ request: VPProviderCloudConfigDeleteRequest,
        commandID: String,
        origin: Origin
    ) async throws -> VPProviderUpdateResponse {
        let id: InstanceID = try Self.id(request.instanceID, "instance_id")
        guard let record = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        guard let driver = drivers[record.driver], !driver.descriptor.isPlaceholder, !driver.descriptor.isSynthetic,
              driver.descriptor.cloudProviderSupport != nil else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        guard !(await setup.isRunning(id)) else {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }
        try await library.removeCloudConfig(for: id)
        _ = try await submit(.setInstanceAuthMode(id: id, authMode: .vendorCLI, cloudProvider: nil),
                               commandID: commandID, origin: origin)
        return try await finishCloudAuthMutation(id: id, driver: driver)
    }

    private func finishCloudAuthMutation(id: InstanceID, driver: any ProviderDriver) async throws -> VPProviderUpdateResponse {
        let revision = try await library.invalidate(id)
        try await processor.submit(.environmentRevisions([id: revision]))
        await driver.closeInstance(id)
        try? await probe(only: id)
        guard let updated = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(updated) }
    }
}
