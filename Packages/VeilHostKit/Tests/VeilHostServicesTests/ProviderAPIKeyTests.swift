import Foundation
import Testing
import os
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

/// Mock driver supporting `.environmentVariable` API keys, checking that keys
/// are injected solely into the configured instance's environment.
private final class EnvAPIKeyMockDriver: ProviderDriver, @unchecked Sendable {
    let kind: String
    let envVarName: String
    let replay: ReplayDriver
    private let state = OSAllocatedUnfairLock(initialState: [InstanceID: String?]())

    var descriptor: DriverDescriptor {
        DriverDescriptor(
            receivesBuiltinMCP: true,
            apiKeySupport: .environmentVariable(envVarName)
        )
    }

    init(kind: String = "envmock", envVarName: String = "MOCK_PROVIDER_API_KEY") {
        self.kind = kind
        self.envVarName = envVarName
        self.replay = ReplayDriver(pace: .milliseconds(1), kind: kind)
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        let key = context.environment[envVarName]
        state.withLock { $0[context.instanceID] = key }
        var caps = ReplayDriver.capabilities
        caps.apiKeyEnvVar = envVarName
        if let key, !key.isEmpty {
            return ProbeResult(
                state: .ready,
                version: "1.0.0",
                executablePath: "/usr/bin/true",
                capabilities: caps,
                models: [ModelInfo(id: "mock-model", displayName: "Mock Model", isDefault: true)],
                account: AccountInfo(kind: "api_key")
            )
        }
        return ProbeResult(
            state: .notLoggedIn,
            version: "1.0.0",
            executablePath: "/usr/bin/true",
            capabilities: caps
        )
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        try await replay.openSession(request)
    }

    func lastSeenKey(for id: InstanceID) -> String? {
        state.withLock { $0[id] ?? nil }
    }
}

/// Mock driver supporting `.vendorCLILogin` via a temporary shell script in an
/// isolated directory, verifying stdin key delivery and logout cleanup.
private final class StdinCLIAPIKeyMockDriver: ProviderDriver, @unchecked Sendable {
    let kind = "stdinmock"
    let cliPath: String
    let replay = ReplayDriver(pace: .milliseconds(1), kind: "stdinmock")

    var descriptor: DriverDescriptor {
        DriverDescriptor(
            executable: cliPath,
            apiKeySupport: .vendorCLILogin(
                envLabel: "STDIN_MOCK_API_KEY",
                loginArguments: ["login", "--with-api-key"],
                logoutArguments: ["logout"]
            )
        )
    }

    init(cliPath: String) {
        self.cliPath = cliPath
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        var caps = ReplayDriver.capabilities
        caps.apiKeyEnvVar = "STDIN_MOCK_API_KEY"
        let home = context.environment["HOME"] ?? ""
        let tokenFile = (home as NSString).appendingPathComponent(".auth-token")
        if let saved = try? String(contentsOfFile: tokenFile, encoding: .utf8),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ProbeResult(
                state: .ready,
                version: "1.0.0",
                executablePath: cliPath,
                capabilities: caps,
                models: [ModelInfo(id: "stdin-model", displayName: "Stdin Model", isDefault: true)],
                account: AccountInfo(kind: "api_key")
            )
        }
        return ProbeResult(state: .notLoggedIn, version: "1.0.0", executablePath: cliPath, capabilities: caps)
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        try await replay.openSession(request)
    }
}

@Suite struct ProviderAPIKeyTests {
    @Test func environmentVariableAPIKeyIsIsolatedToInstanceAndNeverWrittenToSQLite() async throws {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-apikey-env-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-apikey-env-\(UUID().uuidString.prefix(8)).sock"
        let vault = InMemorySecretVault()
        let driver = EnvAPIKeyMockDriver()
        let config = VeilHost.Configuration(
            dataDirectory: dir,
            socketPath: socket,
            worktreesRoot: "\(dir)/worktrees",
            scratchRoot: "\(dir)/scratch",
            drivers: [driver],
            resolveLoginShell: false,
            appVersion: "test",
            probeOnStart: false
        )
        var configured = config
        configured.apiKeyVault = vault
        let host = try await VeilHost.start(configured)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()

        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        defer { client.close() }

        let list0: VPProviderListResponse = try await client.call(.providerList)
        let primary = try #require(list0.providers.first { $0.driver == "envmock" })
        #expect(primary.state == .notLoggedIn)
        #expect(primary.capabilities.apiKeyEnvVar == "MOCK_PROVIDER_API_KEY")

        // Create a second isolated account of the same driver.
        let created: VPProviderCreateResponse = try await client.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "envmock"
            $0.displayName = "Secondary"
        })
        let secondary = created.provider
        #expect(secondary.state == .notLoggedIn)

        // Remote paired devices must never set or delete API keys (local only).
        let (remoteEndpoint, remotePeer) = InMemoryTransport.pair()
        host.serve(remotePeer, origin: .device(DeviceID("dev_remote")), scope: .full)
        let remoteClient = VPClient(transport: remoteEndpoint)
        _ = try await remoteClient.handshake(kind: .iosApp, appVersion: "test")
        defer { remoteClient.close() }
        do {
            let _: VPProviderUpdateResponse = try await remoteClient.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
                $0.instanceID = primary.id
                $0.apiKey = "sk-remote-blocked"
            })
            Issue.record("Expected remote origin to be rejected")
        } catch let error as VPRemoteError {
            #expect(error.code == VPErrorCode.notAuthorized)
        }

        // Save API key only on primary instance.
        let secretValue = "sk-veil-unique-secret-987654"
        let updated: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = primary.id
            $0.apiKey = secretValue
        })
        #expect(updated.provider.state == .ready)
        #expect(updated.provider.authMode == .apiKey)
        #expect(driver.lastSeenKey(for: InstanceID(primary.id)) == secretValue)
        #expect(driver.lastSeenKey(for: InstanceID(secondary.id)) == nil)
        #expect(try vault.get(primary.id) == secretValue)
        #expect(try vault.get(secondary.id) == nil)

        // Verify the plaintext key never lands in host.sqlite (PRV-10).
        let dbBytes = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/host.sqlite"))
        #expect(dbBytes.range(of: Data(secretValue.utf8)) == nil)

        // Removing the API key clears vault and restores vendorCLI authMode.
        let cleared: VPProviderUpdateResponse = try await client.call(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
            $0.instanceID = primary.id
        })
        #expect(cleared.provider.state == .notLoggedIn)
        #expect(cleared.provider.authMode == .vendorCli)
        #expect(try vault.get(primary.id) == nil)

        // Deleting an instance also removes its API key from the vault.
        let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = secondary.id
            $0.apiKey = "sk-secondary-to-delete"
        })
        #expect(try vault.get(secondary.id) == "sk-secondary-to-delete")
        let _: VPEmpty = try await client.call(.providerDelete, VPProviderDeleteRequest.with {
            $0.instanceID = secondary.id
        })
        #expect(try vault.get(secondary.id) == nil)
    }

    @Test func vendorCLILoginPassesAPIKeyViaStdinWithoutPersistingInVault() async throws {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-apikey-cli-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let scriptPath = "\(dir)/mock-cli"
        let script = """
        #!/bin/sh
        if [ "$1" = "login" ] && [ "$2" = "--with-api-key" ]; then
          IFS= read -r key
          [ -n "$key" ] || exit 1
          printf '%s' "$key" > "$HOME/.auth-token"
          exit 0
        fi
        if [ "$1" = "logout" ]; then
          rm -f "$HOME/.auth-token"
          exit 0
        fi
        exit 1
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)

        let socket = "/tmp/veil-apikey-cli-\(UUID().uuidString.prefix(8)).sock"
        let vault = InMemorySecretVault()
        var config = VeilHost.Configuration(
            dataDirectory: "\(dir)/data",
            socketPath: socket,
            worktreesRoot: "\(dir)/worktrees",
            scratchRoot: "\(dir)/scratch",
            drivers: [StdinCLIAPIKeyMockDriver(cliPath: scriptPath)],
            resolveLoginShell: false,
            appVersion: "test",
            probeOnStart: false
        )
        config.apiKeyVault = vault
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()

        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        defer { client.close() }

        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "stdinmock" })
        #expect(instance.state == .notLoggedIn)
        #expect(instance.capabilities.apiKeyEnvVar == "STDIN_MOCK_API_KEY")

        let secret = "sk-stdin-only-key-123"
        let loggedIn: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = instance.id
            $0.apiKey = secret
        })
        #expect(loggedIn.provider.state == .ready)
        #expect(loggedIn.provider.authMode == .apiKey)
        // Vendor CLI login never persists the secret in Veil's vault.
        #expect(try vault.listNames().isEmpty)

        let loggedOut: VPProviderUpdateResponse = try await client.call(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
            $0.instanceID = instance.id
        })
        #expect(loggedOut.provider.state == .notLoggedIn)
        #expect(loggedOut.provider.authMode == .vendorCli)
    }

    @Test func modelProvidersPerKeyIsolationValidationAndLogout() async throws {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-apikey-mp-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let logoutLog = "\(dir)/logout.log"
        let scriptPath = "\(dir)/mock-pi"
        let script = """
        #!/bin/sh
        echo "$@" >> "\(logoutLog)"
        exit 0
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)

        final class ModelProvidersMockDriver: ProviderDriver, @unchecked Sendable {
            let kind = "mpmock"
            let cliPath: String
            let replay = ReplayDriver(pace: .milliseconds(1), kind: "mpmock")
            var descriptor: DriverDescriptor {
                DriverDescriptor(
                    supportsPassiveLoginCheck: false,
                    supportsCatalogHarvest: true,
                    executable: cliPath,
                    apiKeySupport: .modelProviders(
                        environmentVariables: ["google": "GEMINI_API_KEY", "deepseek": "DEEPSEEK_API_KEY"],
                        logoutArguments: ["auth", "logout"]
                    ),
                    additiveLogin: true
                )
            }
            init(cliPath: String) { self.cliPath = cliPath }

            private func models(for env: [String: String]) -> [ModelInfo] {
                var result: [ModelInfo] = []
                if let g = env["GEMINI_API_KEY"], !g.isEmpty {
                    result.append(ModelInfo(id: "google/gemini-test", displayName: "Gemini Test", isDefault: true, providerID: "google", providerName: "google"))
                }
                if let d = env["DEEPSEEK_API_KEY"], !d.isEmpty {
                    result.append(ModelInfo(id: "deepseek/deepseek-test", displayName: "DeepSeek Test", providerID: "deepseek", providerName: "deepseek"))
                }
                return result
            }

            func probe(_ context: ProbeContext) async -> ProbeResult {
                var caps = ReplayDriver.capabilities
                caps.loginTargetKind = .modelProvider
                caps.modelProviders = [
                    ModelProviderOption(id: "openai-codex", displayName: "OpenAI (ChatGPT Plus/Pro)", accountLogin: true, apiKeyEnvVar: nil),
                    ModelProviderOption(id: "google", displayName: "Google Gemini", accountLogin: false, apiKeyEnvVar: "GEMINI_API_KEY"),
                    ModelProviderOption(id: "deepseek", displayName: "DeepSeek", accountLogin: false, apiKeyEnvVar: "DEEPSEEK_API_KEY"),
                ]
                caps.accountLoginTargets = ["openai-codex": "OpenAI (ChatGPT Plus/Pro)"]
                let found = models(for: context.environment)
                if found.isEmpty {
                    return ProbeResult(state: .notLoggedIn, version: "1.0.0", executablePath: cliPath, capabilities: caps,
                                       error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"]))
                }
                return ProbeResult(state: .ready, version: "1.0.0", executablePath: cliPath, capabilities: caps, models: found)
            }

            func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
                HarvestResult(models: models(for: context.environment))
            }

            func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
                try await replay.openSession(request)
            }
        }

        let socket = "/tmp/veil-apikey-mp-\(UUID().uuidString.prefix(8)).sock"
        let vault = InMemorySecretVault()
        var config = VeilHost.Configuration(
            dataDirectory: "\(dir)/data",
            socketPath: socket,
            worktreesRoot: "\(dir)/worktrees",
            scratchRoot: "\(dir)/scratch",
            drivers: [ModelProvidersMockDriver(cliPath: scriptPath)],
            resolveLoginShell: false,
            appVersion: "test",
            probeOnStart: false
        )
        config.apiKeyVault = vault
        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()

        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        defer { client.close() }

        let primary = try #require((try await client.call(.providerList) as VPProviderListResponse).providers.first { $0.driver == "mpmock" })
        #expect(primary.state == .notLoggedIn)
        #expect(primary.error.args["need"] == "model_provider")

        // Missing or unknown model_provider must fail with invalidArgument.
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "model_provider"])) {
            let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
                $0.instanceID = primary.id
                $0.apiKey = "gk-123"
            })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "model_provider"])) {
            let _: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
                $0.instanceID = primary.id
                $0.apiKey = "gk-123"
                $0.modelProvider = "unknown"
            })
        }

        // Remote origin rejected.
        let (remoteEndpoint, remotePeer) = InMemoryTransport.pair()
        host.serve(remotePeer, origin: .device(DeviceID("dev_remote")), scope: .full)
        let remoteClient = VPClient(transport: remoteEndpoint)
        _ = try await remoteClient.handshake(kind: .iosApp, appVersion: "test")
        defer { remoteClient.close() }
        await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": VPOperation.providerAPIKeyPut.rawValue])) {
            let _: VPProviderUpdateResponse = try await remoteClient.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
                $0.instanceID = primary.id
                $0.apiKey = "gk-remote"
                $0.modelProvider = "google"
            })
        }

        // Put Google key -> stored under `<id>/GEMINI_API_KEY`, authMode stays vendorCli.
        let afterGoogle: VPProviderUpdateResponse = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = primary.id
            $0.apiKey = "gk-primary"
            $0.modelProvider = "google"
        })
        #expect(afterGoogle.provider.state == .ready)
        #expect(afterGoogle.provider.authMode == .vendorCli)
        #expect(afterGoogle.provider.models.map(\.id) == ["google/gemini-test"])
        #expect(try vault.get("\(primary.id)/GEMINI_API_KEY") == "gk-primary")

        // Delete Google key -> deletes vault entry, runs `auth logout google`, returns to notLoggedIn.
        let afterDelete: VPProviderUpdateResponse = try await client.call(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
            $0.instanceID = primary.id
            $0.modelProvider = "google"
        })
        #expect(afterDelete.provider.state == .notLoggedIn)
        #expect(afterDelete.provider.models.isEmpty)
        #expect(try vault.get("\(primary.id)/GEMINI_API_KEY") == nil)
        let logText = try String(contentsOfFile: logoutLog, encoding: .utf8)
        #expect(logText.contains("auth logout google"))

        // Secondary instance with two keys -> deleting instance clears all prefixed vault entries.
        let secondary = (try await client.call(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = "mpmock"
            $0.displayName = "Google #2"
        }) as VPProviderCreateResponse).provider
        _ = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = secondary.id
            $0.apiKey = "gk-2"
            $0.modelProvider = "google"
        }) as VPProviderUpdateResponse
        _ = try await client.call(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = secondary.id
            $0.apiKey = "ds-2"
            $0.modelProvider = "deepseek"
        }) as VPProviderUpdateResponse
        #expect(try vault.get("\(secondary.id)/GEMINI_API_KEY") == "gk-2")
        #expect(try vault.get("\(secondary.id)/DEEPSEEK_API_KEY") == "ds-2")

        let _: VPEmpty = try await client.call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = secondary.id })
        #expect(try vault.get("\(secondary.id)/GEMINI_API_KEY") == nil)
        #expect(try vault.get("\(secondary.id)/DEEPSEEK_API_KEY") == nil)
    }
}
