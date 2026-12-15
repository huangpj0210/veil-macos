import Foundation
import Security
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

protocol MCPSecretStore: Sendable {
    func read(_ id: String) throws -> [String: String]
    func add(_ values: [String: String], id: String) throws
    func remove(_ id: String)
}

struct KeychainMCPSecrets: MCPSecretStore {
    private func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.veildawn.veil.mcp",
         kSecAttrAccount as String: id, kSecUseDataProtectionKeychain as String: false]
    }
    func read(_ id: String) throws -> [String: String] {
        var q = query(id), result: CFTypeRef?
        q[kSecReturnData as String] = true
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let values = try? JSONDecoder().decode([String: String].self, from: data)
        else { throw DomainError(VPErrorCode.secretUnavailable) }
        return values
    }
    func add(_ values: [String: String], id: String) throws {
        var q = query(id)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecValueData as String] = try JSONEncoder().encode(values)
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw DomainError(VPErrorCode.secretUnavailable) }
    }
    func remove(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}

/// Serializes library changes across windows. Only the public catalog, version
/// counters and opaque Keychain references are persisted in host.sqlite.
actor AgentLibrary {
    struct CloudCredentialConfig: Codable, Sendable, Equatable {
        var provider: String
        var region: String
        var projectID: String
        var awsProfile: String
        var endpoint: String
    }

    struct State: Codable {
        var catalog = Data()
        var keys: [String: String] = [:]
        var revisions: [String: UInt64] = [:]
        var commands: [String] = []
        var cloudConfigs: [String: CloudCredentialConfig]? = nil
    }
    static let key = "provider.library.v1"
    let environment: AgentEnvironment
    let packages: SkillPackages
    private let store: EngineStore
    private let drivers: DriverRegistry
    private let secrets: any MCPSecretStore
    private let apiKeys: any SecretVault
    private var state: State
    private var catalog: VPAgentLibrary

    init(store: EngineStore, environment: AgentEnvironment, drivers: DriverRegistry = DriverRegistry([]),
         secrets: any MCPSecretStore = KeychainMCPSecrets(),
         apiKeys: any SecretVault = KeychainSecretVault(service: "com.veildawn.veil.provider-api-keys")) throws {
        self.environment = environment
        self.store = store
        self.drivers = drivers
        self.secrets = secrets
        self.apiKeys = apiKeys
        packages = SkillPackages(root: environment.data.appendingPathComponent(DataDirectory.skills))
        let state = try store.setting(Self.key, as: State.self) ?? State()
        self.state = state
        catalog = try VPAgentLibrary(serializedBytes: state.catalog)
    }

    private func isolation(for driver: String) -> AgentIsolation? {
        drivers[driver]?.descriptor.isolation
    }

    func revisions(_ records: [InstanceRecord]) -> [InstanceID: UInt64] {
        Dictionary(uniqueKeysWithValues: records.map { ($0.id, revision($0.id)) })
    }
    func revision(_ id: InstanceID) -> UInt64 { state.revisions[id.rawValue] ?? 0 }

    private func apiKeyEntryName(for id: InstanceID, environmentVariable: String? = nil) -> String {
        environmentVariable.map { "\(id.rawValue)/\($0)" } ?? id.rawValue
    }

    func setAPIKey(_ value: String, for id: InstanceID, environmentVariable: String? = nil) throws {
        try apiKeys.set(apiKeyEntryName(for: id, environmentVariable: environmentVariable), value: value)
    }

    func removeAPIKey(for id: InstanceID, environmentVariable: String? = nil) throws {
        try apiKeys.delete(apiKeyEntryName(for: id, environmentVariable: environmentVariable))
    }

    func hasAPIKey(for id: InstanceID, environmentVariable: String? = nil) -> Bool {
        (try? apiKeys.get(apiKeyEntryName(for: id, environmentVariable: environmentVariable)))?.isEmpty == false
    }

    func setCloudConfig(_ config: CloudCredentialConfig, secret: String?, for id: InstanceID) throws {
        var next = state
        var configs = next.cloudConfigs ?? [:]
        configs[id.rawValue] = config
        next.cloudConfigs = configs
        try store.setSetting(Self.key, next)
        state = next
        let secretKey = "\(id.rawValue)/cloud_secret"
        if let secret, !secret.isEmpty {
            try apiKeys.set(secretKey, value: secret)
        } else if secret == "" {
            try? apiKeys.delete(secretKey)
        }
    }

    func removeCloudConfig(for id: InstanceID) throws {
        var next = state
        next.cloudConfigs?.removeValue(forKey: id.rawValue)
        try store.setSetting(Self.key, next)
        state = next
        try? apiKeys.delete("\(id.rawValue)/cloud_secret")
    }

    func cloudConfig(for id: InstanceID) -> CloudCredentialConfig? {
        state.cloudConfigs?[id.rawValue]
    }

    /// A login or preferences terminal can change native state without
    /// changing any of the public library entries.
    func invalidate(_ id: InstanceID) throws -> UInt64 {
        var next = state, lib = catalog
        lib.revision += 1
        next.revisions[id.rawValue] = lib.revision
        next.catalog = try lib.serializedData()
        try store.setSetting(Self.key, next)
        state = next
        catalog = lib
        return lib.revision
    }

    func removeInstance(_ id: InstanceID) throws {
        let raw = id.rawValue
        var next = state, lib = catalog
        var changed = next.revisions.removeValue(forKey: raw) != nil
        if next.cloudConfigs?.removeValue(forKey: raw) != nil {
            changed = true
        }
        if lib.environments.contains(where: { $0.instanceID == raw }) {
            lib.environments.removeAll { $0.instanceID == raw }
            changed = true
        }
        for index in lib.skills.indices where lib.skills[index].excludedInstances.contains(raw) {
            lib.skills[index].excludedInstances.removeAll { $0 == raw }
            changed = true
        }
        for index in lib.servers.indices where lib.servers[index].excludedInstances.contains(raw) {
            lib.servers[index].excludedInstances.removeAll { $0 == raw }
            changed = true
        }
        for index in lib.builtinPolicies.indices where lib.builtinPolicies[index].excludedInstances.contains(raw) {
            lib.builtinPolicies[index].excludedInstances.removeAll { $0 == raw }
            changed = true
        }
        lib.builtinPolicies.removeAll { Self.isDefaultBuiltinPolicy($0) }
        if changed {
            lib.revision += 1
            next.catalog = try lib.serializedData()
            try store.setSetting(Self.key, next)
            state = next
            catalog = lib
        }
        environment.remove(id)
        try? apiKeys.delete(id.rawValue)
        let prefix = "\(id.rawValue)/"
        if let names = try? apiKeys.listNames() {
            for name in names where name.hasPrefix(prefix) {
                try? apiKeys.delete(name)
            }
        }
    }

    func removeProject(_ id: ProjectID) throws {
        let raw = id.rawValue
        var next = state, lib = catalog
        var changed = false
        for index in lib.skills.indices where lib.skills[index].projectOverrides.removeValue(forKey: raw) != nil {
            changed = true
        }
        for index in lib.servers.indices where lib.servers[index].projectOverrides.removeValue(forKey: raw) != nil {
            changed = true
        }
        for index in lib.builtinPolicies.indices where lib.builtinPolicies[index].projectOverrides.removeValue(forKey: raw) != nil {
            changed = true
        }
        lib.builtinPolicies.removeAll { Self.isDefaultBuiltinPolicy($0) }
        guard changed else { return }
        lib.revision += 1
        for instanceID in next.revisions.keys {
            next.revisions[instanceID] = lib.revision
        }
        next.catalog = try lib.serializedData()
        try store.setSetting(Self.key, next)
        state = next
        catalog = lib
    }

    /// The executable may have been replaced after the last passive probe.
    /// Recheck at process boundaries, before releasing any MCP secrets.
    func verifyInstallation(_ record: InstanceRecord) async throws {
        guard let driver = drivers[record.driver], let profile = driver.descriptor.isolation else { return }
        guard let path = record.executablePath, profile.supports(record.version) else {
            throw DomainError(VPErrorCode.isolationUnsupported)
        }
        let env = try variables(record)
        try await driver.verifyInstallation(ProbeContext(instanceID: record.id, environment: env, executablePath: path),
                                            isolation: profile)
    }

    private func settings(_ record: InstanceRecord) -> VPAgentEnvironment {
        let id = record.id.rawValue
        var row = catalog.environments.first { $0.instanceID == id } ?? VPAgentEnvironment()
        row.instanceID = id
        row.home = environment.home(record.id).path
        if let profile = isolation(for: record.driver), profile.supports(record.version),
           record.error?.code != VPErrorCode.isolationFailed {
            row.isolated = true
            row.skills = !profile.skillDirectory.isEmpty
            row.http = profile.http
            row.stdio = profile.stdio
        } else {
            row.reason = record.error?.code ?? VPErrorCode.isolationUnsupported
        }
        return row
    }

    func list(_ records: [InstanceRecord]) -> VPAgentLibrary {
        var result = catalog
        result.environments = records.filter { isolation(for: $0.driver) != nil }
            .sorted { $0.id < $1.id }.map(settings)
        return result
    }

    private func isEnabled(_ skill: VPSkill, forProject projectID: ProjectID?) -> Bool {
        if let pid = projectID?.rawValue, let override = skill.projectOverrides[pid] { return override }
        return skill.enabled
    }

    private func isEnabled(_ server: VPMcpServer, forProject projectID: ProjectID?) -> Bool {
        if let pid = projectID?.rawValue, let override = server.projectOverrides[pid] { return override }
        return server.enabled
    }

    private static func isDefaultBuiltinPolicy(_ policy: VPBuiltinMcpPolicy) -> Bool {
        policy.enabled && policy.excludedInstances.isEmpty && policy.projectOverrides.isEmpty
    }

    private func builtinPolicy(for group: VPBuiltinMcpGroup, in data: VPAgentLibrary? = nil) -> VPBuiltinMcpPolicy {
        let source = data ?? catalog
        if let existing = source.builtinPolicies.first(where: { $0.groupID == group.rawValue }) {
            return existing
        }
        return .with {
            $0.groupID = group.rawValue
            $0.enabled = true
        }
    }

    private func isEnabled(_ policy: VPBuiltinMcpPolicy, forProject projectID: ProjectID?) -> Bool {
        if let pid = projectID?.rawValue, let override = policy.projectOverrides[pid] { return override }
        return policy.enabled
    }

    private func isActiveAnywhere(_ policy: VPBuiltinMcpPolicy) -> Bool {
        policy.enabled || policy.projectOverrides.values.contains(true)
    }

    func disabledBuiltinGroups(for record: InstanceRecord, projectID: ProjectID? = nil) -> Set<VPBuiltinMcpGroup> {
        let instanceID = record.id.rawValue
        var disabled: Set<VPBuiltinMcpGroup> = []
        for group in VPBuiltinMcpGroup.allCases {
            let policy = builtinPolicy(for: group)
            if !isEnabled(policy, forProject: projectID) || policy.excludedInstances.contains(instanceID) {
                disabled.insert(group)
            }
        }
        return disabled
    }

    private func isActiveAnywhere(_ skill: VPSkill) -> Bool {
        skill.enabled || skill.projectOverrides.values.contains(true)
    }

    private func isActiveAnywhere(_ server: VPMcpServer) -> Bool {
        server.enabled || server.projectOverrides.values.contains(true)
    }

    func variables(_ record: InstanceRecord, projectID: ProjectID? = nil, projectSkills: Bool = false) throws -> [String: String] {
        let row = settings(record)
        let profile = isolation(for: record.driver)
        var env = try environment.make(record, isolation: profile, grants: row)
        if record.authMode == .cloudProvider, let cloud = state.cloudConfigs?[record.id.rawValue] {
            if let flags = drivers[record.driver]?.descriptor.cloudProviderSupport?.environmentFlags[cloud.provider] {
                for (k, v) in flags { env[k] = v }
            }
            let baseEnv = environment.base()
            let realHome = baseEnv["HOME"] ?? NSHomeDirectory()
            switch cloud.provider {
            case "bedrock":
                if !cloud.region.isEmpty {
                    env["AWS_REGION"] = cloud.region
                    env["AWS_DEFAULT_REGION"] = cloud.region
                }
                if !cloud.awsProfile.isEmpty {
                    env["AWS_PROFILE"] = cloud.awsProfile
                }
                let defaultCreds = (realHome as NSString).appendingPathComponent(".aws/credentials")
                if let explicit = baseEnv["AWS_SHARED_CREDENTIALS_FILE"], !explicit.isEmpty {
                    env["AWS_SHARED_CREDENTIALS_FILE"] = explicit
                } else if FileManager.default.fileExists(atPath: defaultCreds) {
                    env["AWS_SHARED_CREDENTIALS_FILE"] = defaultCreds
                }
                let defaultConfig = (realHome as NSString).appendingPathComponent(".aws/config")
                if let explicit = baseEnv["AWS_CONFIG_FILE"], !explicit.isEmpty {
                    env["AWS_CONFIG_FILE"] = explicit
                } else if FileManager.default.fileExists(atPath: defaultConfig) {
                    env["AWS_CONFIG_FILE"] = defaultConfig
                }
            case "vertex":
                if !cloud.region.isEmpty {
                    env["CLOUD_ML_REGION"] = cloud.region
                }
                if !cloud.projectID.isEmpty {
                    env["ANTHROPIC_VERTEX_PROJECT_ID"] = cloud.projectID
                    env["GOOGLE_CLOUD_PROJECT"] = cloud.projectID
                }
                if let gac = baseEnv["GOOGLE_APPLICATION_CREDENTIALS"], !gac.isEmpty {
                    env["GOOGLE_APPLICATION_CREDENTIALS"] = gac
                }
            case "azure":
                if !cloud.endpoint.isEmpty {
                    env["AZURE_OPENAI_ENDPOINT"] = cloud.endpoint
                }
                if let secret = try? apiKeys.get("\(record.id.rawValue)/cloud_secret"), !secret.isEmpty {
                    env["AZURE_OPENAI_API_KEY"] = secret
                }
            default:
                break
            }
        } else {
            switch drivers[record.driver]?.descriptor.apiKeySupport {
            case let .environmentVariable(varName):
                if let key = try apiKeys.get(apiKeyEntryName(for: record.id)), !key.isEmpty {
                    env[varName] = key
                }
            case let .modelProviders(environmentVariables, _):
                let prefix = "\(record.id.rawValue)/"
                let allowed = Set(environmentVariables.values)
                for name in try apiKeys.listNames() where name.hasPrefix(prefix) {
                    let varName = String(name.dropFirst(prefix.count))
                    guard allowed.contains(varName), let key = try apiKeys.get(name), !key.isEmpty else { continue }
                    env[varName] = key
                }
            case .vendorCLILogin, nil:
                break
            }
        }
        if projectSkills, let profile {
            guard row.isolated else { throw DomainError(VPErrorCode.isolationUnsupported) }
            let active = catalog.skills.filter { isEnabled($0, forProject: projectID) && !$0.excludedInstances.contains(row.instanceID) }
            try packages.project(active, into: environment.home(record.id).appendingPathComponent(profile.skillDirectory))
        }
        return env
    }

    /// Isolated environment for host-executed shell commands (`veil_wait_start`,
    /// `veil_window_run`, `veil_secret_exec`). Never injects provider API keys.
    func shellVariables(for record: InstanceRecord?) throws -> [String: String] {
        if let record {
            let row = settings(record)
            let profile = isolation(for: record.driver)
            return try environment.make(record, isolation: profile, grants: row)
        }
        let fallback = InstanceRecord(id: InstanceID("ins_hostshell"), driver: "host", authMode: .vendorCLI,
                                      state: .ready, capabilities: Capabilities(), models: [], createdAt: .distantPast)
        return try environment.make(fallback, isolation: nil, grants: .init())
    }

    func launch(_ record: InstanceRecord, projectID: ProjectID? = nil, includeServers: Bool = true) throws -> (environment: [String: String], revision: UInt64, servers: [SessionMCPServer]) {
        let env = try variables(record, projectID: projectID, projectSkills: true)
        if !includeServers { return (env, revision(record.id), []) }
        let row = settings(record)
        let active = catalog.servers.filter {
            isEnabled($0, forProject: projectID) && !$0.excludedInstances.contains(row.instanceID) && $0.compatID.isEmpty && ($0.url.isEmpty ? row.stdio : row.http)
        }
        return (env, revision(record.id), try active.map(resolve))
    }

    func compatServers(for record: InstanceRecord, projectID: ProjectID? = nil) throws -> [CompatServerSpec] {
        let row = settings(record)
        guard row.stdio || row.http else { return [] }
        let active = catalog.servers.filter {
            isEnabled($0, forProject: projectID) && !$0.excludedInstances.contains(row.instanceID) && !$0.compatID.isEmpty
        }
        return try active.map(resolveCompat)
    }

    func preview(_ id: String) throws -> VPSkillPreview {
        guard catalog.skills.contains(where: { $0.id == id }) else { throw DomainError(VPErrorCode.invalidSkill) }
        let markdown = try packages.markdown(id)
        return .with { $0.markdown = markdown }
    }

    func test(_ id: String, mcp: HostMCPServer? = nil, observer: any ProcessObserver) async throws -> VPMcpTestResult {
        guard let server = catalog.servers.first(where: { $0.id == id }) else { throw DomainError(VPErrorCode.invalidServer) }
        if !server.compatID.isEmpty {
            guard let mcp else { throw DomainError(VPErrorCode.mcpConnection) }
            let spec = try resolveCompat(server)
            let endpoint = try mcp.issueCompat(spec, thread: nil)
            defer { mcp.revoke(endpoint.token) }
            do {
                let names = try await MCPConnectionTest.tools(endpoint.httpServer(name: server.name), environment: [:], observer: observer)
                return .with { $0.tools = names }
            } catch { throw DomainError(VPErrorCode.mcpConnection) }
        }
        let resolved = try resolve(server)
        let root = environment.data.appendingPathComponent("run/mcp-test/" + UUID().uuidString)
        try AgentEnvironment.directory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = ["PATH": AgentEnvironment.searchPath(environment.base()), "HOME": root.path, "TMPDIR": root.path + "/"]
        do {
            let names = try await MCPConnectionTest.tools(resolved, environment: env, observer: observer)
            return .with { $0.tools = names }
        } catch { throw DomainError(VPErrorCode.mcpConnection) }
    }

    private func resolve(_ server: VPMcpServer) throws -> SessionMCPServer {
        let fields = try state.keys[server.id].map(secrets.read) ?? [:]
        guard Set(server.secretKeys) == Set(fields.keys) else { throw DomainError(VPErrorCode.secretUnavailable) }
        let transport: SessionMCPServer.Transport = server.url.isEmpty
            ? .stdio(command: server.command, arguments: server.arguments, environment: fields)
            : .http(url: server.url, headers: fields)
        return SessionMCPServer(name: server.name, transport: transport)
    }

    private func resolveCompat(_ server: VPMcpServer) throws -> CompatServerSpec {
        let fields = try state.keys[server.id].map(secrets.read) ?? [:]
        guard Set(server.secretKeys) == Set(fields.keys) else { throw DomainError(VPErrorCode.secretUnavailable) }
        return CompatServerSpec(id: server.id, name: server.name, compatID: server.compatID, options: server.compatOptions, secrets: fields)
    }

    private func validated(_ input: VPMcpServer, old: VPMcpServer?, values: [String: String]) throws -> [String: String] {
        let invalid = DomainError(VPErrorCode.invalidServer)
        let transportCount = [!input.command.isEmpty, !input.url.isEmpty, !input.compatID.isEmpty].filter { $0 }.count
        guard input.name.wholeMatch(of: /[a-zA-Z0-9_-]{1,64}/) != nil, input.name.lowercased() != McpEndpoint.serverName,
              !catalog.servers.contains(where: { $0.id != input.id && $0.name.lowercased() == input.name.lowercased() }),
              transportCount == 1,
              input.arguments.count <= 128, input.arguments.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 8192 }),
              !input.command.contains("\0"), input.command == input.command.trimmingCharacters(in: .whitespacesAndNewlines),
              input.secretKeys.count <= 100, Set(input.secretKeys).isSuperset(of: values.keys)
        else { throw invalid }
        if !input.compatID.isEmpty {
            guard input.arguments.isEmpty,
                  MCPCompatCatalog.validate(compatID: input.compatID, options: input.compatOptions, secretKeys: input.secretKeys) else {
                throw invalid
            }
        } else if input.url.isEmpty {
            guard input.compatOptions.isEmpty,
                  input.command.hasPrefix("/") || input.command.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.+-]*/) != nil,
                  input.command.rangeOfCharacter(from: .newlines) == nil,
                  input.arguments.allSatisfy({ argument in
                      argument.lowercased().firstMatch(of: /(^|\s)(--?)?(api[-_]?key|access[-_]?token|token|password|secret|authorization)([\s=:]|$)/) == nil
                  }) else { throw invalid }
        } else {
            guard input.compatOptions.isEmpty,
                  input.arguments.isEmpty, let components = URLComponents(string: input.url),
                  let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
                  components.fragment == nil, components.query == nil,
                  components.scheme == "https" || (components.scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].contains(host)),
                  Set(input.secretKeys.map { $0.lowercased() }).count == input.secretKeys.count
            else { throw invalid }
        }
        var result = values
        if !Set(input.secretKeys).isSubset(of: values.keys) {
            // Never redirect an already-saved credential to a different recipient.
            guard let old, old.url == input.url, old.command == input.command, old.arguments == input.arguments,
                  old.compatID == input.compatID, old.compatOptions == input.compatOptions,
                  let id = state.keys[input.id] else { throw invalid }
            let previous = try secrets.read(id)
            for key in input.secretKeys where result[key] == nil { result[key] = previous[key] }
        }
        for key in input.secretKeys {
            guard let value = result[key], !value.contains("\0") else { throw invalid }
            if !input.compatID.isEmpty {
                guard key.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil,
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !value.contains("\r"), !value.contains("\n") else { throw invalid }
            } else if input.url.isEmpty {
                guard key.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil else { throw invalid }
            } else {
                guard key.wholeMatch(of: /[A-Za-z_0-9-]+/) != nil, !value.contains("\r"), !value.contains("\n"),
                      !["host", "content-length", "connection", "transfer-encoding", "mcp-session-id"].contains(key.lowercased()) else { throw invalid }
            }
        }
        return result
    }

    func change(_ op: VPOperation, request r: VPLibraryRequest, records: [InstanceRecord],
                knownProjects: Set<String>? = nil, command: String) throws -> VPAgentLibrary {
        if state.commands.contains(command) { return list(records) }
        guard r.revision == catalog.revision else { throw DomainError(VPErrorCode.libraryConflict) }
        var next = state, lib = catalog
        var newPackage: String?, oldPackage: String?, newKey: String?, oldKey: String?
        var committed = false
        defer {
            if let id = committed ? oldPackage : newPackage { try? FileManager.default.removeItem(at: packages.root.appendingPathComponent(id)) }
            if let id = committed ? oldKey : newKey { secrets.remove(id) }
        }
        let profiles = Dictionary(uniqueKeysWithValues: records.compactMap { record in
            isolation(for: record.driver).map { (record.id.rawValue, $0) }
        })
        let ids = Set(profiles.keys)
        func validOverrides(_ overrides: [String: Bool]) -> Bool {
            overrides.keys.allSatisfy { !$0.isEmpty && (knownProjects?.contains($0) ?? true) }
        }
        var affected = ids
        switch op {
        case .environmentPut:
            let row = r.environment
            guard ids.contains(row.instanceID) else { throw DomainError(VPErrorCode.providerNotFound) }
            lib.environments.removeAll { $0.instanceID == row.instanceID }
            lib.environments.append(.with {
                $0.instanceID = row.instanceID; $0.gitConfig = row.gitConfig; $0.sshAgent = row.sshAgent; $0.npmConfig = row.npmConfig
            })
            affected = [row.instanceID]
        case .skillPut, .skillDelete:
            let old = lib.skills.first { $0.id == r.id }
            guard (old != nil || (op == .skillPut && r.id.isEmpty && !r.importPath.isEmpty && !r.refreshFromSource)),
                  ids.isSuperset(of: r.skill.excludedInstances) else { throw DomainError(VPErrorCode.invalidSkill) }
            lib.skills.removeAll { $0.id == r.id }
            if op == .skillDelete {
                oldPackage = old?.id
            } else if r.refreshFromSource {
                guard r.importPath.isEmpty, let old, !old.sourcePath.isEmpty, validOverrides(old.projectOverrides) else {
                    throw DomainError(VPErrorCode.invalidSkill)
                }
                let id = UUID().uuidString
                var item = try packages.importPackage(old.sourcePath, id: id)
                newPackage = id
                guard !lib.skills.contains(where: { $0.name.lowercased() == item.name.lowercased() }) else { throw DomainError(VPErrorCode.invalidSkill) }
                item.enabled = old.enabled
                item.excludedInstances = old.excludedInstances
                item.projectOverrides = old.projectOverrides
                oldPackage = old.id
                lib.skills.append(item)
            } else if !r.importPath.isEmpty {
                let id = UUID().uuidString
                var item = try packages.importPackage(r.importPath, id: id)
                newPackage = id
                guard !lib.skills.contains(where: { $0.name.lowercased() == item.name.lowercased() }) else { throw DomainError(VPErrorCode.invalidSkill) }
                if let old {
                    item.enabled = old.enabled
                    item.excludedInstances = old.excludedInstances
                    item.projectOverrides = old.projectOverrides
                    oldPackage = old.id
                }
                lib.skills.append(item)
            } else if var item = old {
                guard validOverrides(r.skill.projectOverrides) else { throw DomainError(VPErrorCode.invalidSkill) }
                item.enabled = r.skill.enabled
                item.excludedInstances = r.skill.excludedInstances
                item.projectOverrides = r.skill.projectOverrides
                lib.skills.append(item)
            }
        case .mcpPut, .mcpDelete:
            let old = lib.servers.first { $0.id == r.id }
            guard (old != nil || (op == .mcpPut && r.id.isEmpty)),
                  ids.isSuperset(of: r.server.excludedInstances),
                  (op == .mcpDelete || validOverrides(r.server.projectOverrides)) else {
                throw DomainError(VPErrorCode.invalidServer)
            }
            lib.servers.removeAll { $0.id == r.id }
            oldKey = next.keys.removeValue(forKey: r.id)
            if op == .mcpPut {
                var item = VPMcpServer()
                item.id = old?.id ?? UUID().uuidString
                item.name = r.server.name; item.command = r.server.command; item.arguments = r.server.arguments
                item.url = r.server.url; item.secretKeys = r.server.secretKeys.sorted(); item.enabled = r.server.enabled
                item.excludedInstances = r.server.excludedInstances
                item.compatID = r.server.compatID; item.compatOptions = r.server.compatOptions
                item.projectOverrides = r.server.projectOverrides
                if r.secrets.isEmpty, let old, item.secretKeys == old.secretKeys,
                   item.command == old.command, item.arguments == old.arguments, item.url == old.url, item.name == old.name,
                   item.compatID == old.compatID, item.compatOptions == old.compatOptions {
                    next.keys[item.id] = oldKey
                    oldKey = nil
                } else {
                    let fields = try validated(item, old: old, values: r.secrets)
                    if !fields.isEmpty {
                        let id = UUID().uuidString
                        try secrets.add(fields, id: id)
                        newKey = id
                        next.keys[item.id] = id
                    }
                }
                lib.servers.append(item)
            }
        case .mcpBuiltinPut:
            let incoming = r.builtinPolicy
            guard VPBuiltinMcpGroup(rawValue: incoming.groupID) != nil,
                  ids.isSuperset(of: incoming.excludedInstances),
                  validOverrides(incoming.projectOverrides) else {
                throw DomainError(VPErrorCode.invalidServer)
            }
            lib.builtinPolicies.removeAll { $0.groupID == incoming.groupID }
            let normalized = VPBuiltinMcpPolicy.with {
                $0.groupID = incoming.groupID
                $0.enabled = incoming.enabled
                $0.excludedInstances = Array(Set(incoming.excludedInstances)).sorted()
                $0.projectOverrides = incoming.projectOverrides
            }
            if !Self.isDefaultBuiltinPolicy(normalized) {
                lib.builtinPolicies.append(normalized)
            }
            lib.builtinPolicies.sort { $0.groupID < $1.groupID }
        default: throw DomainError(VPErrorCode.protocolUnknownOp)
        }
        lib.revision += 1
        for id in affected {
            guard let profile = profiles[id] else { continue }
            func applies(_ server: VPMcpServer) -> Bool {
                let transportSupported = !server.compatID.isEmpty ? (profile.stdio || profile.http) : (server.url.isEmpty ? profile.stdio : profile.http)
                return isActiveAnywhere(server) && !server.excludedInstances.contains(id) && transportSupported
            }
            func effective(_ data: VPAgentLibrary) -> ([VPSkill], [VPMcpServer], [VPBuiltinMcpPolicy]) {
                let skills = data.skills.filter { isActiveAnywhere($0) && !$0.excludedInstances.contains(id) }.map {
                    var v = $0; v.excludedInstances = []; return v
                }.sorted { $0.id < $1.id }
                let servers = data.servers.filter(applies).map {
                    var v = $0; v.excludedInstances = []; return v
                }.sorted { $0.id < $1.id }
                let builtins = VPBuiltinMcpGroup.allCases.compactMap { group -> VPBuiltinMcpPolicy? in
                    let policy = builtinPolicy(for: group, in: data)
                    guard isActiveAnywhere(policy), !policy.excludedInstances.contains(id) else { return nil }
                    var v = policy; v.excludedInstances = []; return v
                }
                return (skills, servers, builtins)
            }
            if op == .environmentPut || effective(lib) != effective(catalog) ||
                (newKey != nil && lib.servers.contains(where: { $0.id == r.id && applies($0) })) {
                next.revisions[id] = lib.revision
            }
        }
        lib.skills.sort { $0.name < $1.name }
        lib.servers.sort { $0.name < $1.name }
        next.catalog = try lib.serializedData()
        next.commands = Array((state.commands + [command]).suffix(128))
        try store.setSetting(Self.key, next)
        state = next; catalog = lib
        committed = true
        return list(records)
    }
}
