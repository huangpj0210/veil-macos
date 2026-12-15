import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// What differs between ACP agents (§7.6). The adapter never branches on an
/// agent; everything agent-specific lives in a profile.
public struct ACPLoginCheck: Sendable {
    public var arguments: [String]
    public var unauthenticatedOutput: String?
    public var bypassWithAPIKey: Bool

    public init(_ arguments: [String], unauthenticatedOutput: String? = nil, bypassWithAPIKey: Bool = false) {
        self.arguments = arguments
        self.unauthenticatedOutput = unauthenticatedOutput
        self.bypassWithAPIKey = bypassWithAPIKey
    }
}

public typealias LoginCheck = ACPLoginCheck

/// A passive command that prints the account's model catalog as JSON, for CLIs
/// that have one (kiro's `chat --list-models --format json`, measured 2026-12-12:
/// ~3s, the same ids the session's legacy `models` publish). Harvesting then
/// never opens a session — kiro's `session/new` can hang for 90s-class spans
/// initializing its codegraph MCP. Such commands must be gated on the login
/// check: signed out, this one starts a browser sign-in instead of answering.
public struct ACPCatalogCommand: Sendable {
    public var arguments: [String]
    /// Maps the command's stdout JSON to catalog entries, in the agent's own order.
    public var map: @Sendable (JSONValue) -> [ModelInfo]

    public init(_ arguments: [String], map: @escaping @Sendable (JSONValue) -> [ModelInfo]) {
        self.arguments = arguments
        self.map = map
    }
}

public struct ACPProfile: Sendable {
    public var kind: String
    public var executable: String
    public var arguments: [String]
    public var defaultDirectories: [String]
    public var minimumVersion: SemanticVersion
    /// A passive login check (exit 0 = signed in), for CLIs that have one.
    /// Passive login probe: arguments to run. Failing the exit check means
    /// logged out; so does output containing `unauthenticatedOutput` even when
    /// the command exits zero (grok's `models` does exactly that).
    public var loginCheck: LoginCheck?
    /// An exact CLI diagnostic sent as the entire assistant reply on a nominally successful prompt.
    public var standaloneFailureMessage: String?
    /// Native CLI sign-in choices. Keys must also be allowed by the setup manifest.
    public var accountLoginTargets: [String: String]
    /// Runtime modes the agent offers as its own session modes, set through the
    /// mode configuration option or the legacy `session/set_mode`.
    public var sessionModes: [RuntimeMode: String]
    /// Explicit fallback when a Veil runtime mode has no native counterpart (e.g.
    /// Devin has no stricter-than-`accept-edits` write mode, so `.supervised`
    /// falls back to `.autoAcceptEdits`).
    public var modeFallbacks: [RuntimeMode: RuntimeMode]
    /// Modes in which Veil answers permission requests itself, which is how
    /// ACP grants permissions in the first place (§7.6), not a simulation.
    public var approvesEverything: Set<RuntimeMode>
    public var resume: Bool
    public var imageInput: Bool
    public var videoInput: Bool
    public var mcpInlineVideoResource: Bool
    /// A prompt while a turn runs is the agent's native interjection channel.
    public var steerByPrompt: Bool
    /// Agent supports native long-running goal loops (THR-12).
    public var longRunningGoal: Bool
    /// Token usage arrives with the prompt response.
    public var usageReporting: Bool
    /// The agent compacts its session when sent its advertised `compact` command
    /// as a prompt (measured per agent, §7.6/§8.7). Never declared untested.
    public var compaction: Bool
    /// A passive catalog command replaces session-based harvesting when present.
    public var catalogCommand: ACPCatalogCommand?
    /// A non-interactive subscription query, never sent as a prompt.
    public var usageCommand: ACPUsageCommand?
    /// An isolated local-credential subscription query, used when no passive CLI command works.
    public var usageFetcher: ACPUsageFetcher?
    /// The agent advertises per-model reasoningEfforts in availableModels._meta
    /// and can refresh that list separately from its session configuration.
    public var modelMetadataUpdate: String?
    /// In a disposable session each model exposes its own thinking select.
    public var probeModelOptions: Bool
    /// Some agents advertise the model and effort asynchronously after a write.
    public var deferredSelection: ACPDeferredSelection?
    public var subagentFormat: ACPSubagentFormat?
    public var versionArguments: [String]
    public var responseCompletedUsage: Bool
    public var loginTargetKind: LoginTargetKind
    public var isolation: AgentIsolation?
    public var apiKeySupport: APIKeySupport?

    public init(kind: String, executable: String, arguments: [String], defaultDirectories: [String], minimumVersion: SemanticVersion,
                loginCheck: ACPLoginCheck? = nil, sessionModes: [RuntimeMode: String], modeFallbacks: [RuntimeMode: RuntimeMode] = [:], approvesEverything: Set<RuntimeMode>,
                resume: Bool, imageInput: Bool, videoInput: Bool = false, mcpInlineVideoResource: Bool = false, steerByPrompt: Bool = false, usageReporting: Bool = false, compaction: Bool = false,
                catalogCommand: ACPCatalogCommand? = nil, usageCommand: ACPUsageCommand? = nil, usageFetcher: ACPUsageFetcher? = nil,
                accountLoginTargets: [String: String] = [:], loginTargetKind: LoginTargetKind = .accountPlan,
                modelMetadataUpdate: String? = nil, probeModelOptions: Bool = false, deferredSelection: ACPDeferredSelection? = nil,
                subagentFormat: ACPSubagentFormat? = nil, versionArguments: [String] = ["--version"],
                responseCompletedUsage: Bool = false, longRunningGoal: Bool = false, isolation: AgentIsolation? = nil,
                apiKeySupport: APIKeySupport? = nil, standaloneFailureMessage: String? = nil) {
        self.kind = kind
        self.executable = executable
        self.arguments = arguments
        self.defaultDirectories = defaultDirectories
        self.minimumVersion = minimumVersion
        self.loginCheck = loginCheck
        self.standaloneFailureMessage = standaloneFailureMessage
        self.accountLoginTargets = accountLoginTargets
        self.loginTargetKind = loginTargetKind
        self.sessionModes = sessionModes
        self.modeFallbacks = modeFallbacks
        self.approvesEverything = approvesEverything
        self.resume = resume
        self.imageInput = imageInput
        self.videoInput = videoInput
        self.mcpInlineVideoResource = mcpInlineVideoResource
        self.steerByPrompt = steerByPrompt
        self.usageReporting = usageReporting
        self.compaction = compaction
        self.catalogCommand = catalogCommand
        self.usageCommand = usageCommand
        self.usageFetcher = usageFetcher
        self.modelMetadataUpdate = modelMetadataUpdate
        self.probeModelOptions = probeModelOptions
        self.deferredSelection = deferredSelection
        self.subagentFormat = subagentFormat
        self.versionArguments = versionArguments
        self.responseCompletedUsage = responseCompletedUsage
        self.longRunningGoal = longRunningGoal
        self.isolation = isolation
        self.apiKeySupport = apiKeySupport
    }

    /// `agy acp`: modes recorded from 1.5.3 (default, accept-edits, plan; "auto"
    /// depends on the account and the model, §7.6). Extra input during a turn is
    /// not an interjection but a queued follow-up (measured on 1.5.27), so steer
    /// stays undeclared.
    public static let antigravity = ACPProfile(kind: "antigravity", executable: "agy", arguments: ["acp"],
                                               defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                                               minimumVersion: SemanticVersion("1.5.0")!, loginCheck: nil,
                                               sessionModes: [.supervised: "default", .autoAcceptEdits: "accept-edits", .auto: "auto"],
                                               approvesEverything: [.fullAccess], resume: true, imageInput: true,
                                               videoInput: true, mcpInlineVideoResource: false,
                                               usageReporting: true, compaction: true,
                                               usageCommand: .init(arguments: ["usage", "--json"], map: UsageMapping.antigravity),
                                               usageFetcher: {
                                                   try await AntigravityAccountUsage.fetch(
                                                       $0,
                                                       cliFallback: .init(arguments: ["usage", "--json"], map: UsageMapping.antigravity)
                                                   )
                                               },
                                               probeModelOptions: true, subagentFormat: .antigravity,
                                               longRunningGoal: true,
                                               isolation: AgentIsolation("1.5.27", ".gemini/config/skills",
                                                                         homeDirectories: [".gemini"],
                                                                         homePathVariables: ["ANTIGRAVITY_GEMINI_DIR": ".gemini"],
                                                                         staticVariables: ["AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1",
                                                                                           "AGY_CLI_DISABLE_AUTO_UPDATE": "true"]),
                                               apiKeySupport: .environmentVariable("GEMINI_API_KEY"),
                                               standaloneFailureMessage: ACPAntigravitySupport.licenseWarning)
    /// `kiro-cli acp`: supervised and full access only; `whoami` tells the login state.
    /// The catalog comes from `chat --list-models --format json` (3.10.0, measured
    /// 2026-12-12): ~3s, passive once signed in, the same 24 ids in the same order
    /// the legacy session published. V3 exposes an effort select after model selection.
    public static let kiro = ACPProfile(kind: "kiro", executable: "kiro-cli", arguments: ["acp", "--agent-engine=v3", "--auth-method=cli"],
                                        defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                                        minimumVersion: SemanticVersion("3.0.0")!, loginCheck: ACPLoginCheck(["whoami", "--format", "json"]), sessionModes: [:],
                                        approvesEverything: [.fullAccess], resume: true, imageInput: true,
                                        catalogCommand: ACPCatalogCommand(["chat", "--list-models", "--format", "json"], map: KiroCatalog.models),
                                        usageFetcher: { try await KiroAccountUsage.fetch($0) },
                                        deferredSelection: .kiro, subagentFormat: .kiro,
                                        isolation: AgentIsolation("3.10.0", ".kiro/skills", http: false,
                                                                  homeDirectories: [".kiro"],
                                                                  homePathVariables: ["KIRO_HOME": ".kiro"],
                                                                  cachePathVariables: ["KIRO_RUNTIME_DIR": "kiro-runtime"]),
                                        apiKeySupport: .environmentVariable("KIRO_API_KEY"))
    /// `grok agent stdio` without background self-updates; approvals stay with Veil.
    public static let grok = ACPProfile(kind: "grok", executable: "grok", arguments: ["--no-auto-update", "agent", "stdio"],
                                        defaultDirectories: ["~/.grok/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"], minimumVersion: SemanticVersion("1.0.0")!,
                                        loginCheck: ACPLoginCheck(["--no-auto-update", "models"], unauthenticatedOutput: "not authenticated"),
                                        sessionModes: [:], approvesEverything: [.fullAccess], resume: true, imageInput: true, usageReporting: true,
                                        usageCommand: .init(arguments: ["--no-auto-update", "usage", "--json"], map: UsageMapping.grok),
                                        usageFetcher: {
                                            try await GrokAccountUsage.fetch($0, cliFallback: .init(arguments: ["--no-auto-update", "usage", "--json"],
                                                                                                    map: UsageMapping.grok))
                                        },
                                        modelMetadataUpdate: "_x.ai/models/update", subagentFormat: .grok,
                                        versionArguments: ["--no-auto-update", "--version"], responseCompletedUsage: true,
                                        isolation: AgentIsolation("1.0.92", ".grok/skills",
                                                                  homeDirectories: [".grok"],
                                                                  homePathVariables: ["GROK_HOME": ".grok",
                                                                                      "GROK_AUTH_PATH": ".grok/auth.json"],
                                                                  usesShortSocketTempDir: true,
                                                                  socketFileVariables: ["GROK_LEADER_SOCKET": "l.sock"]),
                                        apiKeySupport: .environmentVariable("XAI_API_KEY"))
    /// `kimi acp`: modes recorded from 2.9.1 (default, plan, auto, yolo; plan is
    /// not a Veil runtime mode). Edits arrive without diffs, so file changes
    /// carry their paths but no line counts. No passive login check: the state
    /// surfaces as -32000 when a session opens, like Antigravity. Minimum 2.9.0
    /// because earlier versions end failed turns silently (MoonshotAI/kimi-code#5357).
    /// Neither `kimi acp` nor `kimi --version` runs the update preflight, so
    /// sessions are never disturbed by background self-updates.
    public static let kimi = ACPProfile(kind: "kimi", executable: "kimi", arguments: ["acp"],
                                        defaultDirectories: ["~/.kimi-code/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"], minimumVersion: SemanticVersion("2.9.0")!,
                                        loginCheck: nil,
                                        sessionModes: [.supervised: "default", .auto: "auto", .fullAccess: "yolo"],
                                        approvesEverything: [], resume: true, imageInput: true, videoInput: true, mcpInlineVideoResource: true, compaction: true,
                                        usageFetcher: { try await KimiAccountUsage.fetch($0) },
                                        accountLoginTargets: ["mainland-cn": "kimi.com", "global": "kimi.ai"],
                                        loginTargetKind: .region, probeModelOptions: true, subagentFormat: .kimi,
                                        isolation: AgentIsolation("2.9.1", ".kimi-code/skills",
                                                                  homeDirectories: [".kimi-code"],
                                                                  homePathVariables: ["KIMI_CODE_HOME": ".kimi-code"]))

    /// `devin acp --process-model in-process`: runs in-process without sharing
    /// `devin daemon`. ACP `mode` offers `accept-edits`, `smart`, `ask`, `plan`,
    /// `bypass` (`normal` aliases to `accept-edits`), so `.supervised` falls
    /// back explicitly to `.autoAcceptEdits`. `auth status` exits 0 when logged
    /// out and ignores `WINDSURF_API_KEY`, so `bypassWithAPIKey` handles API-key instances.
    public static let devin = ACPProfile(kind: "devin", executable: "devin", arguments: ["acp", "--process-model", "in-process"],
                                         defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Applications/Devin.app/Contents/Resources/app/extensions/windsurf/devin/bin"],
                                         minimumVersion: SemanticVersion("3000.16.16")!,
                                         loginCheck: ACPLoginCheck(["--process-model", "in-process", "auth", "status"], unauthenticatedOutput: "Not logged in.", bypassWithAPIKey: true),
                                         sessionModes: [.autoAcceptEdits: "accept-edits", .auto: "smart", .fullAccess: "bypass"],
                                         modeFallbacks: [.supervised: .autoAcceptEdits],
                                         approvesEverything: [], resume: true, imageInput: true,
                                         usageFetcher: { try await DevinAccountUsage.fetch($0) },
                                         probeModelOptions: true,
                                         isolation: AgentIsolation("3000.16.16", ".agents/skills",
                                                                   homeDirectories: [".agents", ".devin"]),
                                         apiKeySupport: .environmentVariable("WINDSURF_API_KEY"))

    public var capabilities: Capabilities {
        var supported = Set(sessionModes.keys).union(approvesEverything)
        if modeFallbacks[.supervised] == nil {
            supported.insert(.supervised)
        }
        var capabilities = Capabilities(permissionModes: supported)
        for (mode, fallback) in modeFallbacks {
            capabilities.modeSupport[mode] = RuntimeModeSupport(fallback: fallback)
        }
        for (mode, nativeID) in sessionModes { capabilities.modeSupport[mode] = RuntimeModeSupport(nativeID: nativeID) }
        for mode in approvesEverything { capabilities.modeSupport[mode] = RuntimeModeSupport() }
        for mode in capabilities.permissionModes where capabilities.modeSupport[mode] == nil {
            capabilities.modeSupport[mode] = RuntimeModeSupport()
        }
        capabilities.resume = resume
        capabilities.imageInput = imageInput
        capabilities.videoInput = videoInput
        capabilities.mcpInlineVideoResource = mcpInlineVideoResource
        // Before initialize, advertise HTTP only for verified isolation profiles.
        capabilities.mcp = isolation?.http == true ? .http : .stdio
        capabilities.steer = steerByPrompt
        // Configuration options are session-scoped: a model switch never costs context.
        capabilities.modelSwitchInSession = true
        capabilities.usageReporting = usageReporting
        capabilities.longRunningGoal = longRunningGoal
        capabilities.accountUsage = usageCommand != nil || usageFetcher != nil
        capabilities.compaction = compaction
        capabilities.nativeSubagents = subagentFormat != nil
        capabilities.accountLoginTargets = accountLoginTargets
        capabilities.loginTargetKind = loginTargetKind
        capabilities.apiKeyEnvVar = apiKeySupport?.environmentVariableLabel
        return capabilities
    }
}

/// Any agent speaking the Agent Client Protocol on stdio, one process per session.
public struct ACPDriver: ProviderDriver {
    public let profile: ACPProfile
    public var kind: String { profile.kind }
    public var descriptor: DriverDescriptor {
        DriverDescriptor(supportsPassiveLoginCheck: profile.loginCheck != nil,
                         requiresSessionForLogin: profile.loginCheck == nil,
                         receivesBuiltinMCP: true,
                         supportsCatalogHarvest: true,
                         harvestsSlashCommands: profile.catalogCommand == nil,
                         executable: profile.executable,
                         defaultDirectories: profile.defaultDirectories,
                         minimumVersion: profile.minimumVersion,
                         versionArguments: profile.versionArguments,
                         isolation: profile.isolation,
                         apiKeySupport: profile.apiKeySupport)
    }

    public init(_ profile: ACPProfile) { self.profile = profile }

    /// Exit zero without the unauthenticated marker means signed in; a spawn
    /// failure counts as failed, matching the probe's historical reading.
    static func passesLoginCheck(_ check: ACPLoginCheck, executable path: String, environment: [String: String], apiKeySupport: APIKeySupport? = nil) async -> Bool {
        if check.bypassWithAPIKey,
           case let .environmentVariable(name)? = apiKeySupport,
           environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return true
        }
        if check.arguments.first == "whoami" {
            return await ACPKiroSupport.whoamiSignedIn(executable: path, environment: environment) != false
        }
        guard let output = try? await CommandRunner.run(path, check.arguments, environment: environment, timeout: .seconds(20)),
              output.exitCode == 0 else { return false }
        if let marker = check.unauthenticatedOutput, output.stdout.contains(marker) || output.stderr.contains(marker) { return false }
        return true
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        let capabilities = profile.capabilities
        let cli: VerifiedCLI
        switch await probeStandardCLI(context, capabilities: capabilities) {
        case .ready(let verified): cli = verified
        case .failed(let result): return result
        }
        // Without a passive check the login state shows when a session opens.
        if let check = profile.loginCheck, await Self.passesLoginCheck(check, executable: cli.path, environment: context.environment, apiKeySupport: profile.apiKeySupport) == false {
            let setup = DomainError.Recovery.runSetup(instance: context.instanceID, driver: kind)
            return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path, capabilities: capabilities,
                               error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind], recovery: [setup]))
        }
        return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path, capabilities: capabilities)
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        guard let path = locateExecutable(override: request.executablePath, environment: request.environment)
        else { throw ProviderFailure(VPErrorCode.providerNotInstalled, ["driver": kind]) }
        let process: ChildProcess
        do {
            process = try ChildProcess(executable: path, arguments: profile.arguments, environment: request.environment, directory: request.workspacePath)
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": kind, "reason": "spawn"])
        }
        request.processObserver?.started(process.stamp, kind: kind, owner: request.sessionID.rawValue)
        let stderrTail = StderrTailBuffer()
        stderrTail.drain(process.stderr)
        let trace = ProtocolTrace.open(in: request.traceDirectory, diagnostics: request.diagnostics, driver: kind, owner: request.sessionID.rawValue)
        let rpc = JSONRPCConnection(process: process, includeVersion: true, trace: trace)
        let exitReporter = ProcessExitReporter(observer: request.processObserver, stamp: process.stamp)
        do {
            return try await ACPSession.open(rpc: rpc, process: process, profile: profile, request: request,
                                             stderrTail: stderrTail, reportExit: { exitReporter.report() })
        } catch {
            await process.terminate(grace: .milliseconds(300))
            exitReporter.report()
            throw error
        }
    }
}

/// What the agent advertised in `initialize`, in whichever casing it uses
/// (Antigravity publishes both camelCase and snake_case duplicates).
struct ACPFeatures: Sendable {
    var load = false
    var resume = false
    var close = false
    var httpMCP = false
    var image = false
    var imageAdvertised: Bool?
    /// Standard `sessionCapabilities.systemPrompt`. Vendor meta advertisements
    /// are not enough: agy 1.5.27 accepts the parameter then but ignores it.
    var systemPrompt = false
}

extension ACPDriver {
    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        guard let path = locateExecutable(override: context.executablePath, environment: context.environment)
        else { return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotInstalled, ["driver": kind])) }
        if let command = profile.catalogCommand {
            return await harvestPassively(command, executable: path, context: context)
        }
        // ACP sessions are per-process; ending the process ends the session.
        do {
            return try await withManagedProcess(
                executable: path,
                arguments: profile.arguments,
                environment: context.environment,
                directory: context.workspacePath,
                driver: kind,
                owner: context.instanceID.rawValue,
                observer: context.processObserver
            ) { process, _ in
                let rpc = JSONRPCConnection(process: process, includeVersion: true)
                let harvested = try await Self.harvestResult(rpc: rpc, profile: profile, workspace: context.workspacePath,
                                                             instance: context.instanceID, onPreliminary: context.onPreliminary)
                return HarvestResult(models: harvested.models,
                                     slashCommands: harvested.slashCommands,
                                     partialModelOptions: profile.probeModelOptions && harvested.models.contains { !$0.effortOptionsKnown })
            }
        } catch let failure as ProviderFailure {
            return HarvestResult(models: [], error: failure.error)
        } catch {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind]))
        }
    }

    /// The passive-command harvest: gated on the login check because signed out
    /// this command class can start interactive sign-in instead of answering
    /// (kiro's `--list-models` opens a browser). No session is ever opened.
    private func harvestPassively(_ command: ACPCatalogCommand, executable path: String, context: HarvestContext) async -> HarvestResult {
        if let check = profile.loginCheck, await Self.passesLoginCheck(check, executable: path, environment: context.environment, apiKeySupport: profile.apiKeySupport) == false {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind],
                                                                recovery: [.runSetup(instance: context.instanceID, driver: kind)]))
        }
        guard let output = try? await CommandRunner.run(path, command.arguments, environment: context.environment,
                                                        directory: context.workspacePath, timeout: .seconds(30)) else {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind, "reason": "catalog-command"]))
        }
        guard output.succeeded else {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited,
                                                                ["driver": kind, "reason": "catalog-command exit \(output.exitCode)"]))
        }
        guard let json = try? JSONValue.parse(Data(output.stdout.utf8)) else {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProtocolError, ["driver": kind, "step": "catalog-command"]))
        }
        return HarvestResult(models: command.map(json))
    }

    /// The wire dance, isolated from process management so tests can drive it
    /// over a scripted connection: initialize, one scratch `session/new`, read
    /// the catalog and advertised slash commands. No prompt is ever sent.
    static func harvest(rpc: JSONRPCConnection, profile: ACPProfile, workspace: String, instance: InstanceID) async throws -> [ModelInfo] {
        try await harvestResult(rpc: rpc, profile: profile, workspace: workspace, instance: instance, commandGrace: .zero).models
    }

    static func harvestResult(rpc: JSONRPCConnection, profile: ACPProfile, workspace: String,
                              instance: InstanceID, commandGrace: Duration = .milliseconds(1500),
                              onPreliminary: (@Sendable (HarvestResult) async -> Void)? = nil) async throws -> (models: [ModelInfo], slashCommands: [SlashCommandInfo]) {
        let initialize: JSONValue
        do {
            initialize = try await rpc.request("initialize", [
                "protocolVersion": 1, "clientInfo": ["name": "veil", "version": "0.1.0"],
                "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
            ], timeout: .seconds(30))
        } catch {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": profile.kind, "step": "initialize"])
        }

        actor Absorbed {
            var options: [String: JSONValue] = [:]
            var models: JSONValue?
            var commands: [SlashCommandInfo] = []
            func seed(configOptions: JSONValue?, models initialModels: JSONValue?) {
                var seeded: [String: JSONValue] = [:]
                ACPMapping.absorb(configOptions, into: &seeded)
                for (id, option) in options { seeded[id] = option }
                options = seeded
                if models == nil, let initialModels, !initialModels.isNull {
                    models = initialModels
                }
            }
            func configOptions(_ value: JSONValue?) { ACPMapping.absorb(value, into: &options) }
            func replaceModels(_ value: JSONValue) { models = value }
            func setCommands(_ value: [SlashCommandInfo]) { if !value.isEmpty { commands = value } }
            func catalog(profile: ACPProfile) -> [ModelInfo] {
                ACPMapping.catalog(models: models, configOptions: options, profile: profile)
            }
        }

        let absorbed = Absorbed()
        let consumer = Task {
            for await event in rpc.incoming {
                guard case let .notification(method, params) = event else { continue }
                if method == "session/update" || method == "_x.ai/session_notification" {
                    let update = params["update"] ?? .null
                    switch update["sessionUpdate"]?.string {
                    case "config_option_update":
                        await absorbed.configOptions(update["configOptions"])
                    case "available_commands_update":
                        await absorbed.setCommands(ACPMapping.slashCommands(update["availableCommands"]))
                    default:
                        break
                    }
                } else if method == profile.modelMetadataUpdate {
                    await absorbed.replaceModels(params)
                }
            }
        }
        defer { consumer.cancel() }

        let result: JSONValue
        do {
            result = try await rpc.request("session/new", ["cwd": .string(workspace), "mcpServers": .array([])], timeout: .seconds(120))
        } catch let error as JSONRPCConnection.RemoteError {
            throw ProviderFailure(ACPMapping.failure(error, driver: profile.kind, instance: instance))
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": profile.kind])
        }

        await absorbed.seed(configOptions: result["configOptions"], models: result["models"])
        var catalog = await absorbed.catalog(profile: profile)

        // Some agents publish the catalog after the answer rather than inside
        // it (grok 1.0.92: `_x.ai/models/update` lands ~1.5s after `session/new`,
        // measured 2026-12-12). Only an empty answer waits out the grace.
        if catalog.isEmpty {
            for _ in 0..<20 {
                let current = await absorbed.catalog(profile: profile)
                if !current.isEmpty {
                    catalog = current
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        var options = await absorbed.options
        if profile.probeModelOptions, let sessionID = result["sessionId"]?.string {
            let willProbeOptions = ACPMapping.configOption(options, category: "model")?["currentValue"]?.string.map { original in
                !original.isEmpty && catalog.contains { $0.id != original }
            } == true
            if let onPreliminary, willProbeOptions, !catalog.isEmpty {
                let preliminaryCommands = await absorbed.commands
                await onPreliminary(HarvestResult(models: catalog, slashCommands: preliminaryCommands, partialModelOptions: true))
            }
            await discoverModelOptions(rpc: rpc, sessionID: sessionID, initial: options, catalog: &catalog,
                                       latestOptions: { await absorbed.options })
            options = await absorbed.options
        }

        var commands = await absorbed.commands
        if commands.isEmpty, commandGrace > .zero {
            let deadline = ContinuousClock.now + commandGrace
            while ContinuousClock.now < deadline, !Task.isCancelled {
                commands = await absorbed.commands
                if !commands.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        // Agents that persist sessions would otherwise keep one empty session
        // per harvest; `delete` is best-effort since most predate the capability.
        let capabilities = initialize["agentCapabilities"]
        let sessions = capabilities?["sessionCapabilities"].flatMap { $0.isNull ? nil : $0 } ?? capabilities?["session_capabilities"]
        let deleteCap = sessions?["delete"]
        if let deleteCap, !deleteCap.isNull, deleteCap != .bool(false),
           let sessionID = result["sessionId"]?.string {
            _ = try? await rpc.request("session/delete", ["sessionId": .string(sessionID)], timeout: .seconds(5))
        }
        return (catalog, commands)
    }
}
