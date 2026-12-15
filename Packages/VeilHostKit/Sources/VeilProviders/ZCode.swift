import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// ZCode (z.ai) via `zcode app-server --stdio`, the NDJSON protocol the
/// desktop host uses (zai-org/ZCode `docs/design/v2/zcode-protocol-agent-server.md`).
/// The CLI ships inside ZCode.app as a Node bundle; like the desktop, Veil runs
/// it with the app's own Electron runtime (`ELECTRON_RUN_AS_NODE=1`), so no
/// separate Node install is needed and the binary is exactly the vendor's own.
///
/// The adapter speaks the legacy `session/*` surface: it is fully implemented
/// in the shipping CLI, its wire compatibility is deliberately maintained
/// (the bot channels consume it), and it matches Veil's driver model. The V4
/// command/projection surface is the desktop's newer path and still marked
/// unfrozen upstream; moving to it is a follow-up.
public struct ZCodeDriver: ProviderDriver {
    public let kind = "zcode"
    /// Oldest CLI whose protocol surface this adapter was verified against (0.18.x, desktop 4.1.2).
    public static let minimumVersion = SemanticVersion("0.18.0")!
    public static let isolation = AgentIsolation("0.18.4", ".zcode/skills",
                                                 homeDirectories: [".zcode", ".zcode/v2"],
                                                 homePathVariables: [
                                                    "ZCODE_PERSONAL_PROVIDER_CONFIG_FILE": ".zcode/v2/provider_config.json",
                                                    "ZCODE_DATA_BASE_DIR": "",
                                                    "ZCODE_STORAGE_DIR": ".zcode",
                                                 ],
                                                 staticVariables: ["ZCODE_CREDENTIALS_FILE": ""],
                                                 usesShortSocketTempDir: true)
    public static let descriptor = DriverDescriptor(supportsPassiveLoginCheck: false,
                                                  receivesBuiltinMCP: true,
                                                  supportsCatalogHarvest: true,
                                                  harvestsSlashCommands: true,
                                                  executable: "zcode",
                                                  defaultDirectories: [],
                                                  minimumVersion: minimumVersion,
                                                  isolation: isolation)
    public var descriptor: DriverDescriptor { Self.descriptor }
    private let pool = ZCodeServerPool()

    public init() {}

    public static var capabilities: Capabilities {
        var capabilities = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        capabilities.modeSupport = [
            .supervised: RuntimeModeSupport(nativeID: "build"),
            .autoAcceptEdits: RuntimeModeSupport(nativeID: "edit"),
            .auto: RuntimeModeSupport(nativeID: "guarded"),
            .fullAccess: RuntimeModeSupport(nativeID: "yolo"),
        ]
        capabilities.resume = true
        capabilities.modelSwitchInSession = true
        capabilities.usageReporting = true
        capabilities.accountUsage = true
        capabilities.imageInput = true
        capabilities.nativeSubagents = true
        capabilities.mcp = .http
        // No mid-turn interjection on the legacy surface (a second `session/send`
        // is rejected with -32010); queued input is the engine's own path.
        capabilities.steer = false
        return capabilities
    }

    /// The pieces of a ZCode.app install the CLI needs. The "executable" of
    /// this driver is the app bundle; a user override may point at the .app or
    /// directly at the bundled `zcode.cjs`.
    public struct Installation: Sendable, Equatable {
        public var appBundle: String
        public var helper: String
        public var cliBundle: String
        public var providerConfig: String

        public init?(appBundle: String) {
            let helper = appBundle + "/Contents/Frameworks/ZCode Helper.app/Contents/MacOS/ZCode Helper"
            let cli = appBundle + "/Contents/Resources/glm/zcode.cjs"
            let config = appBundle + "/Contents/Resources/config/provider/zcode-builtin.json"
            guard FileManager.default.isExecutableFile(atPath: helper),
                  FileManager.default.fileExists(atPath: cli),
                  FileManager.default.fileExists(atPath: config) else { return nil }
            self.appBundle = appBundle
            self.helper = helper
            self.cliBundle = cli
            self.providerConfig = config
        }
    }

    public static func locate(override: String?) -> Installation? {
        if let override, !override.isEmpty {
            if override.hasSuffix(".cjs"), let range = override.range(of: "/Contents/Resources/") {
                // …/ZCode.app/Contents/Resources/glm/zcode.cjs → the .app is the prefix.
                if let installation = Installation(appBundle: String(override[..<range.lowerBound])) { return installation }
            } else {
                let app = override.hasSuffix(".app") ? override : override + "/ZCode.app"
                if let installation = Installation(appBundle: app) { return installation }
            }
            return nil
        }
        for candidate in ["/Applications/ZCode.app", NSHomeDirectory() + "/Applications/ZCode.app"] {
            if let installation = Installation(appBundle: candidate) { return installation }
        }
        return nil
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        guard let installation = Self.locate(override: context.executablePath) else {
            return ProbeResult(state: .notInstalled, capabilities: Self.capabilities)
        }
        guard ZCodeStandalone.isIsolated(context.environment, for: context.instanceID) else {
            return ProbeResult(state: .error, capabilities: Self.capabilities, error: DomainError(VPErrorCode.isolationFailed))
        }
        var environment = context.environment
        environment["ELECTRON_RUN_AS_NODE"] = "1"
        guard let output = try? await CommandRunner.run(installation.helper, [installation.cliBundle, "--version"],
                                                        environment: environment, timeout: .seconds(20)),
              output.succeeded, let version = SemanticVersion(output.stdout)
        else {
            return ProbeResult(state: .error, executablePath: installation.appBundle, capabilities: Self.capabilities,
                               error: DomainError("provider.probe_failed", ["driver": kind, "step": "version"]))
        }
        if let blocked = AgentIsolation.rejected(context, driver: kind, version: version, path: installation.appBundle, isolation: Self.isolation) { return blocked }
        guard version >= Self.minimumVersion else {
            return ProbeResult(state: .versionTooLow, version: version.description, executablePath: installation.appBundle,
                               capabilities: Self.capabilities,
                               error: DomainError(VPErrorCode.providerVersionTooLow, ["driver": kind, "minimum": Self.minimumVersion.description],
                                                  recovery: [.runSetup(instance: context.instanceID, driver: kind)]))
        }
        var capabilities = Self.capabilities
        if let catalog = installation.standaloneCatalog {
            capabilities.accountLoginTargets = catalog.targets
            var seen = Set<String>()
            capabilities.appAccountModelExamples = catalog.models.compactMap {
                let id = ZCodeMapping.modelRef($0.id, effort: nil)["modelId"]?.string ?? ""
                return !id.isEmpty && seen.insert(id).inserted ? id : nil
            }
        }
        return ProbeResult(state: .ready, version: version.description, executablePath: installation.appBundle,
                           capabilities: capabilities)
    }

    public func verifyInstallation(_ context: ProbeContext, isolation: AgentIsolation) async throws {
        guard let bundle = Self.locate(override: context.executablePath) else {
            throw DomainError(VPErrorCode.providerNotInstalled)
        }
        var env = context.environment
        env["ELECTRON_RUN_AS_NODE"] = "1"
        guard let output = try? await CommandRunner.run(bundle.helper, [bundle.cliBundle, "--version"], environment: env, timeout: .seconds(15)),
              output.succeeded, let version = SemanticVersion(output.stdout), isolation.supports(version) else {
            throw DomainError(VPErrorCode.isolationUnsupported, ["driver": kind])
        }
    }

    public func prepareSetupLaunch(_ request: SetupLaunchRequest) throws -> PreparedSetupLaunch {
        guard request.isolated else {
            guard let executable = request.executable else {
                throw DomainError(VPErrorCode.setupExecutableMissing, ["command": request.commandDisplay])
            }
            return PreparedSetupLaunch(executable: executable, arguments: request.arguments,
                                       environment: request.environment, versionArguments: request.versionArguments)
        }
        guard let zcode = Self.locate(override: request.executableOverride) else {
            throw DomainError(VPErrorCode.providerNotInstalled)
        }
        var args = request.arguments
        if request.kind == .login {
            let runtime = try ZCodeStandalone(installation: zcode, environment: request.environment, instance: request.instanceID)
            args.insert(runtime.cli, at: 0)
            let target = request.arguments.last
            return PreparedSetupLaunch(executable: zcode.helper, arguments: args, environment: runtime.environment,
                                       versionArguments: [runtime.cli, "--version"], retention: runtime) { code in
                guard code == 0, let target else { return }
                try runtime.recordSuccessfulLogin(target: target)
            }
        } else {
            args.insert(zcode.cliBundle, at: 0)
            let env = try ZCodeStandalone.launchEnvironment(request.environment, for: request.instanceID, installation: zcode, setup: true)
            return PreparedSetupLaunch(executable: zcode.helper, arguments: args, environment: env,
                                       versionArguments: [zcode.cliBundle, "--version"])
        }
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        guard let installation = Self.locate(override: request.executablePath) else {
            throw ProviderFailure(VPErrorCode.providerNotInstalled, ["driver": kind])
        }
        guard ZCodeStandalone.isIsolated(request.environment, for: request.instanceID) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        if let id = request.selection.model, id.hasPrefix("account:"), request.selectedModel?.supportsInteractiveApproval != true {
            guard let model = installation.standaloneCatalog?.activated(in: request.environment)?.models.first(where: { $0.id == id }) else {
                throw ZCodePlanCatalog.unavailable
            }
            return ZCodePromptSession(installation: installation, request: request, model: model)
        }
        let server = try await pool.server(for: request, installation: installation)
        do {
            return try await server.openSession(request)
        } catch {
            await pool.releaseIfEmpty(server)
            throw error
        }
    }

    public func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        try await ZCodeAccountUsage.fetch(context)
    }

    public func closeInstance(_ instanceID: InstanceID) async {
        await pool.close(instance: instanceID)
    }
}

/// One app-server process per instance and workspace — the same shape the
/// desktop host uses (its CLI processes are per-workspace too).
actor ZCodeServerPool {
    private let pool = AppServerPool<ZCodeAppServer>()

    func releaseIfEmpty(_ server: ZCodeAppServer) async {
        await pool.releaseIfEmpty(server)
    }

    func server(for request: SessionRequest, installation: ZCodeDriver.Installation) async throws -> ZCodeAppServer {
        let stamp = "\(AppServerPool<ZCodeAppServer>.fileStamp(of: installation.helper))|\(AppServerPool<ZCodeAppServer>.fileStamp(of: installation.cliBundle))"
        return try await pool.server(instance: request.instanceID,
                                     stamp: stamp,
                                     revision: request.environmentRevision,
                                     workspace: request.workspacePath) {
            try await ZCodeAppServer.launch(installation: installation, request: request)
        }
    }

    func refresh(_ models: [ModelInfo], for instance: InstanceID) async {
        let active = await pool.activeServers(for: instance)
        await withTaskGroup(of: Void.self) { group in
            for server in active {
                group.addTask { await server.refreshRegistry(models) }
            }
        }
    }

    func close(instance: InstanceID) async {
        await pool.close(instance: instance)
    }
}

final class ZCodeAppServer: PooledServer, Sendable {
    private static let unsupportedAutomationTools: [JSONValue] = ["CronCreate", "CronList", "CronUpdate", "CronDelete", "CronPauseSelf"]

    let rpc: JSONRPCConnection
    private let process: ChildProcess?
    private let plans: ZCodePlanCatalog?
    private let lifecycle = AppServerLifecycle<ZCodeSession>()
    private let stderrTail = StderrTailBuffer()
    private let exitReporter: ProcessExitReporter?
    private let toolDenylistRejected = OSAllocatedUnfairLock(initialState: false)

    static func launch(installation: ZCodeDriver.Installation, request: SessionRequest) async throws -> ZCodeAppServer {
        let environment = try ZCodeStandalone.launchEnvironment(request.environment, for: request.instanceID, installation: installation)
        let process: ChildProcess
        do {
            process = try ChildProcess(executable: installation.helper,
                                       arguments: [installation.cliBundle, "app-server", "--stdio", "--surface", "desktop"],
                                       environment: environment, directory: request.workspacePath)
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "zcode", "reason": "spawn"])
        }
        request.processObserver?.started(process.stamp, kind: "zcode", owner: request.sessionID.rawValue)
        let trace = ProtocolTrace.open(in: request.traceDirectory, diagnostics: request.diagnostics, driver: "zcode", owner: request.sessionID.rawValue)
        return ZCodeAppServer(rpc: JSONRPCConnection(process: process, trace: trace), process: process, observer: request.processObserver, plans: installation.standaloneCatalog?.activated(in: request.environment))
    }

    init(rpc: JSONRPCConnection, process: ChildProcess?, observer: (any ProcessObserver)?,
         exitReporter: ProcessExitReporter? = nil, plans: ZCodePlanCatalog? = nil) {
        self.plans = plans
        self.rpc = rpc
        self.process = process
        self.exitReporter = exitReporter ?? ProcessExitReporter(observer: observer, process: process)
        if let process {
            stderrTail.drain(process.stderr)
        }
        Task.detached { [self] in
            for await message in rpc.incoming { route(message) }
            let status = await process?.wait()
            self.exitReporter?.report()
            await stderrTail.settle()
            let error = ProcessDiagnostics.attach(stderrTail, to: DomainError(
                VPErrorCode.providerProcessExited, ["driver": "zcode", "status": status.map(String.init) ?? "closed"]))
            for session in lifecycle.allSessions { session.exited(error) }
        }
    }

    var isClosed: Bool { rpc.isClosed || lifecycle.isShuttingDown }

    func shutdownNow() async {
        lifecycle.beginShutdown()
        await process?.terminate(grace: .milliseconds(500))
    }

    /// Each warm workspace process owns a separate registry. Let the CLI
    /// reload its own configuration without transferring any credentials.
    func refreshRegistry(_ models: [ModelInfo]) async {
        let result = try? await rpc.request("provider/refreshRegistry", ["reason": "catalog-refresh"], timeout: .seconds(10))
        guard result?["refreshed"]?.bool == true else { return }
        for session in lifecycle.allSessions { session.updateCatalog(models) }
    }

    /// Opens one zcode session for a Veil thread: `session/create` or
    /// `session/resume`, then a live subscription (design doc §v1 methods).
    func openSession(_ request: SessionRequest) async throws -> ZCodeSession {
        try await lifecycle.withOpening {
            let resuming = request.resumeNativeSessionID != nil
            var params: [String: JSONValue] = [
                "workspace": ["workspacePath": .string(request.workspacePath), "workspaceKey": .string(request.workspacePath)],
            ]
            let effort = request.selection.options[VPSelectionOption.effort]
            if resuming {
                // Mode and model are the stored session's own state on resume; the
                // thought level is only a migration hint (zcode-protocol/index.ts).
                if let effort, !effort.isEmpty { params["thoughtLevel"] = .string(effort) }
            } else {
                params["mode"] = .string(ZCodeMapping.mode(request.runtimeMode))
                // A bare model ref can fail before the CLI returns its catalog.
                // Without an override, select the model in startTurn using the
                // live catalog from this same session, before sending any input.
                if let model = request.selection.model, let effort, !effort.isEmpty {
                    params["model"] = ZCodeMapping.modelRef(model, effort: effort)
                    params["thoughtLevel"] = .string(effort)
                }
            }
            // The host MCP server over HTTP (§7.2): the token travels on stdin, never on a command line.
            let servers = request.acpMCPServers(http: true)
            if !servers.isEmpty { params["mcpServers"] = .array(servers) }
            if !toolDenylistRejected.withLock({ $0 }) {
                params["toolDenylist"] = .array(Self.unsupportedAutomationTools)
            }
            let result: JSONValue
            let method: String
            if resuming, let resume = request.resumeNativeSessionID {
                params["sessionId"] = .string(resume)
                method = "session/resume"
            } else {
                method = "session/create"
            }
            do {
                result = try await rpc.request(method, .object(params), timeout: .seconds(120))
            } catch let error as JSONRPCConnection.RemoteError {
                if error.message.localizedCaseInsensitiveContains("unrecognized"),
                   error.message.localizedCaseInsensitiveContains("toolDenylist") {
                    toolDenylistRejected.withLock { $0 = true }
                    params.removeValue(forKey: "toolDenylist")
                    do {
                        result = try await rpc.request(method, .object(params), timeout: .seconds(120))
                    } catch let retryError as JSONRPCConnection.RemoteError {
                        throw ZCodeMapping.configurationFailure(retryError, step: method)
                    } catch {
                        throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "zcode"])
                    }
                } else {
                    throw ZCodeMapping.configurationFailure(error, step: method)
                }
            } catch {
                throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "zcode"])
            }
            guard let sessionID = result["session"]?["sessionId"]?.string else {
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "zcode", "step": method])
            }
            // Verified on 0.18.x: signed out, the catalog is empty and no current
            // model exists — nothing can run. Better told now than after the first turn.
            let catalog = result["settings"]?["model"]?["available"]?.array ?? []
            if method == "session/create", catalog.isEmpty, result["settings"]?["model"]?["current"]?.isNull != false {
                _ = try? await rpc.request("session/close", ["sessionId": .string(sessionID)], timeout: .seconds(5))
                throw ProviderFailure(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "zcode"],
                                                  recovery: [.runSetup(instance: request.instanceID, driver: "zcode")]))
            }
            let currentID = ZCodeMapping.currentModelID(result)
            let models = catalog.compactMap { ZCodeMapping.model($0, currentID: currentID) }
            let slashCommands = ZCodeMapping.slashCommands(result["slashCommands"])
            let currentMode = ZCodeMapping.currentMode(result) ?? ZCodeMapping.mode(request.runtimeMode)
            let session = ZCodeSession(server: self, nativeSessionID: sessionID, instanceID: request.instanceID,
                                       currentMode: currentMode, catalog: plans?.merging(models) ?? models,
                                       slashCommands: slashCommands,
                                       currentModel: currentID, currentEffort: ZCodeMapping.currentEffort(result),
                                       systemInstructions: resuming ? nil : request.systemInstructions)
            lifecycle.insert(session, for: sessionID)
            // The subscription carries events from now on; history is already in Veil's own timeline.
            do {
                _ = try await rpc.request("session/subscribe", ["sessionId": .string(sessionID), "deliveryKind": "desktop-continuous"],
                                          timeout: .seconds(30))
            } catch let error as JSONRPCConnection.RemoteError {
                lifecycle.remove(sessionID)
                _ = try? await rpc.request("session/close", ["sessionId": .string(sessionID)], timeout: .seconds(5))
                throw ZCodeMapping.configurationFailure(error, step: "subscribe")
            } catch {
                lifecycle.remove(sessionID)
                _ = try? await rpc.request("session/close", ["sessionId": .string(sessionID)], timeout: .seconds(5))
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "zcode", "step": "subscribe"])
            }
            return session
        }
    }

    func detach(_ sessionID: String) {
        lifecycle.remove(sessionID)
        scheduleIdleShutdownIfEmpty()
    }

    func scheduleIdleShutdownIfEmpty() {
        lifecycle.scheduleIdleShutdownIfEmpty(process: process)
    }

    private func route(_ message: JSONRPCConnection.Incoming) {
        switch message {
        case let .orderedReply(resolve): resolve()
        case let .notification(method, params):
            if method == "session/event", let sessionID = params["sessionId"]?.string,
               let session = lifecycle.session(for: sessionID) {
                session.handle(event: params)
            } else if method == "state.updated", let sessionID = params["sessionId"]?.string,
                      let session = lifecycle.session(for: sessionID) {
                session.handle(stateUpdated: params)
            }
        case let .request(id, method, params):
            switch method {
            case "session/requestRuntimePreferences":
                // Veil has no surface for these product preferences; keep agent subagents
                // foregrounded and disable server-side AskUserQuestion auto-resolution
                // so Veil handles them cleanly (zcode-protocol/index.ts).
                rpc.respond(id: id, result: [
                    "nativeSearchEnhancementsEnabled": false,
                    "toolSearchMode": "off",
                    "totalTokensReminderEnabled": false,
                    "agentAlwaysBackgroundEnabled": false,
                    "memoryEnabled": false,
                    "askUserQuestionAutoResolutionEnabled": false,
                    "modelContextBudgetStrategy": "preflight-v1",
                ])
            case "session/readReplyLanguage":
                // Veil's reply-language preference reaches the model through the
                // system instructions instead (§7.2).
                rpc.respond(id: id, result: ["language": .null], preservingNulls: true)
            case "interaction/requestCredentialCipher":
                // Veil holds no agent credentials and never acts as their cipher
                // (requirements §7.3 C2). Turns do not need this in practice
                // (verified on 0.18.x); when a refresh does, the failure surfaces.
                rpc.respond(id: id, errorCode: -32601, message: "credential cipher unsupported by this client")
            case "interaction/requestPermission", "interaction/requestUserInput":
                if let sessionID = params["sessionId"]?.string, let session = lifecycle.session(for: sessionID),
                   session.handle(request: id, method: method, params: params) {
                    return
                }
                rpc.respond(id: id, errorCode: -32601, message: "unsupported by this client")
            default:
                // Official-MCP auth headers, provider runtime headers, browser
                // control and everything else vendor-internal is never handled
                // by Veil; the CLI degrades those paths itself.
                rpc.respond(id: id, errorCode: -32601, message: "unsupported by this client")
            }
        }
    }
}

final class ZCodeSession: ProviderSession {
    let capabilities = ZCodeDriver.capabilities
    let events: AsyncStream<SessionEvent>
    let nativeSessionID: String
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let server: ZCodeAppServer
    private let instanceID: InstanceID

    private struct PendingRequest {
        var ids: [JSONValue]
        var method: String
        var params: JSONValue
    }

    private struct State {
        var serverMode: String
        var catalog: [ModelInfo] = []
        var defaultModel: String?
        var model: String?
        var effort: String?
        var pending: [String: PendingRequest] = [:]
        var settledRequests: [String: JSONValue] = [:]
        var settledOrder: [String] = []
        var withdrawnRequests: Set<String> = []
        var instructionsPending: String?
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State(serverMode: "build"))

    init(server: ZCodeAppServer, nativeSessionID: String, instanceID: InstanceID, currentMode: String,
         catalog: [ModelInfo], slashCommands: [SlashCommandInfo] = [], currentModel: String?, currentEffort: String?, systemInstructions: String?) {
        self.server = server
        self.nativeSessionID = nativeSessionID
        self.instanceID = instanceID
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
        state.withLock {
            $0.serverMode = currentMode
            $0.catalog = catalog
            // The server-side session state is authoritative (a resumed session
            // keeps its own model whatever the picker says), so per-turn `setModel`
            // only fires on real differences.
            $0.defaultModel = catalog.first(where: \.isDefault)?.id ?? currentModel
            $0.model = currentModel
            $0.effort = currentEffort
            $0.instructionsPending = systemInstructions
        }
        continuation.yield(SessionEvent(.sessionReady(nativeSessionID: nativeSessionID)))
        if !catalog.isEmpty { continuation.yield(SessionEvent(.modelsPublished(catalog))) }
        if !slashCommands.isEmpty { continuation.yield(SessionEvent(.slashCommandsPublished(slashCommands))) }
    }

    private func emit(_ event: AgentEvent, turn: String?) {
        continuation.yield(SessionEvent(event, nativeTurnID: turn))
    }

    func updateCatalog(_ models: [ModelInfo]) {
        state.withLock { $0.catalog = models }
    }

    func startTurn(_ turn: TurnStart) async throws {
        // Model and mode are server-owned session state: switch them before the
        // turn when the selection moved (never persisted to the workspace's
        // zcode-side last-used, which belongs to the user's own product usage).
        let current = state.withLock { (serverMode: $0.serverMode, model: $0.model, defaultModel: $0.defaultModel, catalog: $0.catalog) }
        if let id = turn.selection.model, current.catalog.contains(where: { $0.id == id && !$0.supportsInteractiveApproval }) {
            throw ZCodePlanCatalog.unavailable
        }
        let effort = ZCodeMapping.effort(for: turn.selection, catalog: current.catalog)
        let targetModel = turn.selection.model.flatMap { $0.isEmpty ? nil : $0 } ?? current.defaultModel
        let targetMode = ZCodeMapping.mode(turn.runtimeMode)
        do {
            if targetMode != current.serverMode {
                _ = try await server.rpc.request("session/setMode", ["sessionId": .string(nativeSessionID),
                                                                     "mode": .string(targetMode)])
                state.withLock { $0.serverMode = targetMode }
            }
            if let model = targetModel, model != current.model {
                let result = try await server.rpc.request("session/setModel", ["sessionId": .string(nativeSessionID),
                                                                               "model": ZCodeMapping.modelRef(model, effort: effort),
                                                                               "persistAsWorkspaceLastUsed": false])
                // setModel on 0.18.4 returns only the active model in available.
                // Check the full ref, never replace the catalog with that subset.
                let confirmed = ZCodeMapping.currentModelID(result)
                state.withLock {
                    $0.model = confirmed
                    $0.effort = ZCodeMapping.currentEffort(result)
                }
                guard confirmed == model else {
                    throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "zcode"])
                }
            }
            if let effort, state.withLock({ $0.effort != effort }) {
                _ = try await server.rpc.request("session/setThoughtLevel", ["sessionId": .string(nativeSessionID),
                                                                             "thoughtLevel": .string(effort),
                                                                             "persistAsWorkspaceLastUsed": false])
                state.withLock { $0.effort = effort }
            }
        } catch let failure as ProviderFailure {
            throw failure
        } catch let error as JSONRPCConnection.RemoteError {
            throw ZCodeMapping.configurationFailure(error, step: "configure")
        } catch {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "zcode", "step": "configure"])
        }
        let instructions = state.withLock { $0.instructionsPending }
        var params: [String: JSONValue] = [
            "sessionId": .string(nativeSessionID),
            "content": .string(ZCodeMapping.content(turn.input, instructions: instructions)),
        ]
        let attachments = ZCodeMapping.attachments(turn.input)
        if !attachments.isEmpty { params["attachments"] = .array(attachments) }
        // `inputId` is the protocol's idempotency key; the user message item id is stable.
        if let first = turn.input.first(where: { $0.handoffFrom == nil }) { params["inputId"] = .string(first.itemID.rawValue) }
        do {
            _ = try await server.rpc.request("session/send", .object(params))
            state.withLock { $0.instructionsPending = nil }
        } catch let error as JSONRPCConnection.RemoteError {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "zcode", "message": error.message])
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "zcode"])
        }
        // No synthetic turnStarted here: the stage comes from the real
        // `turn.started` event only (§7.10).
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws {
        let targetMode = ZCodeMapping.mode(mode)
        guard state.withLock({ $0.serverMode != targetMode }) else { return }
        _ = try await server.rpc.request("session/setMode", ["sessionId": .string(nativeSessionID),
                                                             "mode": .string(targetMode)], timeout: .seconds(15))
        state.withLock { $0.serverMode = targetMode }
    }

    func steer(_ input: TurnInput) async throws {
        // Never offered: the capability stays undeclared (a second `session/send`
        // mid-turn is rejected upstream with -32010).
        throw ProviderFailure(VPErrorCode.threadNotRunning)
    }

    func interrupt() async throws {
        _ = try? await server.rpc.request("session/stop", ["sessionId": .string(nativeSessionID)])
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        guard let pending = state.withLock({ $0.pending.removeValue(forKey: nativeRequestID) }) else { throw DecisionSendError.notPending }
        let result: JSONValue? = switch pending.method {
        case "interaction/requestPermission":
            ZCodeMapping.permissionResponse(options: pending.params["options"]?.array ?? [], decision: decision)
        case "interaction/requestUserInput":
            ZCodeMapping.userInputResponse(decision: decision, params: pending.params)
        default:
            nil
        }
        guard let result, !pending.ids.isEmpty else { throw DecisionSendError.notPending }
        state.withLock { state in
            if state.settledRequests[nativeRequestID] == nil {
                state.settledOrder.append(nativeRequestID)
                if state.settledOrder.count > 64 {
                    let evicted = state.settledOrder.removeFirst()
                    state.settledRequests.removeValue(forKey: evicted)
                }
            }
            state.settledRequests[nativeRequestID] = result
        }
        var written = true
        for reqID in pending.ids where !server.rpc.writeResponse(id: reqID, result: result) {
            written = false
        }
        guard written else { throw DecisionSendError.incompleteWrite }
        if decision.kind == .cancel {
            try? await interrupt()
        }
    }

    func close() async {
        let (wasOpen, drained) = state.withLock { state -> (Bool, [PendingRequest]) in
            let wasOpen = !state.closed
            state.closed = true
            let pending = Array(state.pending.values)
            state.pending.removeAll()
            return (wasOpen, pending)
        }
        for pending in drained {
            let reply: JSONValue = pending.method == "interaction/requestPermission"
                ? ["decision": "deny", "reason": "session closed"]
                : ["action": "cancel", "reason": "session closed"]
            for reqID in pending.ids {
                server.rpc.respond(id: reqID, result: reply)
            }
        }
        guard wasOpen else { return }
        _ = try? await server.rpc.request("session/close", ["sessionId": .string(nativeSessionID)], timeout: .seconds(5))
        server.detach(nativeSessionID)
        continuation.finish()
    }

    func exited(_ error: DomainError) {
        let wasOpen = state.withLock { state -> Bool in
            defer { state.closed = true }
            return !state.closed
        }
        guard wasOpen else { return }
        emit(.sessionExited(error), turn: nil)
        continuation.finish()
    }

    // MARK: Inbound

    private let translation = ZCodeEvents()

    func handle(stateUpdated params: JSONValue) {
        guard let patch = params["patch"], patch.object != nil else { return }
        state.withLock { state in
            if let mode = patch["mode"]?["current"]?.string {
                state.serverMode = mode
            }
            if let model = patch["model"]?["current"],
               let provider = model["providerId"]?.string,
               let modelID = model["modelId"]?.string {
                state.model = "\(provider)/\(modelID)"
            }
            if let effort = patch["model"]?["current"]?["options"]?["reasoningLevel"]?.string
                ?? patch["thoughtLevel"]?["current"]?.string {
                state.effort = effort
            }
        }
    }

    func handle(event envelope: JSONValue) {
        let type = envelope["type"]?.string
        if type == "permission.resolved" || type == "userInput.resolved" {
            guard let id = envelope["payload"]?["requestId"]?.string else { return }
            let removed = state.withLock { state -> Bool in
                if state.withdrawnRequests.count > 128 { state.withdrawnRequests.removeAll() }
                state.withdrawnRequests.insert(id)
                return state.pending.removeValue(forKey: id) != nil
            }
            if removed {
                emit(.requestWithdrawn(nativeRequestID: id), turn: envelope["turnId"]?.string)
            }
            return
        }
        if type == "session.updated", let payload = envelope["payload"],
           let mode = payload["mode"]?.string, let planEnabled = payload["planEnabled"]?.bool {
            state.withLock { $0.serverMode = planEnabled ? "plan" : mode }
        }
        translation.handle(envelope, instance: instanceID, model: state.withLock { $0.model }) {
            continuation.yield($0)
        }
    }

    /// Returns false when the request is not one Veil presents to a human.
    func handle(request id: JSONValue, method: String, params: JSONValue) -> Bool {
        guard let requestID = params["requestId"]?.string else { return false }
        enum Action {
            case reply(JSONValue)
            case duplicate
            case open
        }
        let action = state.withLock { state -> Action in
            if let cached = state.settledRequests[requestID] {
                return .reply(cached)
            }
            if state.withdrawnRequests.contains(requestID) {
                return .reply(method == "interaction/requestPermission" ? ["decision": "deny"] : ["action": "decline"])
            }
            if var existing = state.pending[requestID] {
                existing.ids.append(id)
                state.pending[requestID] = existing
                return .duplicate
            }
            state.pending[requestID] = PendingRequest(ids: [id], method: method, params: params)
            return .open
        }
        switch action {
        case let .reply(cached):
            server.rpc.respond(id: id, result: cached)
            return true
        case .duplicate:
            return true
        case .open:
            break
        }
        let request: AgentRequest
        switch method {
        case "interaction/requestPermission":
            request = ZCodeMapping.permissionRequest(id: requestID, params: params)
        case "interaction/requestUserInput":
            request = ZCodeMapping.userInputRequest(id: requestID, params: params)
        default:
            state.withLock { _ = $0.pending.removeValue(forKey: requestID) }
            return false
        }
        emit(.requestOpened(request), turn: params["turnId"]?.string)
        return true
    }
}

extension ZCodeDriver {
    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        guard ZCodeStandalone.isIsolated(context.environment, for: context.instanceID) else {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.isolationFailed))
        }
        guard let installation = Self.locate(override: context.executablePath) else {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotInstalled, ["driver": kind]))
        }
        guard let environment = try? ZCodeStandalone.launchEnvironment(context.environment, for: context.instanceID, installation: installation) else {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.isolationFailed))
        }
        let result: HarvestResult
        do {
            result = try await withManagedProcess(
                executable: installation.helper,
                arguments: [installation.cliBundle, "app-server", "--stdio", "--surface", "desktop"],
                environment: environment,
                directory: context.workspacePath,
                driver: kind,
                owner: context.instanceID.rawValue,
                observer: context.processObserver,
                drainStderr: false
            ) { process, exitReporter in
                // The server object answers the CLI's reverse requests; its reader shares
                // the same ProcessExitReporter so the observer never sees duplicate exits.
                let server = ZCodeAppServer(rpc: JSONRPCConnection(process: process), process: process,
                                            observer: context.processObserver, exitReporter: exitReporter)
                let plans = installation.standaloneCatalog?.activated(in: context.environment)
                do {
                    let harvested = try await Self.harvestResult(rpc: server.rpc, workspace: context.workspacePath, instance: context.instanceID)
                    return HarvestResult(models: plans?.merging(harvested.models) ?? harvested.models, slashCommands: harvested.slashCommands)
                } catch let failure as ProviderFailure {
                    // An empty desktop registry says nothing about an independent CLI login.
                    if failure.error.code == VPErrorCode.providerNotLoggedIn, let plans {
                        return HarvestResult(models: plans.merging([]))
                    }
                    return HarvestResult(models: [], error: failure.error)
                } catch {
                    return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind]))
                }
            }
        } catch let failure as ProviderFailure {
            result = HarvestResult(models: [], error: failure.error)
        } catch {
            result = HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind]))
        }
        if !result.models.isEmpty { await pool.refresh(result.models, for: context.instanceID) }
        return result
    }

    /// The wire dance, isolated from process management so tests can drive it
    /// over a scripted connection: one scratch `session/create`, the catalog it
    /// publishes, then a best-effort close. No turn is ever sent.
    static func harvest(rpc: JSONRPCConnection, workspace: String, instance: InstanceID) async throws -> [ModelInfo] {
        try await harvestResult(rpc: rpc, workspace: workspace, instance: instance).models
    }

    static func harvestResult(rpc: JSONRPCConnection, workspace: String, instance: InstanceID) async throws -> (models: [ModelInfo], slashCommands: [SlashCommandInfo]) {
        let result: JSONValue
        do {
            result = try await rpc.request("session/create", .object([
                "workspace": ["workspacePath": .string(workspace), "workspaceKey": .string(workspace)],
                "mode": "build",
            ]), timeout: .seconds(120))
        } catch let error as JSONRPCConnection.RemoteError {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "zcode", "step": "session/create", "message": error.message])
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "zcode"])
        }
        guard let sessionID = result["session"]?["sessionId"]?.string else {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "zcode", "step": "session/create"])
        }
        // Closing releases the session server-side; nothing is persisted either
        // way (verified 2026-12-09: `session/list` is unchanged by an empty session).
        _ = try? await rpc.request("session/close", ["sessionId": .string(sessionID)], timeout: .seconds(10))
        // Signed out, the catalog is empty and no current model exists (0.18.x) —
        // the login state a passive probe cannot see.
        let catalog = result["settings"]?["model"]?["available"]?.array ?? []
        if catalog.isEmpty, result["settings"]?["model"]?["current"]?.isNull != false {
            throw ProviderFailure(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "zcode"],
                                              recovery: [.runSetup(instance: instance, driver: "zcode")]))
        }
        let currentID = ZCodeMapping.currentModelID(result)
        return (catalog.compactMap { ZCodeMapping.model($0, currentID: currentID) },
                ZCodeMapping.slashCommands(result["slashCommands"]))
    }
}
