import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

extension HostContext {
    // MARK: Provider API Key Authentication (ONB-04, PRV-10)

    func putProviderAPIKey(_ request: VPProviderAPIKeyPutRequest, commandID: String, origin: Origin) async throws -> VPProviderUpdateResponse {
        guard case .local = origin else {
            throw DomainError(VPErrorCode.notAuthorized, ["op": VPOperation.providerAPIKeyPut.rawValue])
        }
        let id: InstanceID = try Self.id(request.instanceID, "instance_id")
        let trimmed = request.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0"), !trimmed.contains("\r"), !trimmed.contains("\n") else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "api_key"])
        }
        guard let record = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        guard let driver = drivers[record.driver], !driver.descriptor.isPlaceholder, !driver.descriptor.isSynthetic,
              let support = driver.descriptor.apiKeySupport else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        guard !(await setup.isRunning(id)) else {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }

        let modelProvider = request.modelProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        switch support {
        case .environmentVariable:
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            try await library.setAPIKey(trimmed, for: id)
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .apiKey), commandID: commandID, origin: origin)
        case let .vendorCLILogin(_, loginArguments, _):
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let env = try await library.variables(record)
            guard let executable = driver.descriptor.locateExecutable(override: record.executablePath, environment: env) else {
                throw DomainError(VPErrorCode.providerNotInstalled, ["driver": record.driver],
                                  recovery: [.runSetup(instance: id, driver: record.driver)])
            }
            try await runVendorStdinLogin(executable: executable, arguments: loginArguments,
                                          environment: env, secret: trimmed, driver: record.driver)
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .apiKey), commandID: commandID, origin: origin)
        case let .modelProviders(environmentVariables, _):
            guard !modelProvider.isEmpty, let envVar = environmentVariables[modelProvider] else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            try await library.setAPIKey(trimmed, for: id, environmentVariable: envVar)
        }

        let revision = try await library.invalidate(id)
        try await processor.submit(.environmentRevisions([id: revision]))
        await driver.closeInstance(id)
        try? await probe(only: id)
        if case .modelProviders = support {
            try? await harvester.refresh(id)
        }

        guard let updated = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(updated) }
    }

    func deleteProviderAPIKey(_ request: VPProviderAPIKeyDeleteRequest, commandID: String, origin: Origin) async throws -> VPProviderUpdateResponse {
        guard case .local = origin else {
            throw DomainError(VPErrorCode.notAuthorized, ["op": VPOperation.providerAPIKeyDelete.rawValue])
        }
        let id: InstanceID = try Self.id(request.instanceID, "instance_id")
        guard let record = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        guard let driver = drivers[record.driver], !driver.descriptor.isPlaceholder, !driver.descriptor.isSynthetic,
              let support = driver.descriptor.apiKeySupport else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        guard !(await setup.isRunning(id)) else {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }

        let modelProvider = request.modelProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        switch support {
        case .environmentVariable:
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            try await library.removeAPIKey(for: id)
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .vendorCLI), commandID: commandID, origin: origin)
        case let .vendorCLILogin(_, _, logoutArguments):
            guard modelProvider.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let env = try await library.variables(record)
            if let executable = driver.descriptor.locateExecutable(override: record.executablePath, environment: env) {
                _ = try? await CommandRunner.run(executable, logoutArguments, environment: env,
                                                 directory: env["HOME"], timeout: .seconds(15))
            }
            _ = try await submit(.setInstanceAuthMode(id: id, authMode: .vendorCLI), commandID: commandID, origin: origin)
        case let .modelProviders(environmentVariables, logoutArguments):
            let validIDs = Set(record.capabilities.modelProviders.map(\.id))
            guard !modelProvider.isEmpty, validIDs.contains(modelProvider) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "model_provider"])
            }
            let initialEnv = try await library.variables(record)
            guard let executable = driver.descriptor.locateExecutable(override: record.executablePath, environment: initialEnv) else {
                throw DomainError(VPErrorCode.providerNotInstalled, ["driver": record.driver],
                                  recovery: [.runSetup(instance: id, driver: record.driver)])
            }
            if let envVar = environmentVariables[modelProvider] {
                try await library.removeAPIKey(for: id, environmentVariable: envVar)
            }
            let env = try await library.variables(record)
            let result = try? await CommandRunner.run(executable, logoutArguments + [modelProvider],
                                                     environment: env, directory: env["HOME"], timeout: .seconds(15))
            guard result?.succeeded == true else {
                throw DomainError(VPErrorCode.providerProcessExited, ["driver": record.driver, "reason": "logout"])
            }
        }

        let revision = try await library.invalidate(id)
        try await processor.submit(.environmentRevisions([id: revision]))
        await driver.closeInstance(id)
        try? await probe(only: id)
        if case .modelProviders = support {
            try? await harvester.refresh(id)
        }

        guard let updated = await processor.read({ $0.instances[id] }) else {
            throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
        }
        return VPProviderUpdateResponse.with { $0.provider = VPMap.instance(updated) }
    }

    /// Passes an API key into the vendor's official CLI login command via stdin
    /// inside the isolated instance environment; never logs the secret or output.
    private func runVendorStdinLogin(executable: String, arguments: [String], environment: [String: String],
                                     secret: String, driver: String) async throws {
        let process: ChildProcess
        do {
            process = try ChildProcess(executable: executable, arguments: arguments,
                                       environment: environment, directory: environment["HOME"], pipeStdin: true)
        } catch {
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "spawn"])
        }
        let stdoutTask = Task { for await _ in process.stdout {} }
        let stderrTask = Task { for await _ in process.stderr {} }
        defer {
            stdoutTask.cancel()
            stderrTask.cancel()
        }

        guard process.write(Data((secret + "\n").utf8)) else {
            await process.terminate(grace: .milliseconds(500))
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "login"])
        }
        process.closeStdin()

        guard let code = await process.wait(timeout: .seconds(20)) else {
            await process.terminate(grace: .milliseconds(500))
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "timeout"])
        }
        guard code == 0 else {
            throw DomainError(VPErrorCode.providerProcessExited, ["driver": driver, "reason": "exit \(code)"])
        }
    }
}
