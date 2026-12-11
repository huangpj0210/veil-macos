import Darwin
import Foundation
import Security
import VeilEngine
import VeilProtocol

/// The standalone CLI handles its own OAuth and entitlement resolution. Its
/// supported account families come from the public app resources. A listed
/// model is a candidate for that login, never proof of an active subscription.
struct ZCodePlanCatalog: Sendable {
    private(set) var models: [ModelInfo]
    private let references: [JSONValue]

    init(_ manifest: JSONValue) {
        let config = manifest["config"]
        let rules = config?["providerConfigRules"]?["providerRules"]?.array ?? []
        let effortRules = ZCodeEffortRules(config?["modelConfigRules"])
        let enabled = config?["modelConfigRules"]?["builtinProviderModelRules"]?.array ?? []
        var disabled = Set<String>()
        for row in enabled where row["config"]?["enabled"]?.bool == false {
            if let provider = row["providerId"]?.string, let model = row["modelId"]?.string {
                disabled.insert(provider + "/" + model)
            }
        }
        var candidates: [ModelInfo] = [], refs: [JSONValue] = []
        var seen = Set<String>()
        for rule in rules {
            guard let provider = rule["providerId"]?.string, !provider.isEmpty, !provider.contains("/"),
                  let settings = rule["config"] else { continue }
            let access = settings["access"]
            for value in settings["builtinModelIds"]?.array ?? [] {
                guard let model = value.string, !model.isEmpty else { continue }
                let id = provider + "/" + model
                guard seen.insert(id).inserted else { continue }
                refs.append(["providerId": .string(provider), "modelId": .string(model), "config": ["enabled": false]])
                guard !disabled.contains(id), rule["enabled"]?.bool != false, settings["visibility"]?.string != "hidden",
                      settings["executionOnly"]?.bool != true, access?["type"]?.string == "zhipu-account",
                      access?["mode"]?.string == "individual-coding-plan",
                      let family = access?["accountType"]?.string, ["bigmodel", "zai"].contains(family) else { continue }
                let label = rule["providerName"]?.string?.components(separatedBy: " Individual Coding Plan").first
                let name = label.flatMap { $0.isEmpty ? nil : $0 } ?? family
                let levels = effortRules.levels(for: model, provider: rule)
                // 0.18.4 completeNewModelSelection uses the last declared level.
                var info = ModelInfo(id: id, displayName: "\(model) · \(name)", efforts: levels, defaultEffort: levels.last,
                                     providerID: provider, providerName: name)
                info.promptLoginTarget = family
                info.sessionBinding = .perModelAndEffort
                info.supportsExternalMCP = false
                info.supportsInteractiveApproval = false
                candidates.append(info)
            }
        }
        models = candidates
        references = refs
    }

    var targets: [String: String] {
        var names: [String: String] = [:]
        for model in models {
            if let target = model.promptLoginTarget { names[target] = model.providerName ?? target }
        }
        return names
    }

    /// A successful local login identifies the account family only. The
    /// official CLI rechecks entitlement on every actual request.
    func activated(in environment: [String: String]) -> Self? {
        guard let target = ZCodeStandalone.loginTarget(in: environment) else { return nil }
        var catalog = self
        catalog.models.removeAll { $0.promptLoginTarget != target }
        return catalog.models.isEmpty ? nil : catalog
    }

    /// Native entries take priority if a newer app-server gains account support.
    func merging(_ native: [ModelInfo]) -> [ModelInfo] {
        let ids = Set(native.map(\.id))
        var extra = models.filter { !ids.contains($0.id) }
        if native.isEmpty, !extra.isEmpty { extra[0].isDefault = true }
        return extra + native
    }

    /// When the preferred model is invalid the CLI selects the first enabled
    /// entry. Disable every other built-in model for this invocation. No account
    /// access, endpoints, personal settings or credentials are supplied here.
    func configuration(for id: String?, effort: String? = nil) throws -> Data {
        var config: [String: JSONValue] = ["providerConfigRules": ["providerRules": []]]
        var disabled: [JSONValue] = []
        if let id {
            guard let model = models.first(where: { $0.id == id }) else { throw Self.unavailable }
            let level = effort.flatMap { $0.isEmpty ? nil : $0 } ?? model.defaultEffort
            if let level, !model.efforts.contains(level) { throw Self.invalidEffort }
            let ref = ZCodeMapping.modelRef(id, effort: level)
            config["defaultModelSelection"] = level == nil ? .object((ref.object ?? [:]).filter { $0.key != "options" }) : ref
            disabled = references.filter { $0["providerId"] != ref["providerId"] || $0["modelId"] != ref["modelId"] }
        }
        config["modelConfigRules"] = ["providerModelRules": .array(disabled), "manualProviderModelRules": []]
        return try JSONValue.object(["schemaVersion": 1, "config": .object(config)]).serialized()
    }

    static var unavailable: ProviderFailure { ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "zcode"]) }
    static var invalidEffort: ProviderFailure { ProviderFailure(VPErrorCode.providerInvalidEffort, ["driver": "zcode"]) }
}

/// ZCode's built-in ModelConfigRules overlay in file order within each layer.
/// Read just the option values. In particular a later request mapping without
/// values must not erase the model's list. Never evaluate mapping expressions.
private struct ZCodeEffortRules {
    private let layers: [(String, [JSONValue])]

    init(_ config: JSONValue?) {
        layers = ["modelRules", "modelApiRules", "providerSiteRules", "templateModelRules", "builtinProviderModelRules"].map { key in
            (key, (config?[key]?.array ?? []).filter { row in
                let specs = row["config"]?["optionSpecs"]
                let level = specs?["reasoningLevel"]
                return specs == .null || level == .null || level?["values"] != nil
            })
        }
    }

    func levels(for model: String, provider: JSONValue) -> [String] {
        let api = provider["config"]?["api"]
        let endpoint = api?["baseUrl"]?.string.flatMap(Self.normalizedEndpoint)
        var result: [String] = []
        for (layer, rules) in layers {
            for rule in rules {
                switch layer {
                case "builtinProviderModelRules":
                    guard rule["providerId"] == provider["providerId"], rule["modelId"]?.string == model else { continue }
                case "templateModelRules":
                    guard let template = provider["templateId"]?.string, rule["templateId"]?.string == template,
                          rule["modelId"]?.string == model else { continue }
                default:
                    guard Self.matches(rule["modelMatch"], model, ignoreCase: true) else { continue }
                    if layer == "modelApiRules" || rule["apiTypeMatch"] != nil {
                        guard Self.matches(rule["apiTypeMatch"], api?["type"]?.string) else { continue }
                    }
                    if layer == "providerSiteRules" && !Self.matches(rule["baseUrlMatch"], endpoint) { continue }
                }
                let values = rule["config"]?["optionSpecs"]?["reasoningLevel"]?["values"]?.array ?? []
                let levels = values.compactMap(\.string)
                guard levels.count == values.count, Set(levels).count == levels.count,
                      levels.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                else { return [] }
                result = levels
            }
        }
        return result
    }

    private static func matches(_ pattern: JSONValue?, _ text: String?, ignoreCase: Bool = false) -> Bool {
        guard let pattern = pattern?.string, let text,
              let regex = try? NSRegularExpression(pattern: "\\A(?:\(pattern))\\z", options: ignoreCase ? [.caseInsensitive] : [])
        else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func normalizedEndpoint(_ url: String) -> String? {
        guard var parts = URLComponents(string: url), let host = parts.host else { return nil }
        parts.host = host.lowercased()
        parts.scheme = parts.scheme?.lowercased()
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        return parts.string
    }
}

extension ZCodeDriver.Installation {
    var standaloneCatalog: ZCodePlanCatalog? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: providerConfig)),
              let manifest = try? JSONValue.parse(data) else { return nil }
        let catalog = ZCodePlanCatalog(manifest)
        return catalog.models.isEmpty ? nil : catalog
    }
}

/// Launch the installed CLI in its own instance. ZCode's managed-store
/// option takes a file path. Only the official CLI opens the file for reading.
/// Its contents are random encryption material, unrelated to the user's
/// subscription. All login and request credentials remain vendor-owned.
public final class ZCodeStandalone: Sendable {
    public let cli: String
    public let environment: [String: String]
    private let root: URL

    /// Validate the original instance environment before any vendor process
    /// starts. A project or a symlink must not redirect the personal registry.
    static func isIsolated(_ env: [String: String], for instance: InstanceID) -> Bool {
        guard env["VEIL_AGENT_INSTANCE"] == instance.rawValue,
              let home = env["HOME"], let receipt = receipt(env),
              env["ZCODE_CREDENTIALS_FILE"] == "",
              env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"] == home + "/.zcode/v2/provider_config.json" else { return false }
        let file = URL(fileURLWithPath: home).appendingPathComponent(".zcode/v2/provider_config.json")
        for directory in [file.deletingLastPathComponent(), receipt.deletingLastPathComponent()] {
            guard directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else { return false }
        }
        var info = stat()
        if lstat(file.path, &info) != 0 { return errno == ENOENT }
        return info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1
    }

    /// Record only which manifest command completed, never its output or
    /// anything in the vendor's storage. No fallback to the shell's home.
    private static func receipt(_ env: [String: String]) -> URL? {
        guard let home = env["HOME"], home != NSHomeDirectory(), home.hasPrefix("/"),
              let id = env["VEIL_AGENT_INSTANCE"], !id.isEmpty,
              let config = env["XDG_CONFIG_HOME"], home.hasSuffix("/agents/" + id + "/home"),
              config == (home as NSString).deletingLastPathComponent + "/config",
              env["ZCODE_DATA_BASE_DIR"] == home, env["ZCODE_STORAGE_DIR"] == home + "/.zcode" else { return nil }
        return URL(fileURLWithPath: config).appendingPathComponent("zcode-login-target")
    }

    static func loginTarget(in env: [String: String]) -> String? {
        guard let url = receipt(env), let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular, (attrs[.size] as? Int ?? 100) <= 16,
              let target = try? String(contentsOf: url, encoding: .utf8), ["bigmodel", "zai"].contains(target) else { return nil }
        return target
    }

    public func recordSuccessfulLogin(target: String) throws {
        guard let url = Self.receipt(environment), ["bigmodel", "zai"].contains(target) else {
            throw DomainError(VPErrorCode.isolationFailed)
        }
        try Data(target.utf8).write(to: url, options: .atomic)
    }

    /// All entry points use the same store, including the native setup
    /// terminal. A passive server may start with no login. Pin the path even
    /// then, so project dotenv files cannot select another encryption key.
    public static func launchEnvironment(_ environment: [String: String], for instance: InstanceID,
                                         installation: ZCodeDriver.Installation, setup: Bool = false) throws -> [String: String] {
        guard isIsolated(environment, for: instance) else { throw ProviderFailure(VPErrorCode.isolationFailed) }
        let store = try managedStore(in: environment, create: setup)
        var env = environment
        for key in ["NODE_OPTIONS", "NODE_PATH", "NAPI_RS_NATIVE_LIBRARY_PATH", "ZCODE_BUILTIN_PROVIDER_BUNDLED_CONFIG_FILE"] {
            env[key] = nil
        }
        env["ZCODE_CREDENTIAL_SECRET"] = ""
        env["ZCODE_CREDENTIAL_SECRET_FILE"] = store.path
        env["ELECTRON_RUN_AS_NODE"] = "1"
        env["ZCODE_BUILTIN_PROVIDER_CONFIG_FILE"] = installation.providerConfig
        return env
    }

    public init(installation: ZCodeDriver.Installation, environment: [String: String], instance: InstanceID,
                model: String? = nil, effort: String? = nil, mcp: McpEndpoint? = nil) throws {
        let fm = FileManager.default
        guard let temp = environment["TMPDIR"], temp.hasPrefix("/") else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        guard let catalog = installation.standaloneCatalog else { throw ZCodePlanCatalog.unavailable }
        let config = try catalog.configuration(for: model, effort: effort)
        var env = try Self.launchEnvironment(environment, for: instance, installation: installation, setup: model == nil)
        if let model, catalog.activated(in: environment)?.models.contains(where: { $0.id == model }) != true {
            throw ZCodePlanCatalog.unavailable
        }
        let root = URL(fileURLWithPath: temp).appendingPathComponent("veil-zcode-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        self.root = root
        do {
            cli = installation.cliBundle
            let file = root.appendingPathComponent("provider_config.json")
            try config.write(to: file, options: .atomic)
            env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"] = file.path
            if model != nil, let mcp { try Self.configureMCP(mcp, in: root, environment: &env) }
            self.environment = env
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    /// 0.18.4 has no --mcp-config in prompt mode. Its native user fallback
    /// reads ~/.agents/mcp.json. Give each invocation a private HOME so two
    /// concurrent threads never overwrite each other's bearer. Keep native
    /// settings, skills, login and --resume rooted in the isolated instance.
    static func configureMCP(_ endpoint: McpEndpoint, in root: URL, environment: inout [String: String]) throws {
        guard let storage = environment["ZCODE_STORAGE_DIR"], storage.hasPrefix("/") else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let fm = FileManager.default
        let agents = root.appendingPathComponent(".agents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createSymbolicLink(atPath: root.appendingPathComponent(".zcode").path, withDestinationPath: storage)
        var server = endpoint.httpServer.config(format: .standard).object ?? [:]
        server["timeoutMs"] = 180_000
        let config: JSONValue = ["mcpServers": .object([McpEndpoint.serverName: .object(server)])]
        guard fm.createFile(atPath: agents.appendingPathComponent("mcp.json").path, contents: try config.serialized(),
                            attributes: [.posixPermissions: 0o600]) else { throw ProviderFailure(VPErrorCode.isolationFailed) }
        environment["HOME"] = root.path
        environment["ZCODE_NO_PROXY"] = environment["NO_PROXY"]
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Create the wrapping key only during explicit setup. Never
    /// rotate or repair it during a probe, a retry or a model invocation.
    /// Publish only complete files and reject redirected or shared paths.
    private static func managedStore(in env: [String: String], create: Bool) throws -> URL {
        guard let directory = receipt(env)?.deletingLastPathComponent(),
              directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let url = directory.appendingPathComponent("zcode-store.key")
        let fail = ProviderFailure(VPErrorCode.isolationFailed, ["driver": "zcode"])
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT, loginTarget(in: env) == nil else { throw fail }
            guard create else { return url }
            let temporary = directory.appendingPathComponent(UUID().uuidString)
            let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw fail }
            defer { close(fd); unlink(temporary.path) }
            var random = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw fail }
            let encoded = Data(random).base64EncodedData()
            let n = encoded.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard n == encoded.count, fsync(fd) == 0,
                  renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 || errno == EEXIST,
                  lstat(url.path, &info) == 0 else { throw fail }
        }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_nlink == 1, info.st_size == 44 else { throw fail }
        return url
    }
}
