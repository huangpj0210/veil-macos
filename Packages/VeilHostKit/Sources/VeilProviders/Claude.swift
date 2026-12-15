import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Claude Code through its headless stream-json control protocol (§7.5).
/// One official CLI process serves one Veil thread; approval prompts stay on
/// the same stdout/stdin pipe. Protocol shapes here are matched against the
/// installed 2.1.x CLI and the official Agent SDK type declarations.
public struct ClaudeDriver: ProviderDriver {
    public let kind = "claude"
    public static let minimumVersion = SemanticVersion("2.1.0")!
    public static let defaultDirectories = ["~/.local/bin", "~/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"]
    public static let isolation = AgentIsolation("2.1.340", ".claude/skills",
                                                 homeDirectories: [".claude"],
                                                 homePathVariables: ["CLAUDE_CONFIG_DIR": ".claude"],
                                                 staticVariables: ["DISABLE_AUTOUPDATER": "1",
                                                                   "ENABLE_CLAUDEAI_MCP_SERVERS": "false"])
    public static let descriptor = DriverDescriptor(receivesBuiltinMCP: true,
                                                  supportsCatalogHarvest: true,
                                                  harvestsSlashCommands: true,
                                                  executable: "claude",
                                                  defaultDirectories: defaultDirectories,
                                                  minimumVersion: minimumVersion,
                                                  isolation: isolation,
                                                  apiKeySupport: .environmentVariable("ANTHROPIC_API_KEY"),
                                                  cloudProviderSupport: CloudProviderSupport(
                                                      providers: ["bedrock", "vertex"],
                                                      environmentFlags: [
                                                          "bedrock": ["CLAUDE_CODE_USE_BEDROCK": "1"],
                                                          "vertex": ["CLAUDE_CODE_USE_VERTEX": "1"],
                                                      ]
                                                  ))
    public var descriptor: DriverDescriptor { Self.descriptor }

    public init() {}

    public static var capabilities: Capabilities {
        var capabilities = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        capabilities.modeSupport = [
            .supervised: RuntimeModeSupport(nativeID: "manual"),
            .autoAcceptEdits: RuntimeModeSupport(nativeID: "acceptEdits"),
            .auto: RuntimeModeSupport(nativeID: "auto"),
            .fullAccess: RuntimeModeSupport(nativeID: "bypassPermissions"),
        ]
        capabilities.resume = true
        capabilities.modelSwitchInSession = true
        capabilities.systemInstructions = true
        capabilities.mcp = .http
        capabilities.usageReporting = true
        capabilities.accountUsage = true
        capabilities.compaction = true
        capabilities.nativeCompactWindow = true
        capabilities.toolFreeGeneration = true
        capabilities.nativeSubagents = true
        capabilities.apiKeyEnvVar = Self.descriptor.apiKeySupport?.environmentVariableLabel
        capabilities.cloudProviders = Self.descriptor.cloudProviderSupport?.providers
        capabilities.declineFeedbackInApproval = true
        return capabilities
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        let cli: VerifiedCLI
        switch await probeStandardCLI(context, capabilities: Self.capabilities) {
        case .ready(let verified): cli = verified
        case .failed(let result): return result
        }
        let setup = DomainError.Recovery.runSetup(instance: context.instanceID, driver: kind)
        let customBase = context.environment["ANTHROPIC_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasAPIKeyEnv = context.environment["ANTHROPIC_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || context.environment["ANTHROPIC_AUTH_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let cloudBackend: String? = if context.environment["CLAUDE_CODE_USE_BEDROCK"] == "1" {
            "bedrock"
        } else if context.environment["CLAUDE_CODE_USE_VERTEX"] == "1" {
            "vertex"
        } else {
            nil
        }
        guard let auth = try? await CommandRunner.run(cli.path, ["auth", "status", "--json"], environment: context.environment, timeout: .seconds(20)),
              let json = try? JSONValue.parse(Data(auth.stdout.utf8)) else {
            if let cloudBackend {
                return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path,
                                   capabilities: Self.capabilities, account: AccountInfo(kind: cloudBackend))
            }
            if customBase && hasAPIKeyEnv {
                return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path,
                                   capabilities: Self.capabilities, account: AccountInfo(kind: "api_key"))
            }
            return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                               error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind], recovery: [setup]))
        }
        let apiProvider = json["apiProvider"]?.string
        let loggedIn = (auth.succeeded && json["loggedIn"]?.bool == true)
            || (apiProvider != nil && apiProvider != "firstParty")
            || cloudBackend != nil
            || (customBase && hasAPIKeyEnv)
        guard loggedIn else {
            return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                               error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind], recovery: [setup]))
        }
        let rawAuthMethod = json["authMethod"]?.string
        let accountKind: String = if let cloudBackend {
            cloudBackend
        } else if ["api_key", "apiKey", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"].contains(rawAuthMethod ?? "")
            || (customBase && hasAPIKeyEnv) {
            "api_key"
        } else {
            apiProvider ?? rawAuthMethod ?? "claude"
        }
        let account = AccountInfo(kind: accountKind)
        return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities, account: account)
    }

    static func sessionEnvironment(_ request: SessionRequest) -> [String: String] {
        var environment = request.environment
        if let value = request.compactWindow { environment["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = String(value) }
        return environment
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        guard let path = locateExecutable(override: request.executablePath, environment: request.environment)
        else { throw ProviderFailure(VPErrorCode.providerNotInstalled, ["driver": kind]) }

        let nativeID = request.resumeNativeSessionID ?? UUID().uuidString
        var arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--include-partial-messages", "--permission-prompt-tool=stdio", "--permission-prompts", "host",
                         "--permission-mode", Self.permissionMode(request.runtimeMode)]
        if request.resumeNativeSessionID == nil { arguments += ["--session-id", nativeID] }
        arguments.append("--allow-dangerously-skip-permissions")
        if let resume = request.resumeNativeSessionID { arguments += ["--resume", resume] }
        if let model = request.selection.model, !model.isEmpty, model != "default" { arguments += ["--model", model] }
        // Apply effort only through the reversible control setting. A launch
        // flag would remain underneath it when a later turn returns to default.
        if let instructions = request.systemInstructions, !instructions.isEmpty { arguments += ["--append-system-prompt", instructions] }
        // Preserve project .mcp.json and native approval. Pass a private, short-lived
        // file, never a bearer token or third-party secrets on the command line.
        var configFile: URL?
        defer { if let configFile { try? FileManager.default.removeItem(at: configFile) } }
        if !request.allMCPServers.isEmpty {
            let config: JSONValue = ["mcpServers": request.mcpConfiguration(format: .standard)]
            let tempRoot: String
            if request.environment["VEIL_AGENT_INSTANCE"] != nil {
                guard let isolatedTemp = request.environment["TMPDIR"], !isolatedTemp.isEmpty else {
                    throw ProviderFailure(VPErrorCode.isolationFailed)
                }
                tempRoot = isolatedTemp
            } else {
                tempRoot = request.environment["TMPDIR"] ?? NSTemporaryDirectory()
            }
            let url = URL(fileURLWithPath: tempRoot)
                .appendingPathComponent("veil-mcp-\(UUID().uuidString).json")
            guard FileManager.default.createFile(atPath: url.path, contents: try config.serialized(), attributes: [.posixPermissions: 0o600]) else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            configFile = url
            arguments += ["--mcp-config", url.path]
        }

        let process: ChildProcess
        do {
            process = try ChildProcess(executable: path, arguments: arguments, environment: Self.sessionEnvironment(request), directory: request.workspacePath)
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": kind, "reason": "spawn"])
        }
        request.processObserver?.started(process.stamp, kind: kind, owner: request.sessionID.rawValue)
        let stderrTail = StderrTailBuffer()
        stderrTail.drain(process.stderr)
        let trace = ProtocolTrace.open(in: request.traceDirectory, diagnostics: request.diagnostics, driver: kind, owner: request.sessionID.rawValue)
        let connection = ClaudeConnection(process: process, trace: trace)
        let session = ClaudeSession(connection: connection, process: process, nativeID: nativeID, request: request, stderrTail: stderrTail)
        do {
            try await session.initialize()
            return session
        } catch {
            await session.close()
            await stderrTail.settle()
            throw Self.initializeFailure(error, stderrTail: stderrTail, attemptedResume: request.resumeNativeSessionID != nil)
        }
    }

    /// Measured on 2.1.346: `--resume` with an id the CLI does not have exits
    /// with status 1 before answering `initialize`, and stderr says
    /// "No conversation found with session ID: …". Nothing ran, so the engine
    /// may start a fresh session for this turn.
    static func initializeFailure(_ error: any Error, stderrTail: StderrTailBuffer, attemptedResume: Bool) -> any Error {
        guard let failure = error as? ProviderFailure, failure.error.code == VPErrorCode.providerProtocolError else { return error }
        let attached = ProcessDiagnostics.attach(stderrTail, to: failure.error)
        if attemptedResume, let detail = attached.args["detail"],
           ProviderFailureClassifier.classify(detail, attemptedResume: true) == .sessionNotFound {
            return ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "claude", "message": detail])
        }
        return ProviderFailure(attached)
    }

    static func permissionMode(_ mode: RuntimeMode) -> String {
        switch mode {
        case .supervised: "manual"
        case .autoAcceptEdits: "acceptEdits"
        case .auto: "auto"
        case .fullAccess: "bypassPermissions"
        }
    }
}

/// Newline-delimited stream-json frames. Control responses are correlated by
/// request id; every other frame is delivered to the session.
final class ClaudeConnection: Sendable {
    enum Failure: Error { case closed, timedOut, remote(String) }
    let frames: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation
    private let channel: NDJSONChannel
    private let requests = PendingRequestTable<String>(makeID: { "veil-\($0)" }, closedError: { Failure.closed })
    let frameHealth = FrameHealth(driver: "claude")

    init(input: AsyncStream<Data>, writer: @escaping @Sendable (Data) -> Bool, trace: ProtocolTrace? = nil,
         onMaxLineExceeded: (@Sendable () -> Void)? = nil) {
        self.channel = NDJSONChannel(writer: writer, trace: trace)
        (frames, continuation) = AsyncStream<JSONValue>.makeStream()
        channel.start(
            input: input,
            onLine: { [self] line in handle(line) },
            onMaxLineExceeded: onMaxLineExceeded,
            onEOF: { [self] in close() }
        )
    }

    convenience init(process: ChildProcess, trace: ProtocolTrace?) {
        self.init(input: process.stdout, writer: { process.write($0) }, trace: trace,
                  onMaxLineExceeded: { Task.detached { await process.terminate(grace: .milliseconds(200)) } })
    }

    private func handle(_ line: Data) {
        guard let frame = frameHealth.parse(line) else { return }
        if frame["type"]?.string == "control_response", let response = frame["response"], let id = response["request_id"]?.string {
            if response["subtype"]?.string == "success" { requests.resolve(id, returning: response["response"] ?? .object([:])) }
            else { requests.fail(id, throwing: Failure.remote(response["error"]?.string ?? "control_error")) }
            return
        }
        continuation.yield(frame)
    }

    private func close() {
        requests.closeAll()
        continuation.finish()
    }

    @discardableResult
    func write(_ frame: JSONValue, preservingNulls: Bool = false) -> Bool {
        guard let data = try? (preservingNulls ? frame : frame.compacted).serialized() else { return false }
        return channel.writeLine(data)
    }

    func control(_ subtype: String, _ fields: [String: JSONValue] = [:], timeout: Duration = .seconds(60)) async throws -> JSONValue {
        try await requests.send(timeout: timeout, timedOutError: { Failure.timedOut }) { [self] id in
            var request = fields
            request["subtype"] = .string(subtype)
            return write(["type": "control_request", "request_id": .string(id), "request": .object(request)],
                         preservingNulls: subtype == "apply_flag_settings")
        }
    }

    @discardableResult
    func controlResponse(requestID: String, response: JSONValue) -> Bool {
        write(["type": "control_response", "response": ["subtype": "success", "request_id": .string(requestID), "response": response]])
    }

    func controlError(requestID: String, message: String) {
        write(["type": "control_response", "response": ["subtype": "error", "request_id": .string(requestID), "error": .string(message)]])
    }
}

final class ClaudeSession: ProviderSession {
    let capabilities = ClaudeDriver.capabilities
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    let connection: ClaudeConnection
    private let process: ChildProcess?
    private let nativeID: String
    let instanceID: InstanceID
    let workspace: String
    private let exitReporter: ProcessExitReporter?

    struct PendingApproval {
        var subtype: String
        var toolName: String
        var toolUseID: String?
        var input: JSONValue
        var permissionSuggestions: [JSONValue]?
        var schemaProperties: [String: JSONValue]? = nil
    }
    struct ToolState {
        var kind: ItemKind
        var name: String
        var input: JSONValue
        var command: String?
        var path: String?
    }
    struct StreamUsageSnapshot {
        var inputTokens: UInt64?
        var cacheCreationTokens: UInt64?
        var cacheReadTokens: UInt64?
        var outputTokens: UInt64?
    }
    struct State {
        var turn: String?
        var turnStarted = false
        var isCompacting = false
        var supportsContextSummary = false
        var lastContext: (turn: String, usage: ContextUsage)?
        var closed = false
        // CLI picker values, not resolved API names (e.g. sonnet can be an alias).
        var appliedModel: String?
        var appliedEffort: String? = "default"
        var appliedServiceTier: String?
        var effortChoices: [String: [String]] = [:]
        var tierChoices: [String: Set<String>] = [:]
        var appliedMode: String?
        var approvals: [String: PendingApproval] = [:]
        var tools: [String: ToolState] = [:]
        var children = AgentTools()
        var childTurns: [String: String] = [:]
        var seenAssistantUUIDs: Set<String> = []
        var streamedBlocks: [String: [(index: Int64, type: String)]] = [:]
        var assignedBlockIndices: [String: [String: [Int64]]] = [:]
        var assistantBlockCounters: [String: Int64] = [:]
        var streamMessageID: String?
        var openStreamBlocks: [String: [Int64: (id: String, kind: ItemKind, emitted: Bool)]] = [:]
        var streamUsage: [String: StreamUsageSnapshot] = [:]
        var emittedAssistantText = false
        var rateLimitResetAt: Date?
        var blockedAssistantError: String?
        var retryID: String?
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    init(connection: ClaudeConnection, process: ChildProcess?, nativeID: String, request: SessionRequest,
         stderrTail: StderrTailBuffer? = nil) {
        self.connection = connection
        self.process = process
        self.nativeID = nativeID
        instanceID = request.instanceID
        workspace = request.workspacePath
        exitReporter = ProcessExitReporter(observer: request.processObserver, process: process)
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
        if request.resumeNativeSessionID == nil, request.selection.model == nil {
            state.withLock { $0.appliedModel = "default" }
        }
        Task.detached { [self] in
            for await frame in connection.frames { handle(frame) }
            let status = await process?.wait()
            exitReporter?.report()
            await stderrTail?.settle()
            exited(ProcessDiagnostics.attach(stderrTail, to: DomainError(
                VPErrorCode.providerProcessExited, ["driver": "claude", "status": status.map(String.init) ?? "closed"])))
        }
    }

    func initialize() async throws {
        do {
            let response = try await connection.control("initialize", timeout: .seconds(90))
            continuation.yield(SessionEvent(.sessionReady(nativeSessionID: nativeID)))
            let models = ClaudeMapping.models(response["models"])
            let commands = ClaudeMapping.slashCommands(response["commands"])
            state.withLock {
                $0.effortChoices = Dictionary(models.map { ($0.id, $0.efforts) }, uniquingKeysWith: { first, _ in first })
                $0.tierChoices = Dictionary(models.map { ($0.id, Set($0.serviceTiers.map(\.id))) }, uniquingKeysWith: { first, _ in first })
                // Older CLIs can ignore 'detail' and perform a full token count.
                if let version = response["claude_code_version"]?.string.flatMap(SemanticVersion.init) {
                    $0.supportsContextSummary = version >= SemanticVersion("2.1.340")!
                }
            }
            if !models.isEmpty { continuation.yield(SessionEvent(.modelsPublished(models))) }
            if !commands.isEmpty { continuation.yield(SessionEvent(.slashCommandsPublished(commands))) }
        } catch {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "claude", "step": "initialize"])
        }
    }

    func emit(_ event: AgentEvent, turn: String? = nil) { continuation.yield(SessionEvent(event, nativeTurnID: turn)) }

    /// The CLI reports the requested manual mode as "default".
    static func reportedMode(_ mode: String) -> String { mode == "default" ? "manual" : mode }

    /// MA-20: confirm each setting once per process. A failed/timed-out
    /// change leaves that setting unknown; never send under stale permissions.
    private func configure(_ turn: TurnStart) async throws {
        let model = turn.selection.model.flatMap { $0.isEmpty ? nil : $0 } ?? "default"
        var resolvedEffort = turn.selection.options[VPSelectionOption.effort].flatMap { $0.isEmpty ? nil : $0 } ?? "default"
        if resolvedEffort != "default", let choices = state.withLock({ $0.effortChoices[model] }) {
            if choices.isEmpty {
                resolvedEffort = "default"
            } else if !choices.contains(resolvedEffort) {
                throw ProviderFailure(VPErrorCode.invalidArgument, ["field": VPSelectionOption.effort])
            }
        }
        let effort = resolvedEffort
        let tier = turn.selection.options[VPSelectionOption.serviceTier].flatMap { $0.isEmpty ? nil : $0 }
        let fastMode = tier == "fast" && state.withLock({ $0.tierChoices[model]?.contains("fast") == true })
        let targetTier = fastMode ? "fast" : nil
        let mode = ClaudeDriver.permissionMode(turn.runtimeMode)
        var step = "set_model"
        do {
            if state.withLock(\.appliedModel) != model {
                state.withLock { $0.appliedModel = nil }
                _ = try await connection.control(step, ["model": .string(model)], timeout: .seconds(20))
                state.withLock { $0.appliedModel = model }
            }
            let wasFast = state.withLock { $0.appliedServiceTier == "fast" }
            if state.withLock(\.appliedEffort) != effort || state.withLock(\.appliedServiceTier) != targetTier {
                step = "apply_flag_settings"
                state.withLock {
                    $0.appliedEffort = nil
                    $0.appliedServiceTier = nil
                }
                // Omitting the key keeps the old override. Explicit null releases it.
                let value: JSONValue = effort == "default" ? .null : .string(effort)
                var settings: [String: JSONValue] = ["effortLevel": value]
                if wasFast || targetTier != nil || state.withLock({ $0.tierChoices[model]?.contains("fast") == true }) {
                    settings["fastMode"] = .bool(fastMode)
                }
                _ = try await connection.control(step, ["settings": .object(settings)], timeout: .seconds(20))
                state.withLock {
                    $0.appliedEffort = effort
                    $0.appliedServiceTier = targetTier
                }
            }
            if state.withLock(\.appliedMode) != mode {
                step = "set_permission_mode"
                state.withLock { $0.appliedMode = nil }
                let reply = try await connection.control(step, ["mode": .string(mode)], timeout: .seconds(20))
                if let actual = reply["mode"]?.string, Self.reportedMode(actual) != mode {
                    throw ProviderFailure(VPErrorCode.providerUnsupportedMode, ["driver": "claude", "mode": mode])
                }
                state.withLock { $0.appliedMode = mode }
            }
        } catch let failure as ProviderFailure {
            throw failure
        } catch ClaudeConnection.Failure.closed {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "claude"])
        } catch {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "claude", "step": step])
        }
    }

    func startTurn(_ turn: TurnStart) async throws {
        let text = turn.input.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !text.isEmpty else { throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "message"]) }
        // An in-flight summary still belongs to the previous model/turn.
        state.withLock { $0.lastContext = nil }
        try await configure(turn)
        let uuid = UUID().uuidString
        let nativeTurn = uuid
        state.withLock {
            $0.turn = nativeTurn
            $0.turnStarted = false
            $0.isCompacting = false
            $0.seenAssistantUUIDs = []
            $0.streamedBlocks = [:]
            $0.assignedBlockIndices = [:]
            $0.assistantBlockCounters = [:]
            $0.streamMessageID = nil
            $0.openStreamBlocks = [:]
            $0.streamUsage = [:]
            $0.emittedAssistantText = false
            $0.rateLimitResetAt = nil
            $0.blockedAssistantError = nil
            $0.retryID = nil
        }
        let content: JSONValue = [["type": "text", "text": .string(text)]]
        guard connection.write([
            "type": "user",
            "message": ["role": "user", "content": content],
            "parent_tool_use_id": .null,
            "uuid": .string(uuid),
            "client_composed": true,
        ]) else {
            state.withLock { $0.turn = nil }
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "claude"])
        }
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws {
        let target = ClaudeDriver.permissionMode(mode)
        guard state.withLock({ $0.appliedMode != target }) else { return }
        state.withLock { $0.appliedMode = nil }
        let reply = try await connection.control("set_permission_mode", ["mode": .string(target)], timeout: .seconds(15))
        if let actual = reply["mode"]?.string, Self.reportedMode(actual) != target {
            throw ProviderFailure(VPErrorCode.providerUnsupportedMode, ["driver": "claude", "mode": target])
        }
        state.withLock { $0.appliedMode = target }
    }

    func steer(_ input: TurnInput) async throws {
        throw ProviderFailure(VPErrorCode.turnSteerUnsupported, ["driver": "claude"])
    }

    func interrupt() async throws {
        let (drained, turn) = state.withLock { state -> ([(String, PendingApproval)], String?) in
            defer { state.approvals = [:] }
            return (Array(state.approvals), state.turn)
        }
        for (requestID, pending) in drained {
            if pending.subtype == "elicitation" {
                connection.controlResponse(requestID: requestID, response: ["action": "cancel"])
            } else {
                var payload: [String: JSONValue] = [
                    "behavior": "deny",
                    "message": "Interrupted by the user",
                    "decisionClassification": "user_reject",
                    "interrupt": true,
                ]
                if let toolUseID = pending.toolUseID { payload["toolUseID"] = .string(toolUseID) }
                connection.controlResponse(requestID: requestID, response: .object(payload))
            }
            emit(.requestWithdrawn(nativeRequestID: requestID), turn: turn)
        }
        _ = try? await connection.control("interrupt", timeout: .seconds(10))
    }

    func compact() async throws {
        let (closed, running) = state.withLock { ($0.closed, $0.turn != nil) }
        guard !closed else {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "claude"])
        }
        guard !running else {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "claude", "step": "compact"])
        }
        state.withLock { $0.lastContext = nil }
        let uuid = UUID().uuidString
        state.withLock {
            $0.turn = uuid
            $0.turnStarted = false
            $0.isCompacting = true
            $0.seenAssistantUUIDs = []
            $0.streamedBlocks = [:]
            $0.assignedBlockIndices = [:]
            $0.assistantBlockCounters = [:]
            $0.streamMessageID = nil
            $0.openStreamBlocks = [:]
            $0.streamUsage = [:]
            $0.emittedAssistantText = false
            $0.rateLimitResetAt = nil
            $0.blockedAssistantError = nil
            $0.retryID = nil
        }
        let content: JSONValue = [["type": "text", "text": "/compact"]]
        guard connection.write([
            "type": "user",
            "message": ["role": "user", "content": content],
            "parent_tool_use_id": .null,
            "uuid": .string(uuid),
            "client_composed": true,
        ]) else {
            state.withLock { $0.turn = nil }
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "claude"])
        }
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        guard let pending = state.withLock({ $0.approvals.removeValue(forKey: nativeRequestID) }) else { throw DecisionSendError.notPending }
        if pending.subtype == "elicitation" {
            let response: JSONValue
            switch decision.kind {
            case .accept, .acceptForSession, .answer:
                var content: [String: JSONValue] = [:]
                for answer in decision.answers {
                    guard let encoded = ClaudeMapping.encodedElicitationValue(
                        answer.values,
                        schema: pending.schemaProperties?[answer.questionID]
                    ) else { continue }
                    content[answer.questionID] = encoded
                }
                response = ["action": "accept", "content": .object(content)]
            case .decline, .declineForSession:
                response = ["action": "decline"]
            case .cancel:
                response = ["action": "cancel"]
            }
            guard connection.controlResponse(requestID: nativeRequestID, response: response) else { throw DecisionSendError.incompleteWrite }
            if decision.kind == .cancel {
                try? await interrupt()
            }
            return
        }
        var payload: [String: JSONValue]
        switch decision.kind {
        case .accept, .acceptForSession:
            payload = [
                "behavior": "allow",
                "updatedInput": pending.input,
                "decisionClassification": .string(decision.kind == .acceptForSession ? "user_permanent" : "user_temporary"),
            ]
            if decision.kind == .acceptForSession {
                let updates = ClaudeMapping.sessionPermissionUpdates(toolName: pending.toolName, suggestions: pending.permissionSuggestions)
                if !updates.isEmpty { payload["updatedPermissions"] = .array(updates) }
            }
        case .answer:
            var updated = pending.input.object ?? [:]
            if pending.toolName == "AskUserQuestion" {
                var answersObj: [String: JSONValue] = [:]
                for answer in decision.answers {
                    answersObj[answer.questionID] = .string(answer.values.joined(separator: ", "))
                }
                updated["answers"] = .object(answersObj)
            }
            payload = ["behavior": "allow", "updatedInput": .object(updated),
                       "decisionClassification": "user_temporary"]
        default:
            payload = ["behavior": "deny", "message": .string(decision.feedback?.isEmpty == false ? decision.feedback! : "Denied by the user"),
                       "decisionClassification": "user_reject"]
            if decision.kind == .cancel { payload["interrupt"] = true }
        }
        if let toolUseID = pending.toolUseID { payload["toolUseID"] = .string(toolUseID) }
        guard connection.controlResponse(requestID: nativeRequestID, response: .object(payload)) else { throw DecisionSendError.incompleteWrite }
    }

    func close() async {
        let wasOpen = state.withLock { state -> Bool in defer { state.closed = true }; return !state.closed }
        guard wasOpen else { return }
        continuation.finish()
        await process?.terminate(grace: .seconds(1))
        exitReporter?.report()
    }

    private func exited(_ error: DomainError) {
        let wasOpen = state.withLock { state -> Bool in
            defer { state.closed = true }
            return !state.closed
        }
        guard wasOpen else { return }
        emit(.sessionExited(error))
        continuation.finish()
    }
}

extension ClaudeDriver {
    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        guard let path = locateExecutable(override: context.executablePath, environment: context.environment)
        else { return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotInstalled, ["driver": kind])) }
        // `--bare` (2.1.340, verified 2026-12-09): skips hooks, keychain reads,
        // plugin sync and prefetches, and the catalog the handshake publishes is
        // identical to a full session's — without it the user's SessionStart
        // hooks would fire inside the scratch workspace. No user message is ever
        // sent: no tokens are spent, `session_state` stays `idle` and no session
        // file is written. Plugin-provided models are the one gap bare mode
        // cannot see; the session-time publish corrects the catalog on first use.
        var arguments = ["-p", "--bare", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--permission-prompt-tool=stdio", "--permission-prompts", "host"]
        if !FileManager.default.fileExists(atPath: "/Library/Application Support/ClaudeCode/managed-mcp.json") {
            arguments.append("--strict-mcp-config")
        }
        do {
            return try await withManagedProcess(
                executable: path,
                arguments: arguments,
                environment: context.environment,
                directory: context.workspacePath,
                driver: kind,
                owner: context.instanceID.rawValue,
                observer: context.processObserver
            ) { process, _ in
                let harvested = try await Self.harvestResult(connection: ClaudeConnection(process: process, trace: nil))
                return HarvestResult(models: harvested.models, slashCommands: harvested.slashCommands)
            }
        } catch let failure as ProviderFailure {
            return HarvestResult(models: [], error: failure.error)
        } catch {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind]))
        }
    }

    /// The wire dance, isolated from process management so tests can drive it
    /// over a scripted connection: `initialize` alone carries the catalog.
    static func harvest(connection: ClaudeConnection) async throws -> [ModelInfo] {
        try await harvestResult(connection: connection).models
    }

    static func harvestResult(connection: ClaudeConnection) async throws -> (models: [ModelInfo], slashCommands: [SlashCommandInfo]) {
        let response: JSONValue
        do {
            response = try await connection.control("initialize", timeout: .seconds(30))
        } catch {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "claude", "step": "initialize"])
        }
        return (ClaudeMapping.models(response["models"]), ClaudeMapping.slashCommands(response["commands"]))
    }
}
