import Foundation
import Testing
@testable import VeilEngine
@testable import VeilHostServices
@testable import VeilProviders

@Suite struct CloudAuthTests {
    @Test func cloudCredentialsProjectEnvironmentVariablesAndCleanUpSecret() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try EngineStore(path: dir.appendingPathComponent("host.sqlite").path)
        let vault = InMemorySecretVault()
        let drivers = DriverRegistry([ClaudeDriver(), CodexDriver()])
        let env = AgentEnvironment(data: dir, base: { [
            "HOME": dir.path,
            "PATH": "/usr/bin:/bin",
            "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/gcp-sa.json",
        ] })
        let library = try AgentLibrary(store: store, environment: env, drivers: drivers, apiKeys: vault)

        let claudeID = InstanceID("pin_claude_cloud")
        var claudeRecord = InstanceRecord(id: claudeID, driver: "claude", authMode: .cloudProvider,
                                          state: .ready, capabilities: ClaudeDriver.capabilities, models: [])
        claudeRecord.cloudProvider = "bedrock"

        try await library.setCloudConfig(
            .init(provider: "bedrock", region: "us-west-2", projectID: "", awsProfile: "dev-sso", endpoint: ""),
            secret: nil,
            for: claudeID
        )
        let bedrockEnv = try await library.variables(claudeRecord)
        #expect(bedrockEnv["CLAUDE_CODE_USE_BEDROCK"] == "1")
        #expect(bedrockEnv["AWS_REGION"] == "us-west-2")
        #expect(bedrockEnv["AWS_DEFAULT_REGION"] == "us-west-2")
        #expect(bedrockEnv["AWS_PROFILE"] == "dev-sso")

        claudeRecord.cloudProvider = "vertex"
        try await library.setCloudConfig(
            .init(provider: "vertex", region: "us-east5", projectID: "veil-proj", awsProfile: "", endpoint: ""),
            secret: nil,
            for: claudeID
        )
        let vertexEnv = try await library.variables(claudeRecord)
        #expect(vertexEnv["CLAUDE_CODE_USE_VERTEX"] == "1")
        #expect(vertexEnv["CLOUD_ML_REGION"] == "us-east5")
        #expect(vertexEnv["ANTHROPIC_VERTEX_PROJECT_ID"] == "veil-proj")
        #expect(vertexEnv["GOOGLE_CLOUD_PROJECT"] == "veil-proj")
        #expect(vertexEnv["GOOGLE_APPLICATION_CREDENTIALS"] == "/tmp/gcp-sa.json")

        let codexID = InstanceID("pin_codex_cloud")
        var codexRecord = InstanceRecord(id: codexID, driver: "codex", authMode: .cloudProvider,
                                         state: .ready, capabilities: CodexDriver.capabilities, models: [])
        codexRecord.cloudProvider = "azure"
        try await library.setCloudConfig(
            .init(provider: "azure", region: "", projectID: "", awsProfile: "", endpoint: "https://veil.openai.azure.com"),
            secret: "az-secret-value",
            for: codexID
        )
        let azureEnv = try await library.variables(codexRecord)
        #expect(azureEnv["AZURE_OPENAI_ENDPOINT"] == "https://veil.openai.azure.com")
        #expect(azureEnv["AZURE_OPENAI_API_KEY"] == "az-secret-value")

        // Ensure Keychain secret is never serialized inside EngineStore settings JSON.
        let persistedState = try store.setting(AgentLibrary.key, as: AgentLibrary.State.self)
        let serialized = try JSONEncoder().encode(persistedState)
        let text = String(decoding: serialized, as: UTF8.self)
        #expect(!text.contains("az-secret-value"))

        try await library.removeCloudConfig(for: codexID)
        let clearedEnv = try await library.variables(codexRecord)
        #expect(clearedEnv["AZURE_OPENAI_API_KEY"] == nil)
        #expect(clearedEnv["AZURE_OPENAI_ENDPOINT"] == nil)
    }
}
