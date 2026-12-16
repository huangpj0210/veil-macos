import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Codex via `codex app-server` (JSON-RPC on stdio, §7.4). One app-server
/// process per agent instance hosts all of that instance's threads.
public struct CodexDriver: ProviderDriver {
    public let kind = "codex"
    /// Oldest CLI whose app-server surface this adapter was verified against.
    public static let minimumVersion = SemanticVersion("0.147.0")!
    public static let defaultDirectories = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin"]
    public static let isolation = AgentIsolation("0.175.0", ".agents/skills",
                                                 homeDirectories: [".codex"],
                                                 homePathVariables: ["CODEX_HOME": ".codex"])
    public static let descriptor = DriverDescriptor(receivesBuiltinMCP: true,
                                                  executable: "codex",
                                                  defaultDirectories: defaultDirectories,
                                                  minimumVersion: minimumVersion,
                                                  isolation: isolation,
                                                  apiKeySupport: .vendorCLILogin(envLabel: "OPENAI_API_KEY",
                                                                                 loginArguments: ["login", "--with-api-key"],
                                                                                 logoutArguments: ["logout"]),
                                                  cloudProviderSupport: CloudProviderSupport(providers: ["azure"]))
    public var descriptor: DriverDescriptor { Self.descriptor }
    private let pool = CodexServerPool()

    public init() {}

    public static var capabilities: Capabilities {
        var capabilities = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        capabilities.supervisedReadOnly = true
        capabilities.modeSupport = [
            .supervised: RuntimeModeSupport(nativeID: "approvalPolicy=untrusted; approvalsReviewer=user; sandbox=read-only"),
            .autoAcceptEdits: RuntimeModeSupport(nativeID: "approvalPolicy=on-request; approvalsReviewer=user; sandbox=workspace-write"),
            .auto: RuntimeModeSupport(nativeID: "approvalPolicy=on-request; approvalsReviewer=auto_review; sandbox=workspace-write"),
            .fullAccess: RuntimeModeSupport(nativeID: "approvalPolicy=granular; approvalsReviewer=user; sandbox=danger-full-access"),
        ]
        capabilities.mcp = .http
        capabilities.steer = true
        capabilities.resume = true
        capabilities.rollback = true
        capabilities.modelSwitchInSession = true
        capabilities.systemInstructions = true
        capabilities.usageReporting = true
        capabilities.accountUsage = true
        capabilities.compaction = true
        capabilities.imageInput = true
        capabilities.nativeSubagents = true
        capabilities.apiKeyEnvVar = Self.descriptor.apiKeySupport?.environmentVariableLabel
        capabilities.cloudProviders = Self.descriptor.cloudProviderSupport?.providers
        return capabilities
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        let cli: VerifiedCLI
        switch await probeStandardCLI(context, capabilities: Self.capabilities) {
        case .ready(let verified): cli = verified
        case .failed(let result): return result
        }
        // `codex login status` is passive: it reads the local auth state only.
        let login = try? await CommandRunner.run(cli.path, ["login", "status"], environment: context.environment, timeout: .seconds(20))
        let probeData = await Self.listModels(executable: cli.path, environment: context.environment,
                                              instanceID: context.instanceID, observer: context.processObserver)
        let hasAzureCloud = context.environment["AZURE_OPENAI_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if login?.exitCode != 0 && probeData.requiresOpenaiAuth != false && !hasAzureCloud {
            return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                               error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind],
                                                  recovery: [.runSetup(instance: context.instanceID, driver: kind)]))
        }
        let account = probeData.account ?? (hasAzureCloud ? AccountInfo(kind: "azure") : (login?.stdout.localizedCaseInsensitiveContains("API key") == true ? AccountInfo(kind: "api_key") : nil))
        return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                           models: probeData.models, slashCommands: probeData.slashCommands, account: account)
    }

    /// `initialize` + `model/list` on a short-lived app-server. Verified on
    /// 0.147.0 to start no session and no MCP server. Hidden models come too,
    /// flagged, so pickers can offer them behind "show more". The same server
    /// answers `account/read` (with `refreshToken: false`, so no credential is
    /// refreshed) and `account/rateLimits/read` for the agent card.
    static func listModels(executable: String, environment: [String: String],
                           instanceID: InstanceID = InstanceID("probe"),
                           observer: (any ProcessObserver)? = nil) async -> (models: [ModelInfo], slashCommands: [SlashCommandInfo], account: AccountInfo?, requiresOpenaiAuth: Bool?) {
        do {
            return try await withProbeServer(executable: executable, environment: environment,
                                             instanceID: instanceID, observer: observer) { rpc in
                // Account data is optional for a general readiness probe, but checked first to avoid extra RPCs when logged out.
                let account = try? await rpc.request("account/read", ["refreshToken": false], timeout: .seconds(10))
                let requiresOpenAI = account?["requiresOpenaiAuth"]?.bool
                if account != nil, account?["account"]?.isNull != false, requiresOpenAI != false {
                    return ([], [], nil, requiresOpenAI)
                }
                let models = try await fetchModels(rpc)
                let cwd = environment["VEIL_AGENT_INSTANCE"] == nil ? nil : environment["HOME"]
                let skills = (try? await fetchSkills(rpc, cwd: cwd)) ?? []
                let isChatGPT = account?["account"]?["type"]?.string == "chatgpt"
                var limits: JSONValue?
                if isChatGPT {
                    let config = try? await rpc.request("config/read", ["includeLayers": false], timeout: .seconds(5))
                    if config == nil || CodexApprovalAndResetSupport.routesToNativeOpenAI(config?["config"]) {
                        limits = try? await rpc.request("account/rateLimits/read", timeout: .seconds(10))
                    }
                }
                return (models, CodexMapping.slashCommands(skills), CodexMapping.account(account, limits: limits), requiresOpenAI)
            }
        } catch { return ([], [], nil, nil) }
    }

    public func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        guard let path = context.executablePath else { throw ProviderFailure(VPErrorCode.providerNotInstalled) }
        return try await Self.withProbeServer(executable: path, environment: context.environment,
                                              instanceID: context.instanceID, observer: context.processObserver) { rpc in
            let read = try await rpc.request("account/read", ["refreshToken": false], timeout: .seconds(10))
            guard let type = read["account"]?["type"]?.string else {
                if read["requiresOpenaiAuth"]?.bool == false {
                    return AccountInfo(kind: "custom", layout: .cadenceArcs, accent: .emerald)
                }
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
            }
            var limits: JSONValue?
            if type == "chatgpt" {
                let config = try? await rpc.request("config/read", ["includeLayers": false], timeout: .seconds(5))
                if config == nil || CodexApprovalAndResetSupport.routesToNativeOpenAI(config?["config"]) {
                    limits = try await rpc.request("account/rateLimits/read", timeout: .seconds(10))
                }
            }
            return CodexMapping.account(read, limits: limits)
        }
    }

    private static func withProbeServer<T>(executable: String, environment: [String: String],
                                            instanceID: InstanceID, observer: (any ProcessObserver)?,
                                            read: (JSONRPCConnection) async throws -> T) async throws -> T {
        let directory = environment["VEIL_AGENT_INSTANCE"] == nil ? NSTemporaryDirectory() : environment["HOME"]
        return try await withManagedProcess(
            executable: executable,
            arguments: ["app-server"],
            environment: environment,
            directory: directory,
            driver: "codex",
            owner: instanceID.rawValue,
            observer: observer,
            grace: .milliseconds(500)
        ) { process, _ in
            let rpc = JSONRPCConnection(process: process)
            _ = try await rpc.request("initialize", [
                "clientInfo": ["name": "veil", "title": "Veil", "version": "0.1.0"],
                "capabilities": ["experimentalApi": true],
            ], timeout: .seconds(20))
            rpc.notify("initialized")
            return try await read(rpc)
        }
    }

    /// The agent's own model catalog: `model/list`, paged, hidden models
    /// included and flagged (0.147.0).
    static func fetchModels(_ rpc: JSONRPCConnection) async throws -> [ModelInfo] {
        var models: [ModelInfo] = []
        var cursor: String?
        for _ in 0..<20 {
            var params: [String: JSONValue] = ["includeHidden": true]
            if let cursor { params["cursor"] = .string(cursor) }
            let result = try await rpc.request("model/list", .object(params), timeout: .seconds(20))
            models += (result["data"]?.array ?? []).compactMap(CodexMapping.model)
            guard let next = result["nextCursor"]?.string, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return models
    }

    static func fetchSkills(_ rpc: JSONRPCConnection, cwd: String?) async throws -> [CodexSkillEntry] {
        var params: [String: JSONValue] = ["forceReload": true]
        if let cwd, !cwd.isEmpty { params["cwds"] = .array([.string(cwd)]) }
        let result = try await rpc.request("skills/list", .object(params), timeout: .seconds(10))
        return CodexMapping.skills(result)
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        let server = try await pool.server(for: request)
        do {
            return try await server.openThread(request)
        } catch {
            await pool.releaseIfEmpty(server)
            throw error
        }
    }

    public func closeInstance(_ instanceID: InstanceID) async {
        await pool.close(instance: instanceID)
    }
}

actor CodexServerPool {
    /// Keyed by instance and the executable's stamp: an updated CLI means a
    /// new binary, and new sessions must not reuse a server still running the
    /// old one (ONB-06). The old server lives on until its sessions end.
    private let pool = AppServerPool<CodexAppServer>()

    func releaseIfEmpty(_ server: CodexAppServer) async {
        await pool.releaseIfEmpty(server)
    }

    func server(for request: SessionRequest) async throws -> CodexAppServer {
        guard let path = CodexDriver.descriptor.locateExecutable(override: request.executablePath, environment: request.environment)
        else { throw ProviderFailure(VPErrorCode.providerNotInstalled, ["driver": "codex"]) }
        return try await pool.server(instance: request.instanceID,
                                     stamp: AppServerPool<CodexAppServer>.fileStamp(of: path),
                                     revision: request.environmentRevision,
                                     workspace: request.workspacePath) {
            let process: ChildProcess
            do {
                process = try ChildProcess(executable: path, arguments: ["app-server"], environment: request.environment, directory: request.workspacePath)
            } catch {
                throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "codex", "reason": "spawn"])
            }
            request.processObserver?.started(process.stamp, kind: "codex", owner: request.instanceID.rawValue)
            // One trace per app-server connection: it carries every thread of the instance.
            let trace = ProtocolTrace.open(in: request.traceDirectory, diagnostics: request.diagnostics, driver: "codex", owner: request.instanceID.rawValue)
            let server = CodexAppServer(rpc: JSONRPCConnection(process: process, trace: trace), process: process, instanceID: request.instanceID,
                                        observer: request.processObserver)
            try await server.initialize()
            return server
        }
    }

    func close(instance: InstanceID) async {
        await pool.close(instance: instance)
    }
}

/// One app-server connection; routes notifications and server requests to
/// the session that owns the `threadId`.
final class CodexAppServer: PooledServer, Sendable {
    let rpc: JSONRPCConnection
    let instanceID: InstanceID
    private let process: ChildProcess?
    private let lifecycle = AppServerLifecycle<CodexSession>()
    /// Read from the agent when this connection starts; its sessions publish it.
    private let catalog = OSAllocatedUnfairLock(initialState: [ModelInfo]())
    private let readingCatalog = OSAllocatedUnfairLock(initialState: false)
    private let rateLimitsSnapshot = OSAllocatedUnfairLock(initialState: JSONValue?.none)
    private let stderrTail = StderrTailBuffer()
    private let exitReporter: ProcessExitReporter?
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "codex")

    init(rpc: JSONRPCConnection, process: ChildProcess?, instanceID: InstanceID, observer: (any ProcessObserver)?,
         exitReporter: ProcessExitReporter? = nil) {
        self.rpc = rpc
        self.process = process
        self.instanceID = instanceID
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
                VPErrorCode.providerProcessExited, ["driver": "codex", "status": status.map(String.init) ?? "closed"]))
            for session in lifecycle.allSessions { session.exited(error) }
        }
    }

    var isClosed: Bool { rpc.isClosed || lifecycle.isShuttingDown }

    func shutdownNow() async {
        lifecycle.beginShutdown()
        await process?.terminate(grace: .milliseconds(500))
    }

    /// `readingCatalog`: also read the agent's model list for this
    /// connection's sessions to publish. Recordings made before that pass false.
    func initialize(readingCatalog: Bool = true) async throws {
        do {
            // A turn can switch to Full Access on this pooled connection.
            // Codex gates its granular approval policy at initialize time.
            _ = try await rpc.request("initialize", [
                "clientInfo": ["name": "veil", "title": "Veil", "version": "0.1.0"],
                "capabilities": ["experimentalApi": true, "optOutNotificationMethods": ["turn/diff/updated"]],
            ], timeout: .seconds(30))
            rpc.notify("initialized")
        } catch {
            await process?.terminate(grace: .milliseconds(200))
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "codex", "step": "initialize"])
        }
        self.readingCatalog.withLock { $0 = readingCatalog }
        guard readingCatalog else { return }
        if let models = try? await CodexDriver.fetchModels(rpc), !models.isEmpty { catalog.withLock { $0 = models } }
    }

    func openThread(_ request: SessionRequest) async throws -> CodexSession {
        try await lifecycle.withOpening {
            let policy = CodexMapping.policy(request.runtimeMode)
            var params: [String: JSONValue] = [
                "cwd": .string(request.workspacePath), "approvalPolicy": policy.approvalPolicy, "approvalsReviewer": .string(policy.reviewer),
                "sandbox": .string(policy.sandbox),
            ]
            if let model = request.selection.model { params["model"] = .string(model) }
            if let instructions = request.systemInstructions { params["developerInstructions"] = .string(instructions) }
            // The host MCP server, per thread through `config` (§7.2): the token
            // travels on stdin, never on a command line. Tool calls may wait up to
            // two minutes for a handoff, so Codex's own limit sits above that.
            if let mcpServers = request.mcpConfiguration(format: .snakeCase).object, !mcpServers.isEmpty {
                var dottedConfig: [String: JSONValue] = [:]
                for (name, server) in mcpServers {
                    dottedConfig["mcp_servers.\(name)"] = server
                }
                params["config"] = .object(dottedConfig)
            }
            let result: JSONValue
            do {
                if let resume = request.resumeNativeSessionID {
                    params["threadId"] = .string(resume)
                    result = try await rpc.request("thread/resume", .object(params))
                } else {
                    result = try await rpc.request("thread/start", .object(params))
                }
            } catch let error as JSONRPCConnection.RemoteError {
                // Measured on 0.175.0: a thread whose rollout is gone answers
                // -32600 "no rollout found for thread id …". Nothing ran, so
                // the engine may open a fresh thread for this turn.
                if request.resumeNativeSessionID != nil,
                   ProviderFailureClassifier.classify(message: error.message, data: error.data, attemptedResume: true) == .sessionNotFound {
                    throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "codex", "message": error.message])
                }
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "codex", "step": "thread", "message": error.message])
            }
            guard let threadID = result["thread"]?["id"]?.string else {
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "codex", "step": "thread"])
            }
            let skills = readingCatalog.withLock { $0 }
                ? ((try? await CodexDriver.fetchSkills(rpc, cwd: request.workspacePath)) ?? [])
                : []
            guard !isClosed else {
                throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "codex"])
            }
            let session = CodexSession(server: self, nativeThreadID: threadID, instanceID: request.instanceID,
                                       workspacePath: request.workspacePath, defaultModel: result["model"]?.string,
                                       runtimeMode: request.runtimeMode,
                                       catalog: catalog.withLock { $0 }, skills: skills)
            lifecycle.insert(session, for: threadID)
            return session
        }
    }

    func detach(_ threadID: String) {
        lifecycle.remove(threadID)
        rpc.notify("thread/unsubscribe", ["threadId": .string(threadID)])
        scheduleIdleShutdownIfEmpty()
    }

    func scheduleIdleShutdownIfEmpty() {
        lifecycle.scheduleIdleShutdownIfEmpty(process: process)
    }

    private func refreshSkills() async {
        var byWorkspace: [String: [CodexSkillEntry]] = [:]
        for session in lifecycle.allSessions {
            let cwd = session.workspacePath
            let skills: [CodexSkillEntry]
            if let cached = byWorkspace[cwd] {
                skills = cached
            } else if let fetched = try? await CodexDriver.fetchSkills(rpc, cwd: cwd) {
                byWorkspace[cwd] = fetched
                skills = fetched
            } else {
                continue
            }
            session.updateSkills(skills)
        }
    }

    func currentRateLimits() -> JSONValue? {
        rateLimitsSnapshot.withLock { $0 }
    }

    private func absorbRateLimits(_ params: JSONValue) {
        guard let update = params["rateLimits"], update.object != nil else { return }
        if let limitID = update["limitId"]?.string, limitID != "codex" { return }
        rateLimitsSnapshot.withLock { current in
            var merged = current?.object ?? [:]
            for (k, v) in update.object ?? [:] where !v.isNull {
                merged[k] = v
            }
            current = .object(merged)
        }
    }

    private func route(_ message: JSONRPCConnection.Incoming) {
        switch message {
        case let .orderedReply(resolve): resolve()
        case let .notification(method, params):
            if method == "skills/changed" {
                if readingCatalog.withLock({ $0 }) {
                    Task { [self] in await refreshSkills() }
                }
                return
            }
            if method == "account/rateLimits/updated" {
                absorbRateLimits(params)
                return
            }
            guard let threadID = params["threadId"]?.string else { return }
            if let session = lifecycle.session(for: threadID) {
                session.handle(notification: method, params: params)
            } else {
                // Only a receiver explicitly announced by this parent's collab
                // tool can update it. Never route a child turn as the parent.
                for owner in lifecycle.allSessions {
                    if owner.handleChild(method, params: params, receiver: threadID) { break }
                }
            }
        case let .request(id, method, params):
            let threadID = params["threadId"]?.string ?? params["conversationId"]?.string
            if let threadID, let session = lifecycle.session(for: threadID),
               session.handle(request: id, method: method, params: params) {
                return
            }
            if let threadID {
                for owner in lifecycle.allSessions where owner.ownsChild(threadID) {
                    if owner.handleChild(request: id, method: method, params: params, receiver: threadID) {
                        return
                    }
                }
            }
            // Dynamic tools, token refresh and attestation are never handled by
            // Veil: it holds no agent credentials (requirements §7.3, C2).
            rpc.respond(id: id, errorCode: -32601, message: "unsupported by this client")
        }
    }
}

final class CodexSession: ProviderSession {
    let capabilities = CodexDriver.capabilities
    let events: AsyncStream<SessionEvent>
    let nativeThreadID: String
    let workspacePath: String
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let server: CodexAppServer
    private let instanceID: InstanceID
    private let defaultModel: String?

    private struct PendingRequest { var id: JSONValue; var method: String; var params: JSONValue }
    private struct State {
        var currentTurn: String?
        var completedTurns: Set<String> = []
        var turnModel: String?
        var runtimeMode: RuntimeMode = .supervised
        var pending: [String: PendingRequest] = [:]
        // Match late serverRequest/resolved by the host's stable request ID,
        // independently of the current turn or the order of reply and ack.
        var awaitingReceipt: [String: (request: RequestID, turn: String?)] = [:]
        var text: [String: String] = [:]
        var reasoningIndex: [String: Int64] = [:]
        var filePaths: [String: [String]] = [:]
        var skillsByName: [String: CodexSkillEntry] = [:]
        var children = CodexChildren()
        var usageTracker = CodexTurnUsageTracker()
        var retryID: String?
        var cachedErrorMessage: String?
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(server: CodexAppServer, nativeThreadID: String, instanceID: InstanceID, workspacePath: String,
         defaultModel: String?, runtimeMode: RuntimeMode = .supervised,
         catalog: [ModelInfo] = [], skills: [CodexSkillEntry] = []) {
        self.server = server
        self.nativeThreadID = nativeThreadID
        self.instanceID = instanceID
        self.workspacePath = workspacePath
        self.defaultModel = defaultModel
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
        let mappedSkills = Dictionary(skills.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        state.withLock {
            $0.runtimeMode = runtimeMode
            $0.skillsByName = mappedSkills
        }
        continuation.yield(SessionEvent(.sessionReady(nativeSessionID: nativeThreadID)))
        if !catalog.isEmpty { continuation.yield(SessionEvent(.modelsPublished(catalog))) }
        let commands = CodexMapping.slashCommands(skills)
        if !commands.isEmpty { continuation.yield(SessionEvent(.slashCommandsPublished(commands))) }
    }

    func updateSkills(_ skills: [CodexSkillEntry]) {
        let mapped = Dictionary(skills.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let closed = state.withLock { state -> Bool in
            guard !state.closed else { return true }
            state.skillsByName = mapped
            return false
        }
        guard !closed else { return }
        let commands = CodexMapping.slashCommands(skills)
        if !commands.isEmpty { emit(.slashCommandsPublished(commands), turn: nil) }
    }

    private func emit(_ event: AgentEvent, turn: String?) {
        continuation.yield(SessionEvent(event, nativeTurnID: turn))
    }

    func startTurn(_ turn: TurnStart) async throws {
        state.withLock { $0.runtimeMode = turn.runtimeMode }
        let policy = CodexMapping.policy(turn.runtimeMode)
        let skills = state.withLock(\.skillsByName)
        var params: [String: JSONValue] = [
            "threadId": .string(nativeThreadID), "input": CodexMapping.input(turn.input, skills: skills), "approvalPolicy": policy.approvalPolicy,
            "approvalsReviewer": .string(policy.reviewer), "sandboxPolicy": policy.sandboxPolicy, "summary": "auto",
        ]
        params.merge(CodexMapping.selectionParams(turn.selection)) { $1 }
        // The user's own message, not a handoff block in front of it.
        if let first = turn.input.first(where: { $0.handoffFrom == nil }) { params["clientUserMessageId"] = .string(first.itemID.rawValue) }
        let result: JSONValue
        do {
            result = try await server.rpc.request("turn/start", .object(params), preservingNulls: true, orderedReply: true)
        } catch let error as JSONRPCConnection.RemoteError {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "codex", "message": error.message])
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "codex"])
        }
        let nativeTurn = result["turn"]?["id"]?.string
        let model = turn.selection.model ?? defaultModel
        state.withLock {
            if let nativeTurn, $0.completedTurns.contains(nativeTurn) {
                $0.completedTurns.remove(nativeTurn)
            } else {
                $0.currentTurn = nativeTurn
                $0.usageTracker.beginTurn(nativeTurn)
            }
            $0.turnModel = model
            $0.cachedErrorMessage = nil
        }
        emit(.turnStarted(nativeTurnID: nativeTurn), turn: nativeTurn)
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws {
        state.withLock { $0.runtimeMode = mode }
    }

    func steer(_ input: TurnInput) async throws {
        let (turn, skills) = state.withLock { ($0.currentTurn, $0.skillsByName) }
        guard let turn else { throw ProviderFailure(VPErrorCode.threadNotRunning) }
        _ = try await server.rpc.request("turn/steer", ["threadId": .string(nativeThreadID), "expectedTurnId": .string(turn),
                                                        "input": CodexMapping.input([input], skills: skills), "clientUserMessageId": .string(input.itemID.rawValue)])
    }

    func interrupt() async throws {
        guard let turn = state.withLock({ $0.currentTurn }) else { return }
        _ = try await server.rpc.request("turn/interrupt", ["threadId": .string(nativeThreadID), "turnId": .string(turn)])
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        try await writeDecision(nil, nativeRequestID, decision)
    }

    func deliverDecision(requestID: RequestID, nativeRequestID: String, kind: RequestKind,
                         decision: RequestDecision) async throws -> DecisionDelivery {
        try await writeDecision(requestID, nativeRequestID, decision)
        return .sent
    }

    private func writeDecision(_ requestID: RequestID?, _ nativeRequestID: String, _ decision: RequestDecision) async throws {
        let pending = state.withLock { state -> PendingRequest? in
            guard let pending = state.pending.removeValue(forKey: nativeRequestID) else { return nil }
            if state.awaitingReceipt.count >= 256, let oldest = state.awaitingReceipt.min(by: { $0.value.request < $1.value.request }) {
                state.awaitingReceipt[oldest.key] = nil
            }
            let receiver = pending.params["threadId"]?.string ?? nativeThreadID
            let owner = receiver == nativeThreadID ? pending.params["turnId"]?.string : state.children.turnForReceiver(receiver)
            state.awaitingReceipt[nativeRequestID] = requestID.map { ($0, owner ?? state.currentTurn) }
            return pending
        }
        guard let pending else { throw DecisionSendError.notPending }
        let response = CodexMapping.response(method: pending.method, params: pending.params, decision: decision)
        guard server.rpc.writeResponse(id: pending.id, result: response) else {
            state.withLock { $0.awaitingReceipt[nativeRequestID] = nil }
            throw DecisionSendError.incompleteWrite
        }
        if decision.kind == .cancel,
           ["mcpServer/elicitation/request", "item/permissions/requestApproval", "item/tool/requestUserInput"].contains(pending.method) {
            try? await interrupt()
        }
    }

    func compact() async throws {
        do {
            _ = try await server.rpc.request("thread/compact/start", ["threadId": .string(nativeThreadID)])
        } catch let error as JSONRPCConnection.RemoteError {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "codex", "step": "compact", "message": error.message])
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "codex"])
        }
    }

    func rollback(turns: Int) async throws {
        do {
            _ = try await server.rpc.request("thread/rollback", ["threadId": .string(nativeThreadID), "numTurns": .int(Int64(max(1, turns)))])
        } catch let error as JSONRPCConnection.RemoteError {
            throw ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": "codex", "message": error.message])
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "codex"])
        }
    }

    func close() async {
        let wasOpen = state.withLock { state -> Bool in
            defer { state.closed = true }
            return !state.closed
        }
        guard wasOpen else { return }
        server.detach(nativeThreadID)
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

    fileprivate func ownsChild(_ receiver: String) -> Bool {
        state.withLock { $0.children.owns(receiver) }
    }

    fileprivate func handleChild(_ method: String, params: JSONValue, receiver: String) -> Bool {
        if method == "serverRequest/resolved", ownsChild(receiver) {
            handle(notification: method, params: params)
            return true
        }
        guard let entry = state.withLock({ $0.children.notification(method, params: params, receiver: receiver) }) else { return false }
        publish(entry)
        return true
    }

    fileprivate func handleChild(request id: JSONValue, method: String, params: JSONValue, receiver: String) -> Bool {
        guard let nativeID = id.idString else { return false }
        let parentTurn = state.withLock { $0.children.turnForReceiver(receiver) }
        guard let request = CodexMapping.request(method: method, id: nativeID, params: params, knownPaths: []) else { return false }
        state.withLock {
            $0.awaitingReceipt[nativeID] = nil
            $0.pending[nativeID] = PendingRequest(id: id, method: method, params: params)
        }
        emit(.requestOpened(request), turn: parentTurn ?? params["turnId"]?.string)
        return true
    }

    private func publish(_ entry: CodexChildren.Entry) {
        let item = entry.child.item
        emit(item.status == .inProgress ? .itemUpdated(item) : .itemCompleted(item), turn: entry.turn)
    }

    func handle(notification method: String, params: JSONValue) {
        let turn = params["turnId"]?.string ?? params["turn"]?["id"]?.string
        switch method {
        case "turn/started":
            state.withLock {
                if let turn, !$0.completedTurns.contains(turn) {
                    $0.currentTurn = turn
                    $0.usageTracker.beginTurn(turn)
                }
            }
            emit(.turnStarted(nativeTurnID: turn), turn: turn)
        case "item/started", "item/completed":
            let completed = method == "item/completed"
            settleRetry(turn: turn)
            if let call = params["item"], call["type"] == "collabAgentToolCall", let turn {
                let changes = state.withLock { $0.children.collaboration(call, turn: turn, completed: completed) }
                for entry in changes { publish(entry) }
                return
            }
            if let activity = params["item"], activity["type"] == "subAgentActivity", let turn {
                let changes = state.withLock { $0.children.subagentActivity(activity, turn: turn, completed: completed) }
                for entry in changes { publish(entry) }
                return
            }
            if completed, params["item"]?["type"]?.string == "contextCompaction" {
                emit(.contextUpdated(nil), turn: turn)
                return
            }
            if let value = params["item"], value["type"]?.string == "reasoning", let id = value["id"]?.string {
                emitReasoningItem(nativeID: id, text: CodexMapping.reasoningText(value["summary"]), completed: completed, turn: turn)
                emitReasoningItem(nativeID: "\(id)-content", text: CodexMapping.reasoningContent(value), completed: completed, turn: turn)
                return
            }
            guard let value = params["item"], var item = CodexMapping.item(value, completed: completed) else { return }
            let nativeID = item.nativeID, paths = item.fileChanges?.map(\.path), text = item.text
            let alreadyStreamed = state.withLock { state -> Bool in
                if let paths { state.filePaths[nativeID] = paths }
                let streamed = state.text[nativeID]
                if completed { state.text[nativeID] = nil }
                return text != nil && streamed == text
            }
            // Skip re-sending text that already arrived as deltas.
            if alreadyStreamed { item.text = nil }
            emit(completed ? .itemCompleted(item) : .itemStarted(item), turn: turn)
        case "item/agentMessage/delta":
            guard let itemID = params["itemId"]?.string, let delta = params["delta"]?.string else { return }
            settleRetry(turn: turn)
            state.withLock { $0.text[itemID, default: ""] += delta }
            emit(.textDelta(nativeItemID: itemID, kind: .assistantMessage, text: delta), turn: turn)
        case "item/plan/delta":
            guard let itemID = params["itemId"]?.string, let delta = params["delta"]?.string, !delta.isEmpty else { return }
            settleRetry(turn: turn)
            state.withLock { $0.text[itemID, default: ""] += delta }
            emit(.textDelta(nativeItemID: itemID, kind: .plan, text: delta), turn: turn)
        case "item/commandExecution/outputDelta":
            guard let itemID = params["itemId"]?.string, let delta = params["delta"]?.string, !delta.isEmpty else { return }
            settleRetry(turn: turn)
            emit(.commandOutputDelta(nativeItemID: itemID, chunk: delta), turn: turn)
        case "item/reasoning/summaryTextDelta":
            guard let itemID = params["itemId"]?.string, let raw = params["delta"]?.string else { return }
            settleRetry(turn: turn)
            appendReasoningDelta(key: itemID, index: params["summaryIndex"]?.int ?? 0, raw: raw, turn: turn)
        case "item/reasoning/textDelta":
            guard let itemID = params["itemId"]?.string, let raw = params["delta"]?.string else { return }
            settleRetry(turn: turn)
            appendReasoningDelta(key: "\(itemID)-content", index: params["contentIndex"]?.int ?? 0, raw: raw, turn: turn)
        case "turn/plan/updated":
            emit(.planUpdated(PlanDetails(explanation: params["explanation"]?.string, steps: CodexMapping.planSteps(params["plan"]))), turn: turn)
        case "thread/tokenUsage/updated":
            let tokens = params["tokenUsage"]
            if let context = ContextUsage.request(tokens?["last"], window: tokens?["modelContextWindow"]) {
                emit(.contextUpdated(context), turn: turn)
            }
            if let usage = state.withLock({ $0.usageTracker.ingest(tokens, turnID: turn) }) {
                emit(.usageUpdated(usage), turn: turn)
            }
        case "error":
            let rawAdditional = params["error"]?["additionalDetails"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (rawAdditional?.isEmpty == false ? rawAdditional : nil) ?? params["error"]?["message"]?.string
            if params["willRetry"]?.bool == true {
                let retryItemID = state.withLock { state -> String in
                    let id = state.retryID ?? "upstream-retry-\(turn ?? "turn")"
                    state.retryID = id
                    return id
                }
                let retry = DomainError.upstreamRetry(detail: message, attempt: params["attempt"]?.int,
                                                      maximum: params["maxRetries"]?.int,
                                                      delayMs: params["retryAfterMs"]?.int ?? params["error"]?["retryAfterMs"]?.int)
                emit(.itemUpdated(AgentItem(nativeID: retryItemID, kind: .error, status: .inProgress, error: retry)), turn: turn)
            } else if let message, !message.isEmpty {
                state.withLock { $0.cachedErrorMessage = message }
            }
        case "turn/completed":
            settleRetry(turn: turn)
            let (model, cachedError) = state.withLock { state -> (String?, String?) in
                if let turn {
                    if state.completedTurns.count > 64 { state.completedTurns.removeAll() }
                    state.completedTurns.insert(turn)
                    _ = state.usageTracker.endTurn(turn)
                }
                if state.currentTurn == turn { state.currentTurn = nil }
                state.filePaths = [:]
                state.text = [:]
                state.reasoningIndex = [:]
                let err = state.cachedErrorMessage
                state.cachedErrorMessage = nil
                return (state.turnModel, err)
            }
            let outcome = CodexMapping.outcome(params["turn"], instance: instanceID, model: model,
                                               rateLimitsSnapshot: server.currentRateLimits(), cachedErrorMessage: cachedError)
            emit(.turnCompleted(outcome), turn: turn)
        case "serverRequest/resolved":
            guard let id = params["requestId"]?.idString else { return }
            let (wasPending, receipt) = state.withLock {
                ($0.pending.removeValue(forKey: id) != nil, $0.awaitingReceipt.removeValue(forKey: id))
            }
            if wasPending { emit(.requestWithdrawn(nativeRequestID: id), turn: turn) }
            else if let receipt { emit(.decisionConfirmed(receipt.request), turn: receipt.turn ?? turn) }
        default:
            break
        }
    }

    private func settleRetry(turn: String?) {
        guard let retryItemID = state.withLock({ state -> String? in
            defer { state.retryID = nil }
            return state.retryID
        }) else { return }
        emit(.itemCompleted(AgentItem(nativeID: retryItemID, kind: .error, status: .completed, error: .upstreamRetry())), turn: turn)
    }

    private func appendReasoningDelta(key: String, index: Int64, raw: String, turn: String?) {
        guard !raw.isEmpty else { return }
        let delta = state.withLock { state -> String in
            let separated = state.reasoningIndex[key].map { $0 != index } == true ? "\n\n" + raw : raw
            state.reasoningIndex[key] = index
            state.text[key, default: ""] += separated
            return separated
        }
        emit(.textDelta(nativeItemID: key, kind: .reasoning, text: delta), turn: turn)
    }

    private func emitReasoningItem(nativeID key: String, text: String?, completed: Bool, turn: String?) {
        let (alreadyStreamed, everStreamed) = state.withLock { state -> (Bool, Bool) in
            let streamed = state.text[key]
            if completed {
                state.text[key] = nil
                state.reasoningIndex[key] = nil
            }
            return (text != nil && streamed == text, streamed != nil)
        }
        // Reasoning without text carries nothing to show (recorded on 0.147.0:
        // empty `summary` and `content`); only finish one that streamed.
        if text == nil, !(completed && everStreamed) { return }
        let resolvedText = alreadyStreamed ? nil : text
        let item = AgentItem(nativeID: key, kind: .reasoning, status: completed ? .completed : .inProgress, text: resolvedText)
        emit(completed ? .itemCompleted(item) : .itemStarted(item), turn: turn)
    }

    /// Returns false when the request is not one Veil presents to a human.
    func handle(request id: JSONValue, method: String, params: JSONValue) -> Bool {
        if method == "mcpServer/elicitation/request",
           CodexMcpElicitation.isBuiltinVeilMCPTool(params),
           state.withLock(\.runtimeMode) != .supervised {
            server.rpc.respond(id: id, result: CodexMcpElicitation.response(params: params, decision: RequestDecision(kind: .accept)))
            return true
        }
        guard let nativeID = id.idString else { return false }
        let paths = params["itemId"]?.string.flatMap { item in state.withLock { $0.filePaths[item] } } ?? []
        guard let request = CodexMapping.request(method: method, id: nativeID, params: params, knownPaths: paths) else { return false }
        state.withLock {
            $0.awaitingReceipt[nativeID] = nil
            $0.pending[nativeID] = PendingRequest(id: id, method: method, params: params)
        }
        emit(.requestOpened(request), turn: params["turnId"]?.string)
        return true
    }
}
