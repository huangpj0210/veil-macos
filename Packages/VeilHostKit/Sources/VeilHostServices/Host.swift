import Darwin
import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilToolchain
import VeilTransport
import VeilWorkspace

/// The user's resolved environment, refreshed when a CLI cannot be found.
final class EnvironmentBox: Sendable {
    private let value: OSAllocatedUnfairLock<[String: String]>
    private let fromLoginShell: OSAllocatedUnfairLock<Bool>
    private let useLoginShell: Bool

    init(initial: [String: String], fromLoginShell: Bool, useLoginShell: Bool) {
        value = OSAllocatedUnfairLock(initialState: initial)
        self.fromLoginShell = OSAllocatedUnfairLock(initialState: fromLoginShell)
        self.useLoginShell = useLoginShell
    }

    var current: [String: String] { value.withLock { $0 } }
    var resolvedFromLoginShell: Bool { fromLoginShell.withLock { $0 } }

    func refresh() async {
        guard useLoginShell else { return }
        let resolved = await LoginShellEnvironment.resolve()
        value.withLock { $0 = resolved }
        fromLoginShell.withLock { $0 = resolved["PATH"] != nil }
    }
}

/// Everything a connection needs to serve calls.
final class HostContext: Sendable {
    let diagnostics = ProtocolDiagnostics()
    let processor: CommandProcessor
    let store: EngineStore
    let drivers: DriverRegistry
    let environment: EnvironmentBox
    let hostID: String
    let appVersion: String
    let startedAt: Date
    let dataDirectory: String
    let setup: SetupFlows
    let library: AgentLibrary
    let observer: any ProcessObserver
    /// One-shot catalog harvests for session-catalog agents (ACP, zcode) — see `ProviderDriver.harvestCatalog`.
    let harvester: CatalogHarvester
    /// The signed agent manifest: install/update commands and version policy (§7.8).
    let releases = AgentReleases()
    private let manifestLock: OSAllocatedUnfairLock<[ManifestEntry]>
    var manifest: [ManifestEntry] { manifestLock.withLock { $0 } }
    func replaceManifest(_ entries: [ManifestEntry]) { manifestLock.withLock { $0 = entries } }
    /// The browser control layer and the host MCP server (§8.6, §10.4); nil when unavailable.
    let browser: BrowserService?
    let mcp: HostMCPServer?
    let inboundMCP: InboundMCPService?
    let mcpBridgeExecutable: String?
    let workBoard: WorkBoard
    let shareInbox: ShareInbox
    let mobiles: MobileDevices
    let power: HostPower
    let executionWindows: ExecutionWindowCoordinator
    let waitManager: WaitManager
    let secretService: OneShotSecretService
    let scheduledTasks: ScheduledTaskService
    let team: TeamService
    let eventRules: EventRuleWatcher
    let webhook: WebhookServerManager
    let commandOutput = CommandOutputHub()
    let terminals = TerminalService()
    let inFlightCalls = InFlightCalls()
    let historyCatalog = HistoryCatalog()
    let historyGate = KeyedLock<String>()
    let proposalGate = KeyedLock<ItemID>()
    let instanceCloser = OSAllocatedUnfairLock<(@Sendable (InstanceID) async -> Void)?>(initialState: nil)
    let sessionRollback = OSAllocatedUnfairLock<(@Sendable (SessionID, ThreadID, InstanceID, String, String, ModelSelection, RuntimeMode, String?, Int) async throws -> Void)?>(initialState: nil)
    let rollbackCoordinator = RollbackCoordinator()
    let activeRollbacks = OSAllocatedUnfairLock(initialState: (threads: Set<ThreadID>(), workspaces: Set<String>()))
    private let siblingProber = OSAllocatedUnfairLock<(@Sendable (String, InstanceID) -> Void)?>(initialState: nil)
    private let activeWatches = OSAllocatedUnfairLock(initialState: [UUID: SurfaceID]())

    func openWatch(surface: SurfaceID) -> UUID {
        let id = UUID()
        activeWatches.withLock { $0[id] = surface }
        return id
    }

    /// The surfaces still watched after closing one watch.
    func remainingWatches(closing id: UUID) -> [SurfaceID] {
        activeWatches.withLock { watches in
            watches.removeValue(forKey: id)
            return Array(watches.values)
        }
    }

    /// Runtime facts stay out of the persisted, user-editable library.
    func withBuiltinMCP(_ catalog: VPAgentLibrary, records: [InstanceRecord]) -> VPAgentLibrary {
        var result = catalog
        result.builtinMcp = .with { service in
            service.name = McpEndpoint.serverName
            service.available = mcp != nil
            service.tools = mcp?.toolNames ?? []
            service.instanceIds = records.filter { record in
                guard let driver = drivers[record.driver], !driver.descriptor.isPlaceholder else { return false }
                return record.capabilities.mcp != .none || driver.descriptor.receivesBuiltinMCP
            }.map { $0.id.rawValue }.sorted()
        }
        result.mcpCatalog = MCPCompatCatalog.builtIn
        return result
    }

    var blobs: Blobs { Blobs(root: DataDirectory(dataDirectory).path(DataDirectory.blobs)) }

    init(processor: CommandProcessor, store: EngineStore, drivers: DriverRegistry, environment: EnvironmentBox, hostID: String, appVersion: String,
         dataDirectory: String, observer: any ProcessObserver, library: AgentLibrary, manifest: [ManifestEntry] = ProviderManifest.builtIn,
         loginPollInterval: Duration = .seconds(3), loginTimeout: Duration = .seconds(600), browser: BrowserService? = nil, mcp: HostMCPServer? = nil,
         inboundMCP: InboundMCPService? = nil, mcpBridgeExecutable: String? = nil,
         workBoard: WorkBoard, shareInbox: ShareInbox, executionWindows: ExecutionWindowCoordinator,
         waitManager: WaitManager, secretService: OneShotSecretService, scheduledTasks: ScheduledTaskService, team: TeamService,
         eventRules: EventRuleWatcher, keepAwake: KeepAwakeController, mobiles: MobileDevices) {
        self.library = library
        self.observer = observer
        self.processor = processor
        self.browser = browser
        self.mcp = mcp
        self.inboundMCP = inboundMCP
        self.mcpBridgeExecutable = mcpBridgeExecutable
        self.workBoard = workBoard
        self.shareInbox = shareInbox
        self.executionWindows = executionWindows
        self.waitManager = waitManager
        self.secretService = secretService
        self.scheduledTasks = scheduledTasks
        self.team = team
        self.eventRules = eventRules
        self.webhook = WebhookServerManager(dataDirectory: dataDirectory, store: store)
        self.mobiles = mobiles
        self.power = HostPower(controller: keepAwake)
        self.store = store
        self.drivers = drivers
        self.environment = environment
        self.hostID = hostID
        self.appVersion = appVersion
        self.dataDirectory = dataDirectory
        let releases = self.releases
        let manifestBox = OSAllocatedUnfairLock(initialState: manifest)
        self.manifestLock = manifestBox
        startedAt = Date()
        let harvester = CatalogHarvester(hooks: CatalogHarvester.Hooks(
            instance: { id in await processor.read { $0.instances[id] } },
            commit: { record in _ = try? await processor.submit(.updateInstances([record])) },
            environment: { record in
                try await library.verifyInstallation(record)
                return try await library.variables(record)
            },
            observer: observer),
            drivers: drivers, scratchRoot: DataDirectory(dataDirectory).path(DataDirectory.scratch))
        self.harvester = harvester
        let siblingBox = siblingProber
        setup = SetupFlows(hooks: SetupFlows.Hooks(
            instance: { id in await processor.read { $0.instances[id] } },
            manifest: { driver in manifestBox.withLock { $0.first { $0.driver == driver } } },
            environment: { environment.current },
            isolated: { record, configure in try await library.variables(record, projectSkills: configure) },
            isolation: { drivers[$0]?.descriptor.isolation },
            supportsPassiveLoginCheck: { drivers[$0]?.descriptor.supportsPassiveLoginCheck ?? true },
            additiveLogin: { drivers[$0]?.descriptor.additiveLogin ?? false },
            prepareLaunch: { record, step, executable, environment, versionArguments, isolated in
                guard let driver = drivers[record.driver] else {
                    throw DomainError(VPErrorCode.providerNotFound, ["driver": record.driver])
                }
                let kind: SetupStepKind = switch step.action {
                case .install: .install
                case .login: .login
                case .update: .update
                case .configure: .configure
                }
                return try driver.prepareSetupLaunch(SetupLaunchRequest(
                    kind: kind, instanceID: record.id, executable: executable, arguments: step.arguments,
                    environment: environment, executableOverride: record.executablePath,
                    versionArguments: versionArguments, isolated: isolated, commandDisplay: step.display
                ))
            },
            refreshEnvironment: { await environment.refresh() },
            nativeSettingsChanged: { id in
                let revision = try await library.invalidate(id)
                try await processor.submit(.environmentRevisions([id: revision]))
            },
            probe: { id, commit, loginTarget in
                guard let record = await processor.read({ $0.instances[id] }), let driver = drivers[record.driver] else { return nil }
                let result = await Self.isolatedProbe(driver, record, library, observer: observer)
                if !commit && !driver.descriptor.supportsPassiveLoginCheck && result.state.isRunnable {
                    // These CLIs only report login at session creation. Do not cancel
                    // their official login flow on a successful version check.
                    return .notLoggedIn
                }
                if commit {
                    var updated = Self.applying(result, to: record, entry: manifestBox.withLock { $0.first { $0.driver == record.driver } }, latest: releases.latest(record.driver, path: result.executablePath))
                    let hasAccountRoutes = !updated.capabilities.accountLoginTargets.isEmpty
                    // A version probe alone cannot authenticate an ACP session.
                    let needsSession = !driver.descriptor.supportsPassiveLoginCheck && driver.descriptor.supportsCatalogHarvest
                    let harvest = hasAccountRoutes || driver.descriptor.requiresSessionForLogin || (needsSession && loginTarget != nil)
                    if let loginTarget, driver.descriptor.additiveLogin {
                        if let verified = await Self.verifyProvider(loginTarget, previous: record, candidate: updated,
                                                                   probe: result, harvester: harvester) {
                            updated = verified
                        } else {
                            // Leave an already connected instance untouched on a failed addition.
                            if record.state.isRunnable { return .notLoggedIn }
                            updated.models = []
                            if updated.state.isRunnable {
                                updated.state = .notLoggedIn
                                updated.error = DomainError(VPErrorCode.providerNotLoggedIn)
                            }
                        }
                    } else if harvest {
                        updated = await harvester.afterSetup(updated)
                    }
                    if loginTarget != nil && needsSession && updated.state.isRunnable && updated.models.isEmpty {
                        updated.state = .notLoggedIn
                        updated.error = DomainError(VPErrorCode.providerNotLoggedIn)
                    }
                    if loginTarget != nil, let error = updated.error {
                        updated.error = DomainError(error.code, ["driver": record.driver])
                    }
                    do { try await processor.submit(.updateInstances([updated])) } catch { return nil }
                    if !harvest { harvester.consider(updated: updated, previous: record) }
                    if let loginTarget, !loginTarget.isEmpty, updated.capabilities.loginTargetKind == .accountPlan,
                       !updated.models.contains(where: { $0.promptLoginTarget == loginTarget }) { return .notLoggedIn }
                    if updated.version != record.version || updated.executablePath != record.executablePath {
                        siblingBox.withLock { $0 }?(record.driver, id)
                    }
                    return updated.state
                }
                return result.state
            },
            mark: { id, state in
                guard var record = await processor.read({ $0.instances[id] }), record.state != state else { return }
                record.state = state
                _ = try? await processor.submit(.updateInstances([record]))
            },
            observer: observer, loginTimeout: loginTimeout, loginPollInterval: loginPollInterval))
        siblingBox.withLock { $0 = { [weak self] driver, excluding in
            Task { _ = try? await self?.probe(driver: driver, excluding: excluding) }
        } }
    }

    /// An instance record updated with a probe's findings, with the
    /// manifest's version policy applied (ONB-05 ~ ONB-07): below the minimum
    /// the agent is blocked, below the recommended version an update is
    /// offered, a known-bad version warns while staying runnable.
    static func applying(_ result: ProbeResult, to record: InstanceRecord, entry: ManifestEntry? = nil, latest: SemanticVersion? = nil) -> InstanceRecord {
        var next = record
        next.state = result.state
        next.version = result.version
        next.executablePath = result.executablePath
        next.installSource = result.executablePath.map { InstallSource(InstallOwnership.detect(executable: $0)) }
        next.capabilities = result.capabilities
        if !result.models.isEmpty { next.models = result.models }
        else if !result.state.isRunnable || record.capabilities.accountLoginTargets != result.capabilities.accountLoginTargets
                    || (record.state == .loggingIn && !result.capabilities.accountLoginTargets.isEmpty) {
            // Discard cached routes when migrating to an isolated catalog or
            // changing accounts. A failed harvest must not revive them.
            next.models = []
        }
        if !result.slashCommands.isEmpty {
            next.slashCommands = result.slashCommands
        } else if !result.state.isRunnable {
            next.slashCommands = []
        }
        // A failed account read keeps the last one while the agent stays usable.
        next.account = result.account?.redactedForStorage() ?? (result.state.isRunnable ? record.account?.redactedForStorage() : nil)
        if let kind = result.account?.kind, !kind.isEmpty {
            next.authMode = (kind == "api_key") ? .apiKey : .vendorCLI
        }
        next.error = result.error
        next.checkedAt = Date()
        next.availableVersion = nil
        next.availableVersionChecked = nil
        let bundleID = ReleaseSource.sources[record.driver]?.bundleID
        next.installedAppVersion = bundleID.flatMap { AgentReleases.appVersion(result.executablePath, bundleID: $0)?.description }
        if let entry, result.state.isRunnable || result.state == .notLoggedIn || result.state == .versionTooLow,
           let versionText = result.version, let version = SemanticVersion(versionText) {
            let verdict = VersionPolicy.assess(version, entry: entry)
            if bundleID != nil {
                if let latest, let installed = next.installedAppVersion.flatMap(SemanticVersion.init), installed < latest {
                    next.availableVersion = latest.description
                }
            } else {
                let target = latest ?? verdict.update
                if let target, version < target, !entry.knownBadVersions.contains(target.description) {
                    next.availableVersion = target.description
                }
            }
            if next.availableVersion != nil { next.availableVersionChecked = latest != nil }
            guard result.state.isRunnable else { return next }
            if verdict.belowMinimum {
                next.state = .versionTooLow
                next.error = DomainError(VPErrorCode.providerVersionTooLow, ["driver": record.driver, "minimum": entry.minimumVersion],
                                         recovery: [.runSetup(instance: record.id, driver: record.driver)])
            } else if next.availableVersion != nil {
                // The same ownership proof the planner requires decides whether
                // the card offers Update or Copy Command (§7.8).
                if case .automatic = SetupPlanner.updateResolution(entry: entry, executablePath: result.executablePath) {
                    next.state = .updateAvailable
                } else {
                    next.state = .cannotAutoUpdate
                }
            }
            if verdict.knownBad, next.error == nil {
                next.error = DomainError(VPErrorCode.providerVersionKnownBad, ["driver": record.driver, "version": versionText],
                                         recovery: [.runSetup(instance: record.id, driver: record.driver)])
            }
        }
        return next
    }

    func instanceMap() async -> [InstanceID: InstanceRecord] {
        await processor.read { $0.instances }
    }

    func workspace() -> WorkspaceService { WorkspaceService(git: GitClient(environment: environment.current)) }

    func submit(_ command: Command, commandID: String, origin: Origin, entryPoint: LocalEntryPoint = .local) async throws -> CommandReceipt {
        try await processor.submit(command, commandID: commandID, origin: origin, entryPoint: entryPoint)
    }

    static func id<Kind>(_ raw: String, _ field: String) throws -> EntityID<Kind> {
        guard let id = EntityID<Kind>(validating: raw) else { throw DomainError(VPErrorCode.invalidArgument, ["field": field]) }
        return id
    }

    static func encode(_ message: any Message) throws -> [UInt8] { try message.serializedBytes() }

    /// A cached catalog is useful for display but never evidence for this attempt.
    static func verifyProvider(_ target: String, previous: InstanceRecord, candidate: InstanceRecord,
                               probe: ProbeResult, harvester: CatalogHarvester) async -> InstanceRecord? {
        guard !target.isEmpty, candidate.state.isRunnable else { return nil }
        var fresh = candidate
        fresh.models = probe.models
        fresh = await harvester.afterSetup(fresh)
        guard fresh.state.isRunnable, fresh.models.contains(where: { $0.providerID == target }) else { return nil }
        let other = previous.models.filter { $0.providerID != target }
        let preserveDefault = other.contains(where: \.isDefault)
        var added = fresh.models.filter { $0.providerID == target }
        if preserveDefault {
            for index in added.indices { added[index].isDefault = false }
        }
        fresh.models = other + added
        if fresh.slashCommands.isEmpty { fresh.slashCommands = previous.slashCommands }
        return fresh
    }

    static func isolatedProbe(_ driver: any ProviderDriver, _ record: InstanceRecord, _ library: AgentLibrary,
                              observer: (any ProcessObserver)? = nil) async -> ProbeResult {
        do {
            let env = try await library.variables(record)
            return await driver.probe(ProbeContext(instanceID: record.id, environment: env, processObserver: observer))
        } catch {
            return ProbeResult(state: .error, capabilities: Capabilities(), error: DomainError(VPErrorCode.isolationFailed))
        }
    }

    #if DEBUG
    // A call that enters during the idle check must either be counted or
    // refused before it can enqueue work on a retiring development host.
    let developmentCalls = DevelopmentCalls()
    #endif
}

/// The host daemon's core (§3.1, §6): store, processor, effect worker,
/// sessions and the local endpoint. `veild` is a thin wrapper around this.
public final class VeilHost: Sendable {
    public struct Configuration: Sendable {
        public var dataDirectory: String
        public var socketPath: String?
        public var worktreesRoot: String
        public var scratchRoot: String
        public var drivers: [any ProviderDriver]
        public var resolveLoginShell: Bool
        public var appVersion: String
        public var probeOnStart: Bool
        public var traceProtocol: Bool
        /// How often a running login is checked with the passive probe.
        public var loginTimeout: Duration = .seconds(600)
        public var loginPollInterval: Duration = .seconds(3)
        /// The agent manifest (§7.8); tests substitute their own.
        public var manifest: [ManifestEntry] = ProviderManifest.builtIn
        /// Development override for the browser kernel (`veil-browser.app`); nil uses the copy embedded in Veil.app (§10.4).
        public var browserApp: String?
        /// Optional override for the `veild --mcp-bridge` executable path (used in tests).
        public var mcpBridgeExecutable: String? = nil
        /// Lists manifest agents without an adapter as `unsupported`, so every
        /// first-release agent has a card (ONB-02). On for the real host.
        public var listsUnsupportedAgents = false
        /// Injected in tests to avoid touching Keychain or system power assertions.
        public var secretVault: (any SecretVault)? = nil
        public var apiKeyVault: (any SecretVault)? = nil
        public var inboundMCPSecretVault: (any SecretVault)? = nil
        public var keepAwakeBackend: (any PowerAssertionBackend)? = nil
        public var waitArmingWindow: Duration = .seconds(8)
        public var sessionIdleTimeout: Duration = .seconds(900)
        public var parkedSessionIdleTimeout: Duration = .seconds(300)
        public var sessionReapInterval: Duration = .seconds(60)
        public var liveChangeStatsDebounce: Duration = .milliseconds(400)
        public var liveChangeStatsMinInterval: Duration = .seconds(1)
        public var liveChangeStatsPollInterval: Duration = .seconds(3)
        public var scheduleClock: (@Sendable () -> Date)? = nil
        /// How long `veil_member_ask` holds the call for an answer before the
        /// answer is sent on as a turn of its own (MA-54); tests shorten it.
        public var memberAnswerWait: TimeInterval = HostToolDispatcher.inlineAnswerSeconds

        public init(dataDirectory: String, socketPath: String?, worktreesRoot: String, scratchRoot: String, drivers: [any ProviderDriver],
                    resolveLoginShell: Bool = true, appVersion: String, probeOnStart: Bool = true, traceProtocol: Bool = false) {
            self.dataDirectory = dataDirectory
            self.socketPath = socketPath
            self.worktreesRoot = worktreesRoot
            self.scratchRoot = scratchRoot
            self.drivers = drivers
            self.resolveLoginShell = resolveLoginShell
            self.appVersion = appVersion
            self.probeOnStart = probeOnStart
            self.traceProtocol = traceProtocol
        }

        /// `~/Library/Application Support/Veil` for data, `~/.veil` for
        /// worktrees and scratch (paths without spaces, ADR-10).
        public static func standard(appVersion: String, drivers: [any ProviderDriver], dataDirectory: String = LocalEndpoint.dataDirectory) -> Configuration {
            let dot = (NSHomeDirectory() as NSString).appendingPathComponent(".veil") as NSString
            var configuration = Configuration(dataDirectory: dataDirectory, socketPath: LocalEndpoint.socketPath(dataDirectory: dataDirectory),
                                              worktreesRoot: dot.appendingPathComponent("worktrees"), scratchRoot: dot.appendingPathComponent("scratch"),
                                              drivers: drivers, appVersion: appVersion)
            configuration.listsUnsupportedAgents = true
            return configuration
        }
    }

    private struct ConnectionState {
        var shuttingDown = false
        var connections: [UUID: Connection] = [:]
    }

    let context: HostContext
    private let sessions: SessionManager
    private let pump: EventPump
    private let worker: EffectWorker
    private let listener: UnixSocketListener?
    private let lease: HostLease
    private let connectionState = OSAllocatedUnfairLock(initialState: ConnectionState())
    private let backgroundTasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())
    private let shutdownHooks = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "host")

    public var hostID: String { context.hostID }

    private init(context: HostContext, sessions: SessionManager, pump: EventPump, worker: EffectWorker,
                 listener: UnixSocketListener?, lease: HostLease) {
        self.lease = lease
        self.context = context
        self.sessions = sessions
        self.pump = pump
        self.worker = worker
        self.listener = listener
    }

    func addShutdownHook(_ hook: @escaping @Sendable () -> Void) {
        shutdownHooks.withLock { $0.append(hook) }
    }

    public static func start(_ configuration: Configuration) async throws -> VeilHost {
        let fileManager = FileManager.default
        try fileManager.createDirectory(atPath: configuration.dataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A second launch must never recover another live host's outbox or
        // reap its children. Reserve the data directory and endpoint first.
        let data = DataDirectory(configuration.dataDirectory)
        let lease = try HostLease(path: data.path(DataDirectory.lock))
        let listener = try configuration.socketPath.map { try UnixSocketListener(path: $0) }
        var serving = false
        defer { if !serving { listener?.close() } }
        let bootID = UUID().uuidString
        let store = try EngineStore(path: data.path(DataDirectory.database))

        // Clean up only processes this host recorded in an earlier run (§6.6).
        let stale = try store.takeStaleProcesses(currentBoot: bootID)
        OrphanReaper.reap(stale.map { ProcessStamp(pid: $0.stamp.pid, startSeconds: $0.stamp.startSeconds, startMicros: $0.stamp.startMicros) })

        let base = ProcessInfo.processInfo.environment
        let environment: EnvironmentBox
        if configuration.resolveLoginShell {
            let resolved = await LoginShellEnvironment.resolve()
            environment = EnvironmentBox(initial: resolved, fromLoginShell: resolved != base, useLoginShell: true)
        } else {
            environment = EnvironmentBox(initial: base, fromLoginShell: false, useLoginShell: false)
        }

        let hostID: String
        if let existing = try store.setting("host.id", as: String.self) {
            hostID = existing
        } else {
            hostID = TypeID.make("hst")
            try store.setSetting("host.id", hostID)
        }

        let worker = EffectWorker()
        let globalResult = GuardrailLoader.load(fileAt: GuardrailLoader.globalPath(dataDirectory: configuration.dataDirectory))
        let globalGuardrails = globalResult.policy
        var engineConfig = EngineConfig(worktreesRoot: configuration.worktreesRoot, scratchRoot: configuration.scratchRoot,
                                        globalGuardrails: globalGuardrails)
        engineConfig.summaryEffects = true
        if let limits = try? store.setting(HostContext.limitsKey, as: HostContext.Limits.self),
           EngineConfig.limitRange.contains(limits.global), EngineConfig.limitRange.contains(limits.perProject) {
            engineConfig.globalConcurrency = limits.global
            engineConfig.perProjectConcurrency = limits.perProject
        }
        if let replyLanguage = try? store.setting(HostContext.replyLanguageKey, as: ReplyLanguagePreference.self) {
            engineConfig.replyLanguage = replyLanguage
        }
        let processor = try CommandProcessor(store: store, config: engineConfig, bootID: bootID, effects: worker)
        let existingProjects = await processor.read { Array($0.projects.values) }
        var projectGuardrails: [ProjectID: GuardrailPolicy?] = [:]
        var projectDefaults: [ProjectID: ProjectDefaults?] = [:]
        for project in existingProjects {
            let loaded = GuardrailLoader.load(fileAt: GuardrailLoader.projectPath(projectRoot: project.rootPath))
            if !loaded.invalid, loaded.policy != project.guardrails {
                projectGuardrails[project.id] = loaded.policy
            }
            let defaults = VPMap.projectDefaults(ProjectConfig.load(projectRoot: project.rootPath)?.defaults)
            if defaults != project.defaults {
                projectDefaults[project.id] = defaults
            }
        }
        if !projectGuardrails.isEmpty {
            try await processor.submit(.updateGuardrails(global: globalGuardrails, projects: projectGuardrails))
        }
        if !projectDefaults.isEmpty {
            try await processor.submit(.updateProjectDefaults(projects: projectDefaults))
        }
        let activeManifest = configuration.manifest == ProviderManifest.builtIn
            ? ManifestStore(directory: configuration.dataDirectory).loadEntries()
            : configuration.manifest
        let baseDrivers = configuration.drivers
        let placeholders = configuration.listsUnsupportedAgents
            ? ManifestOnlyDriver.placeholders(for: activeManifest, besides: baseDrivers) : []
        let drivers = DriverRegistry(baseDrivers + placeholders)

        // Seed the initial default instance per driver if none exists yet, and
        // ensure every driver with instances has exactly one default.
        var initial: [InstanceRecord] = []
        let known = await processor.read { $0.instances }
        let seededAt = Date()
        for kind in drivers.kinds {
            let synthetic = drivers[kind]?.descriptor.isSynthetic == true
            let key = "instance.\(kind)"
            let savedID = (try store.setting(key, as: String.self)).flatMap(InstanceID.init(validating:))
            let existingForDriver = known.values.filter { $0.driver == kind }.sorted { $0.id < $1.id }
            if existingForDriver.isEmpty {
                let id: InstanceID
                if let savedID {
                    id = savedID
                } else {
                    id = InstanceID.make()
                    try store.setSetting(key, id.rawValue)
                }
                var capabilities = Capabilities()
                capabilities.isSynthetic = synthetic
                initial.append(InstanceRecord(id: id, driver: kind, authMode: .vendorCLI, state: .checking,
                                              capabilities: capabilities, models: [], isDefault: true, createdAt: seededAt))
            } else {
                let chosenDefault = existingForDriver.first(where: \.isDefault)
                    ?? savedID.flatMap { id in existingForDriver.first { $0.id == id } }
                    ?? existingForDriver.first!
                for var record in existingForDriver {
                    let shouldBeDefault = record.id == chosenDefault.id
                    // Invalidate stale readiness before the first shell snapshot or scheduling pass.
                    let recheck = configuration.probeOnStart && record.state.isRunnable
                        && drivers[kind]?.descriptor.requiresSessionForLogin == true
                    if recheck {
                        record.state = .checking
                        record.models = []
                        record.slashCommands = []
                        record.account = nil
                    }
                    if recheck || record.isDefault != shouldBeDefault || record.capabilities.isSynthetic != synthetic {
                        record.isDefault = shouldBeDefault
                        record.capabilities.isSynthetic = synthetic
                        initial.append(record)
                    }
                }
                if savedID != chosenDefault.id {
                    try store.setSetting(key, chosenDefault.id.rawValue)
                }
            }
        }
        if !initial.isEmpty { try await processor.submit(.upsertInstances(initial)) }
        let library = try AgentLibrary(store: store, environment: AgentEnvironment(
            data: URL(fileURLWithPath: configuration.dataDirectory).resolvingSymlinksInPath(), base: { environment.current }),
            drivers: drivers,
            apiKeys: configuration.apiKeyVault ?? KeychainSecretVault(service: "com.veildawn.veil.provider-api-keys"))
        let records = await processor.read { Array($0.instances.values) }
        try await processor.submit(.environmentRevisions(await library.revisions(records)))
        try await processor.submit(.recoverAfterRestart)
        while (try? store.pruneBatch(keepingLastEvents: 50_000, keepingLastReceipts: 10_000, batchLimit: 2_000)) == true {
            await Task.yield()
        }

        let ledger = ProcessLedger(store: store, bootID: bootID)
        let workBoard = try WorkBoard(database: store.database)
        let shareInbox = try ShareInbox(database: store.database)
        let executionWindows = ExecutionWindowCoordinator(diskPath: configuration.dataDirectory)
        let wakeThread: @Sendable (ThreadID, String) async -> Void = { threadID, text in
            _ = try? await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: text), delivery: .queue, route: nil), origin: .system)
        }
        let waitManager = WaitManager(processor: processor, workBoard: workBoard, observer: ledger,
                                      armingWindow: configuration.waitArmingWindow,
                                      persistencePath: data.path(DataDirectory.waitJobs)) {
            threadID, text, commandID in
            try await processor.submit(.sendMessage(threadID: threadID, message: MessageInput(text: text), delivery: .queue, route: nil),
                                       origin: .system, id: commandID)
        }
        await waitManager.recoverInterruptedJobs()
        await shareInbox.setOnAnswered { share in
            guard let threadID = ThreadID(validating: share.threadID) else { return }
            let answerSummary = [
                "[veil_share answer] id=\(share.id) title=\(share.title) digest=\(share.answeredDigest ?? share.contentDigest)",
                share.answerText.flatMap { $0.isEmpty ? nil : "text: \($0)" },
                share.answerData.isEmpty ? nil : "data: \(String(decoding: (try? JSONEncoder().encode(share.answerData)) ?? Data(), as: UTF8.self))",
            ].compactMap { $0 }.joined(separator: "\n")
            await wakeThread(threadID, answerSummary)
        }
        let runtimeSecretsDir = data.path(DataDirectory.runtimeSecrets)
        OneShotSecretService.purgeStaleFiles(in: runtimeSecretsDir)
        let secretService = OneShotSecretService(
            processor: processor,
            vault: configuration.secretVault ?? KeychainSecretVault(),
            runtimeSecretsDirectory: runtimeSecretsDir
        )
        let scheduledTasks = try ScheduledTaskService(
            database: store.database,
            processor: processor,
            store: store,
            clock: configuration.scheduleClock ?? { Date() }
        )
        let team = try TeamService(
            database: store.database,
            processor: processor, store: store,
            clock: configuration.scheduleClock ?? { Date() }
        )
        // A rule of a team chat runs as its member (MA-56), and its event rules are
        // watched for by asking GitHub with `gh` (MA-57).
        let eventRules = EventRuleWatcher(team: team, processor: processor, environment: { environment.current },
                                          clock: configuration.scheduleClock ?? { Date() })
        let memberRole: @Sendable (String) async throws -> RoleAssignment = { memberID in try await team.assignment(memberID: memberID) }
        await scheduledTasks.bindRules(
            memberRole: memberRole,
            paused: { chat, count in
                _ = try? await processor.submit(.chat(.rulesPaused(chat: chat, count: count)), origin: .system)
            },
            eventChats: {
                let running = (try? await team.eventRules(includePaused: false)) ?? []
                return Set(running.map(\.chatID))
            },
            pauseEventRules: { chat in (try? await team.pauseEventRules(chatID: chat.rawValue, reason: .unattended))?.count ?? 0 })
        await eventRules.bind(memberRole: memberRole, onProcess: { stamp, started in
            if started { ledger.started(stamp, kind: "gh", owner: "host") } else { ledger.exited(stamp) }
        })
        let keepAwake = KeepAwakeController(backend: configuration.keepAwakeBackend ?? IOKitPowerAssertionBackend(),
                                            reason: "com.veildawn.veil.activeWork")
        let browser = BrowserService(configuration: Self.browserConfiguration(configuration), processor: processor,
                                     environment: { environment.current },
                                     processStarted: { stamp in ledger.started(stamp, kind: "browser", owner: "host") },
                                     accessStore: SurfaceAccessStore(store: store))
        let mcpPortBox = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let mobiles = MobileDevices { MobileTools(environment: environment.current, observer: ledger) }
        var hostTools = HostToolDispatcher(
            processor: processor, store: store, workBoard: workBoard, shareInbox: shareInbox,
            waitManager: waitManager, executionWindows: executionWindows,
            secretService: secretService, scheduledTasks: scheduledTasks,
            environment: { threadID in
                let record = await processor.read { state -> InstanceRecord? in
                    guard let thread = state.threads[threadID] else { return nil }
                    return state.instances[thread.selection.instance]
                }
                return try await library.shellVariables(for: record)
            },
            mcpPort: { mcpPortBox.withLock { $0 } },
            observer: ledger, mobiles: mobiles
        )
        hostTools.team = team
        hostTools.answerWait = configuration.memberAnswerWait
        let executable = EmbeddedBrowserKernel.currentExecutablePath().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        let bridgePath = configuration.mcpBridgeExecutable ?? (executable?.lastPathComponent == "veild" ? executable?.path : nil)
        let inboundMCP = InboundMCPService(
            store: store,
            processor: processor,
            vault: configuration.inboundMCPSecretVault ?? KeychainSecretVault(service: "com.veildawn.veil.inbound-mcp"),
            appVersion: configuration.appVersion,
            dataDirectory: configuration.dataDirectory
        )
        let mcp = try? HostMCPServer(browser: browser, hostTools: hostTools, inbound: inboundMCP, bridgeExecutable: bridgePath)
        mcpPortBox.withLock { $0 = mcp?.port ?? 0 }
        if let mcp {
            await inboundMCP.writeDiscoveryFile(url: mcp.inboundURL)
        }
        let context = HostContext(processor: processor, store: store, drivers: drivers, environment: environment, hostID: hostID,
                                  appVersion: configuration.appVersion, dataDirectory: configuration.dataDirectory, observer: ledger, library: library,
                                  manifest: activeManifest, loginPollInterval: configuration.loginPollInterval, loginTimeout: configuration.loginTimeout, browser: browser, mcp: mcp,
                                  inboundMCP: inboundMCP, mcpBridgeExecutable: bridgePath,
                                  workBoard: workBoard, shareInbox: shareInbox, executionWindows: executionWindows,
                                  waitManager: waitManager, secretService: secretService, scheduledTasks: scheduledTasks, team: team,
                                  eventRules: eventRules,
                                  keepAwake: keepAwake, mobiles: mobiles)
        await context.webhook.setFireHandler { req in
            try await context.fireTrigger(req, commandID: CommandID.make().rawValue, origin: .local)
        }
        await context.webhook.startIfEnabled()
        let pump = EventPump { batch in
            do { try await processor.submit(.agentEvents(batch)) } catch {
                Logger(subsystem: "com.veildawn.veil.veild", category: "host").error("agent events rejected: \(String(describing: error), privacy: .public)")
            }
        }
        let traces = configuration.traceProtocol ? data.path(DataDirectory.traces) : nil
        if let traces { try fileManager.createDirectory(atPath: traces, withIntermediateDirectories: true) }
        let sessions = SessionManager(drivers: drivers, pump: pump, library: library,
                                      instance: { id in await processor.read { $0.instances[id] } },
                                      observer: ledger, traceDirectory: traces, diagnostics: context.diagnostics, mcp: mcp,
                                      commandOutput: context.commandOutput, blobs: context.blobs,
                                      turnLaunchState: { turnID in
                                          await processor.read { state in
                                              guard let turn = state.turns[turnID] else {
                                                  return SessionManager.TurnLaunchState(isActive: false)
                                              }
                                              let active = turn.status == .starting || turn.status == .running || turn.status == .waitingRequest
                                              guard let thread = state.threads[turn.threadID],
                                                    let instance = state.instances[turn.selection.instance],
                                                    let effectiveMode = try? instance.executionMode(thread.runtimeMode, role: turn.role) else {
                                                  return SessionManager.TurnLaunchState(isActive: active, modeUnavailable: true)
                                              }
                                              return SessionManager.TurnLaunchState(
                                                  isActive: active,
                                                  isInterruptRequested: turn.interruptRequested,
                                                  runtimeMode: effectiveMode,
                                                  toolScope: .init(thread: thread, turn: turn)
                                              )
                                          }
                                      })
        context.instanceCloser.withLock { $0 = { id in await sessions.closeInstance(id) } }
        context.sessionRollback.withLock { $0 = { sessionID, threadID, instanceID, driver, path, selection, mode, nativeID, turns in
            try await sessions.rollback(sessionID: sessionID, threadID: threadID, instanceID: instanceID, driver: driver,
                                        workspacePath: path, selection: selection, runtimeMode: mode,
                                        resumeNativeSessionID: nativeID, turns: turns)
        } }
        let promptSummary: @Sendable (ItemID) -> String? = { itemID in
            guard let text = try? store.itemText(itemID) else { return nil }
            let line = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            guard let line else { return nil }
            return line.count > 200 ? String(line.prefix(199)) + "…" : line
        }
        let liveStats = LiveChangeStatsTracker(
            processor: processor,
            workspace: { context.workspace() },
            debounce: configuration.liveChangeStatsDebounce,
            minInterval: configuration.liveChangeStatsMinInterval,
            pollInterval: configuration.liveChangeStatsPollInterval
        )
        // Members are named as they are now, whatever they were called when they spoke (MA-50).
        let memberNames: @Sendable (Set<String>) async -> [String: String] = { ids in await team.names(of: ids) }
        worker.start(executor: HostEffectExecutor(sessions: sessions, workspace: { context.workspace() },
                                                  handoffs: HandoffReader(store: store, memberNames: memberNames),
                                                  threadRefs: ThreadRefReader(store: store, memberNames: memberNames), promptSummary: promptSummary,
                                                  // A team member's identity and handbook are read when its turn starts (MA-50).
                                                  briefing: MemberBriefing(
                                                      brief: { effect in try await context.team.brief(for: effect) },
                                                      heard: { session in await processor.read { $0.sessions[session]?.briefDigest } },
                                                      record: { session, digest in
                                                          _ = try? await processor.submit(.chat(.briefHeard(session: session, digest: digest)), origin: .system)
                                                      }),
                                                  summarize: { id, turn in await context.summarize(id, turn: turn) },
                                                  generateTitle: { tid, taskID, prompt in await context.generateImmediateTitle(threadID: tid, taskID: taskID, prompt: prompt) },
                                                  taskDelivered: { taskID, delID in await context.handleTaskDelivered(taskID: taskID, deliveryID: delID) },
                                                  verifyPipeline: { id, attempt in await context.verifyPipeline(id, attempt: attempt) },
                                                  setupWorktree: { root, path, threadID in try await context.runTrustedSetup(root: root, path: path, threadID: threadID) },
                                                  onTurnBaseline: { threadID, path in await liveStats.seedBaseline(threadID: threadID, workspacePath: path) },
                                                  resolveAttributedPaths: { threadID, turnID in
                                                      await liveStats.flushAttribution(threadID: threadID, turnID: turnID)
                                                      return await processor.read { state in
                                                          guard let thread = state.threads[threadID],
                                                                thread.workspaceMode == .main else { return (nil, nil) }
                                                          return (thread.attributedPaths ?? [], state.turns[turnID]?.attributedPaths ?? [])
                                                      }
                                                  })) { envelope in
            try await processor.submit(envelope)
        }

        let host = VeilHost(context: context, sessions: sessions, pump: pump, worker: worker, listener: listener, lease: lease)
        await scheduledTasks.start()
        await team.start()
        await eventRules.start()
        let liveStatsTask = Task.detached { await liveStats.run() }
        host.backgroundTasks.withLock { $0.append(liveStatsTask) }
        host.backgroundTasks.withLock { $0.append(Task.detached { await context.runHistorySync() }) }
        serving = true
        if let listener {
            let acceptTask = Task.detached {
                for await connection in listener.connections {
                    if Task.isCancelled { break }
                    if case let .localUser(_, pid) = connection.peer.kind {
                        guard let pid, !ledger.isTrackedSubprocess(pid) else {
                            host.log.warning("rejected local peer pid \(pid ?? -1, privacy: .public)")
                            connection.close()
                            continue
                        }
                    }
                    host.serve(connection)
                }
            }
            host.backgroundTasks.withLock { $0.append(acceptTask) }
        }
        if let stored = try? store.setting(HostPower.key, as: Int.self), let policy = VPSleepPolicy(rawValue: stored),
           [.active, .pluggedIn, .never].contains(policy) {
            await context.power.configure(policy)
        }
        let budgets = Task.detached {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let (active, due, resetsDue) = await context.processor.read { state in
                    let now = Date()
                    return (
                        state.turns.values.contains { $0.status.isActive } || state.threads.values.contains { $0.pipeline?.commandAttempt != nil },
                        state.delegationDue(at: now),
                        state.resetResumesDue(at: now)
                    )
                }
                let window = await context.executionWindows.hasActiveJobs
                await context.power.update(active || window)
                if due {
                    _ = try? await context.processor.submit(.checkDelegationBudgets, origin: .system)
                }
                if resetsDue {
                    _ = try? await context.processor.submit(.triggerDueResetResumes, origin: .system)
                }
            }
        }
        host.backgroundTasks.withLock { $0.append(budgets) }
        let mobileReaper = Task.detached {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                await context.mobiles.reap()
            }
        }
        host.backgroundTasks.withLock { $0.append(mobileReaper) }
        let reapInterval = configuration.sessionReapInterval
        let activeTimeout = Double(configuration.sessionIdleTimeout.components.seconds)
            + Double(configuration.sessionIdleTimeout.components.attoseconds) / 1e18
        let parkedTimeout = Double(configuration.parkedSessionIdleTimeout.components.seconds)
            + Double(configuration.parkedSessionIdleTimeout.components.attoseconds) / 1e18
        let reapTask = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: reapInterval)
                if Task.isCancelled { break }
                let now = Date()
                _ = try? await context.processor.submit(
                    .reapIdleSessions(activeCutoff: now.addingTimeInterval(-activeTimeout),
                                      parkedCutoff: now.addingTimeInterval(-parkedTimeout)),
                    origin: .system
                )
                _ = try? await context.processor.submit(.evaluateIdleCompactions(idleThreshold: 300), origin: .system)
            }
        }
        host.backgroundTasks.withLock { $0.append(reapTask) }
        if configuration.probeOnStart {
            let probeTask = Task.detached { _ = try? await context.probe(startup: true) }
            host.backgroundTasks.withLock { $0.append(probeTask) }
        }
        return host
    }

    /// Serves one VP connection until it closes. Only local processes of the
    /// same user reach the socket (§12.2).
    public func serve(_ transport: any FrameTransport) {
        let id = UUID()
        let connection = Connection(transport: transport, host: context)
        let accepted = connectionState.withLock { state -> Bool in
            guard !state.shuttingDown else { return false }
            state.connections[id] = connection
            return true
        }
        guard accepted else {
            transport.close()
            return
        }
        Task.detached { [weak self] in
            await connection.run()
            _ = self?.connectionState.withLock { $0.connections.removeValue(forKey: id) }
        }
    }

    public func probeProviders() async throws { try await context.probe() }

    public func shutdown() async {
        let activeConnections = connectionState.withLock { state -> [Connection]? in
            guard !state.shuttingDown else { return nil }
            state.shuttingDown = true
            let list = Array(state.connections.values)
            state.connections.removeAll()
            return list
        }
        guard let activeConnections else { return }
        let hooks = shutdownHooks.withLock { hooks -> [@Sendable () -> Void] in
            defer { hooks.removeAll() }
            return hooks
        }
        for hook in hooks { hook() }
        let tasks = backgroundTasks.withLock { tasks -> [Task<Void, Never>] in
            defer { tasks.removeAll() }
            return tasks
        }
        for task in tasks { task.cancel() }
        listener?.close()
        for connection in activeConnections { connection.close() }
        for task in tasks { await task.value }
        await context.harvester.stop()
        await context.setup.cancelAll()
        await context.scheduledTasks.stop()
        await context.team.stop()
        await context.eventRules.stop()
        await context.webhook.stop()
        await context.waitManager.stop()
        await context.power.stop()
        await context.mobiles.reap(stop: true)
        await context.executionWindows.stop()
        await context.shareInbox.stop()
        await worker.stop()
        await sessions.closeAll()
        await context.terminals.shutdownAll()
        await context.browser?.shutdown()
        await context.inboundMCP?.removeDiscoveryFile()
        context.mcp?.stop()
        await pump.stop()
        lease.release()
    }

    /// The kernel component: an explicit development path, else the copy embedded in Veil.app (§10.4).
    static func browserConfiguration(_ configuration: Configuration, hostExecutablePath: String? = EmbeddedBrowserKernel.currentExecutablePath()) -> BrowserKernelConfiguration? {
        let data = configuration.dataDirectory as NSString
        let app = configuration.browserApp ?? hostExecutablePath.flatMap { EmbeddedBrowserKernel.appPath(hostExecutablePath: $0) }
        guard let app else { return nil }
        return BrowserKernelConfiguration(appPath: URL(fileURLWithPath: app).standardizedFileURL.path, rootDirectory: data.appendingPathComponent(DataDirectory.browserProfiles),
                                          downloadsDirectory: data.appendingPathComponent(DataDirectory.downloads),
                                          logPath: data.appendingPathComponent(DataDirectory.browserLog))
    }
}

enum EmbeddedBrowserKernel {
    static let appName = "veil-browser"

    static func currentExecutablePath() -> String? {
        var length = UInt32(PATH_MAX)
        var buffer = [CChar](repeating: 0, count: Int(length))
        if _NSGetExecutablePath(&buffer, &length) != 0 {
            buffer = [CChar](repeating: 0, count: Int(length))
            guard _NSGetExecutablePath(&buffer, &length) == 0 else { return nil }
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `veild` and `veil-browser` both ship in `Veil.app/Contents/MacOS`; the
    /// browser component's CEF framework and helpers occupy the app's standard
    /// `Contents/Frameworks` location, so the app bundle itself is the component root.
    static func appPath(hostExecutablePath: String) -> String? {
        let executable = URL(fileURLWithPath: hostExecutablePath).resolvingSymlinksInPath().standardizedFileURL
        let macos = executable.deletingLastPathComponent()
        let contents = macos.deletingLastPathComponent()
        guard macos.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" else { return nil }
        let kernel = macos.appendingPathComponent(appName).path
        return FileManager.default.isExecutableFile(atPath: kernel) ? contents.deletingLastPathComponent().path : nil
    }
}

extension InstallSource {
    init(_ ownership: InstallOwnership) {
        switch ownership {
        case .standalone: self = .standalone
        case .homebrew: self = .homebrew
        case .packageManager: self = .packageManager
        case .versionManager: self = .versionManager
        case .unknown: self = .unknown
        }
    }
}
