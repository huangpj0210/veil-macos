import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Pi coding agent (`@earendil-works/pi-coding-agent`) over its native headless
/// JSONL RPC protocol (`pi --mode rpc`).
public struct PiDriver: ProviderDriver {
    public let kind = "pi"
    public static let minimumVersion = SemanticVersion("1.7.0")!
    public static let defaultDirectories = ["~/.local/bin", "~/.pi/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    public static let isolation = AgentIsolation("1.7.0", ".pi/agent/skills",
                                                 homeDirectories: [".pi/agent", ".pi/agent/sessions"],
                                                 homePathVariables: ["PI_CODING_AGENT_DIR": ".pi/agent",
                                                                     "PI_CODING_AGENT_SESSION_DIR": ".pi/agent/sessions"],
                                                 staticVariables: ["PI_SKIP_VERSION_CHECK": "1"])
    public static let descriptor = DriverDescriptor(supportsPassiveLoginCheck: false,
                                                  receivesBuiltinMCP: true,
                                                  supportsCatalogHarvest: true,
                                                  harvestsSlashCommands: true,
                                                  executable: "pi",
                                                  defaultDirectories: defaultDirectories,
                                                  minimumVersion: minimumVersion,
                                                  isolation: isolation,
                                                  apiKeySupport: .modelProviders(environmentVariables: PiProviders.environmentVariables,
                                                                                 logoutArguments: PiProviders.logoutArguments),
                                                  additiveLogin: true)
    public var descriptor: DriverDescriptor { Self.descriptor }

    public init() {}

    public static var capabilities: Capabilities {
        var capabilities = Capabilities(permissionModes: [.fullAccess])
        capabilities.modeSupport = [
            .supervised: RuntimeModeSupport(fallback: .fullAccess),
            .autoAcceptEdits: RuntimeModeSupport(fallback: .fullAccess),
            .auto: RuntimeModeSupport(fallback: .fullAccess),
            .fullAccess: RuntimeModeSupport(nativeID: nil),
        ]
        capabilities.steer = true
        capabilities.resume = true
        capabilities.modelSwitchInSession = true
        capabilities.systemInstructions = true
        capabilities.imageInput = true
        capabilities.mcp = .http
        capabilities.usageReporting = true
        capabilities.compaction = true
        capabilities.skillCommandPrefix = "skill:"
        capabilities.modelProviders = PiProviders.options
        capabilities.accountLoginTargets = PiProviders.accountLoginTargets
        capabilities.loginTargetKind = .modelProvider
        return capabilities
    }

    static func offlineEnvironment(_ base: [String: String]) -> [String: String] {
        var env = base
        env["PI_OFFLINE"] = "1"
        env["PI_SKIP_VERSION_CHECK"] = "1"
        return env
    }

    static func canonicalWorkspace(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        let env = Self.offlineEnvironment(context.environment)
        let cli: VerifiedCLI
        switch await probeStandardCLI(context, capabilities: Self.capabilities, environment: env) {
        case .ready(let verified): cli = verified
        case .failed(let result): return result
        }
        let setup = DomainError.Recovery.runSetup(instance: context.instanceID, driver: kind)
        guard let list = try? await CommandRunner.run(cli.path, ["--list-models", "--no-approve", "--no-mcp"], environment: env, timeout: .seconds(20)) else {
            return ProbeResult(state: .error, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                               error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind, "reason": "list-models"]))
        }
        if !list.succeeded {
            let combined = (list.stdout + "\n" + list.stderr).lowercased()
            if combined.contains("no api key") || combined.contains("not logged in")
                || combined.contains("unauthenticated") || combined.contains("login") {
                return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                                   error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"], recovery: [setup]))
            }
            return ProbeResult(state: .error, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                               error: DomainError(VPErrorCode.providerProtocolError, ["driver": kind, "step": "list-models"]))
        }
        guard PiMapping.listModelsHasCatalog(list.stdout) else {
            return ProbeResult(state: .notLoggedIn, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities,
                               error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": kind, "need": "model_provider"], recovery: [setup]))
        }
        return ProbeResult(state: .ready, version: cli.version.description, executablePath: cli.path, capabilities: Self.capabilities)
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        guard let path = locateExecutable(override: request.executablePath, environment: request.environment)
        else { throw ProviderFailure(VPErrorCode.providerNotInstalled, ["driver": kind]) }

        let workspace = Self.canonicalWorkspace(request.workspacePath)
        let sessionsDir = try Self.sessionsDirectory(for: request.environment)
        do {
            try FileManager.default.createDirectory(atPath: sessionsDir, withIntermediateDirectories: true)
        } catch {
            throw ProviderFailure(VPErrorCode.isolationFailed, ["driver": kind])
        }

        var launchEnv = request.environment
        launchEnv["PI_SKIP_VERSION_CHECK"] = "1"
        launchEnv["PI_CODING_AGENT_SESSION_DIR"] = sessionsDir

        var overlay: PiOverlay?
        if !request.allMCPServers.isEmpty {
            let built = try PiOverlay(environment: launchEnv, servers: request.allMCPServers)
            overlay = built
            launchEnv["PI_CODING_AGENT_DIR"] = built.directory.path
        }

        let nativeID = request.resumeNativeSessionID ?? UUID().uuidString
        var arguments = ["--mode", "rpc", "--session-dir", sessionsDir, "--session-id", nativeID, "--no-approve"]
        if let instructions = request.systemInstructions, !instructions.isEmpty {
            arguments += ["--append-system-prompt", instructions]
        }

        let process: ChildProcess
        do {
            process = try ChildProcess(executable: path, arguments: arguments, environment: launchEnv, directory: workspace)
        } catch {
            overlay?.cleanup()
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": kind, "reason": "spawn"])
        }
        request.processObserver?.started(process.stamp, kind: kind, owner: request.sessionID.rawValue)
        let stderrTail = StderrTailBuffer()
        stderrTail.drain(process.stderr)
        let trace = ProtocolTrace.open(in: request.traceDirectory, diagnostics: request.diagnostics, driver: kind, owner: request.sessionID.rawValue)
        let connection = PiConnection(process: process, trace: trace)
        let session = PiSession(connection: connection, process: process, overlay: overlay,
                                nativeID: nativeID, workspace: workspace, request: request, stderrTail: stderrTail)
        do {
            try await session.initialize(readingCommands: true)
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    static func sessionsDirectory(for environment: [String: String]) throws -> String {
        let isolated = environment["VEIL_AGENT_INSTANCE"] != nil
        let candidate: String
        if let explicit = environment["PI_CODING_AGENT_SESSION_DIR"], !explicit.isEmpty {
            candidate = explicit
        } else if let agentDir = environment["PI_CODING_AGENT_DIR"], !agentDir.isEmpty {
            candidate = (agentDir as NSString).appendingPathComponent("sessions")
        } else if isolated {
            let home = try IsolatedStorage.verifiedHome(in: environment)
            return home.appendingPathComponent(".pi/agent/sessions").path
        } else {
            let home = environment["HOME"] ?? NSHomeDirectory()
            return (home as NSString).appendingPathComponent(".pi/agent/sessions")
        }
        if isolated {
            let home = try IsolatedStorage.verifiedHome(in: environment)
            return try IsolatedStorage.resolvePath(candidate, inside: home, isolated: true).path
        }
        return candidate
    }
}

extension PiDriver {
    public func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        guard let path = locateExecutable(override: context.executablePath, environment: context.environment)
        else { return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotInstalled, ["driver": kind])) }

        let env = Self.offlineEnvironment(context.environment)
        let workspace = Self.canonicalWorkspace(context.workspacePath)
        let arguments = ["--mode", "rpc", "--no-session", "--no-mcp", "--no-approve"]
        do {
            return try await withManagedProcess(
                executable: path,
                arguments: arguments,
                environment: env,
                directory: workspace,
                driver: kind,
                owner: context.instanceID.rawValue,
                observer: context.processObserver
            ) { process, _ in
                await Self.harvest(connection: PiConnection(process: process, trace: nil), instance: context.instanceID)
            }
        } catch let failure as ProviderFailure {
            return HarvestResult(models: [], error: failure.error)
        } catch {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": kind]))
        }
    }

    static func harvest(connection: PiConnection, instance: InstanceID) async -> HarvestResult {
        do {
            let state = try await connection.command("get_state", timeout: .seconds(30))
            let modelsReply = try await connection.command("get_available_models", timeout: .seconds(30))
            let models = PiMapping.models(from: modelsReply, state: state)
            if models.isEmpty {
                let setup = DomainError.Recovery.runSetup(instance: instance, driver: "pi")
                return HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "pi", "need": "model_provider"], recovery: [setup]))
            }
            let commandsReply = try? await connection.command("get_commands", timeout: .seconds(15))
            return HarvestResult(models: models, slashCommands: PiMapping.slashCommands(from: commandsReply))
        } catch {
            return HarvestResult(models: [], error: DomainError(VPErrorCode.providerProtocolError, ["driver": "pi", "step": "harvest"]))
        }
    }
}

/// Strict LF-delimited JSONL transport for `pi --mode rpc`.
/// Splits strictly on LF (`0x0A`) and strips an optional trailing CR (`0x0D`),
/// preserving U+2028/U+2029 inside JSON strings (`docs/rpc.md`).
final class PiConnection: Sendable {
    enum Failure: Error, Equatable {
        case closed
        case timedOut
        case remote(command: String, message: String)
    }

    let frames: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation
    private let channel: NDJSONChannel
    private let requests = PendingRequestTable<String>(makeID: { "pi-\($0)" }, closedError: { Failure.closed })
    let frameHealth = FrameHealth(driver: "pi")

    init(input: AsyncStream<Data>, writer: @escaping @Sendable (Data) -> Bool, trace: ProtocolTrace? = nil,
         onMaxLineExceeded: (@Sendable () -> Void)? = nil) {
        self.channel = NDJSONChannel(writer: writer, trace: trace)
        (frames, continuation) = AsyncStream<JSONValue>.makeStream()
        channel.start(
            input: input,
            stripCR: true,
            flushTrailingOnEOF: true,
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
        if frame["type"]?.string == "response", let id = frame["id"]?.string, !id.hasPrefix("pi-async-") {
            if frame["success"]?.bool == true {
                requests.resolve(id, returning: frame["data"] ?? .null)
            } else {
                let command = frame["command"]?.string ?? ""
                let message = frame["error"]?.string ?? frame["error"].flatMap { ProviderMapping.compactJSON($0) } ?? "rpc_error"
                requests.fail(id, throwing: Failure.remote(command: command, message: message))
            }
            return
        }
        continuation.yield(frame)
    }

    private func close() {
        requests.closeAll()
        continuation.finish()
    }

    @discardableResult
    func write(_ frame: JSONValue) -> Bool {
        guard let data = try? frame.compacted.serialized() else { return false }
        return channel.writeLine(data)
    }

    static func nextAsyncID() -> String {
        "pi-async-\(UUID().uuidString)"
    }

    func sendAsync(_ type: String, id: String? = nil, fields: [String: JSONValue] = [:]) -> String? {
        let id = id ?? Self.nextAsyncID()
        var payload = fields
        payload["id"] = .string(id)
        payload["type"] = .string(type)
        guard write(.object(payload)) else { return nil }
        return id
    }

    func command(_ type: String, fields: [String: JSONValue] = [:], timeout: Duration = .seconds(30)) async throws -> JSONValue {
        try await requests.send(timeout: timeout, timedOutError: { Failure.timedOut }) { [self] id in
            var payload = fields
            payload["id"] = .string(id)
            payload["type"] = .string(type)
            return write(.object(payload))
        }
    }
}

struct TurnUsageAccumulator: Sendable {
    var input: UInt64 = 0
    var cached: UInt64 = 0
    var output: UInt64 = 0
    var reasoning: UInt64 = 0

    mutating func add(_ usage: Usage) -> Usage {
        input += usage.inputTokens
        cached += usage.cachedInputTokens
        output += usage.outputTokens
        reasoning += usage.reasoningTokens
        return Usage(inputTokens: input, cachedInputTokens: cached, outputTokens: output, reasoningTokens: reasoning)
    }
}

final class PiSession: ProviderSession {
    let capabilities = PiDriver.capabilities
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let connection: PiConnection
    private let process: ChildProcess?
    private let overlay: PiOverlay?
    private let fallbackSessionID: String
    let instanceID: InstanceID
    let workspace: String
    private let exitReporter: ProcessExitReporter?

    struct State {
        var turn: String?
        var turnCount = 0
        var turnStartedEmitted = false
        var streamingSeen = false
        var compacting = false
        var compactingTurn = false
        var handledPendingCompaction = false
        var promptCommandID: String?
        var interrupted = false
        var closed = false
        var baselineModel: String?
        var baselineThinking: String?
        var modelOverridden = false
        var thinkingOverridden = false
        var currentModel: String?
        var currentThinking: String?
        var models: [ModelInfo] = []
        var contextWindows: [String: UInt64] = [:]
        var messageCount = 0
        var openTextBlocks: [Int64: (id: String, emitted: Bool)] = [:]
        var openThinkingBlocks: [Int64: (id: String, emitted: Bool)] = [:]
        var activeTools: [String: (name: String, args: JSONValue?)] = [:]
        var activeToolOutputSnapshots: [String: String] = [:]
        var activeToolOutputTotalBytes: [String: UInt64] = [:]
        var pendingUI: [String: (method: String, timer: Task<Void, Never>?)] = [:]
        var retryOpen = false
        var turnError: String?
        var turnUsage = TurnUsageAccumulator()

        mutating func drainPendingUI() -> [(String, Task<Void, Never>?)] {
            let drained = pendingUI.map { ($0.key, $0.value.timer) }
            pendingUI.removeAll()
            return drained
        }

        mutating func resetTurnState() {
            turn = nil
            turnError = nil
            interrupted = false
            streamingSeen = false
            handledPendingCompaction = false
            promptCommandID = nil
            openTextBlocks = [:]
            openThinkingBlocks = [:]
            activeTools = [:]
            activeToolOutputSnapshots = [:]
            activeToolOutputTotalBytes = [:]
            turnUsage = TurnUsageAccumulator()
        }
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    init(connection: PiConnection, process: ChildProcess?, overlay: PiOverlay?,
         nativeID: String, workspace: String, request: SessionRequest, stderrTail: StderrTailBuffer? = nil) {
        self.connection = connection
        self.process = process
        self.overlay = overlay
        fallbackSessionID = nativeID
        instanceID = request.instanceID
        self.workspace = workspace
        exitReporter = ProcessExitReporter(observer: request.processObserver, process: process)
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
        Task.detached { [self] in
            for await frame in connection.frames { handle(frame) }
            let status = await process?.wait()
            exitReporter?.report()
            await stderrTail?.settle()
            exited(ProcessDiagnostics.attach(stderrTail, to: DomainError(
                VPErrorCode.providerProcessExited, ["driver": "pi", "status": status.map(String.init) ?? "closed"])))
        }
    }

    func initialize(readingCommands: Bool = false) async throws {
        do {
            let stateReply = try await connection.command("get_state", timeout: .seconds(30))
            let modelsReply = try await connection.command("get_available_models", timeout: .seconds(30))
            let commandsReply = readingCommands ? (try? await connection.command("get_commands", timeout: .seconds(15))) : nil
            let sessionID = stateReply["sessionId"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackSessionID
            let activeModel = PiMapping.activeModelID(from: stateReply)
            let activeThinking = stateReply["thinkingLevel"]?.string
            let catalog = PiMapping.models(from: modelsReply, state: stateReply)
            var windows = PiMapping.contextWindows(from: modelsReply)
            if let activeModel, let stateWin = stateReply["model"]?["contextWindow"]?.tokenCount, stateWin > 0 {
                windows[activeModel] = stateWin
            }
            let resolvedWindows = windows
            let commands = PiMapping.slashCommands(from: commandsReply)
            state.withLock {
                $0.baselineModel = activeModel
                $0.baselineThinking = activeThinking
                $0.currentModel = activeModel
                $0.currentThinking = activeThinking
                $0.models = catalog
                $0.contextWindows = resolvedWindows
            }
            continuation.yield(SessionEvent(.sessionReady(nativeSessionID: sessionID)))
            if !catalog.isEmpty {
                continuation.yield(SessionEvent(.modelsPublished(catalog)))
            }
            if !commands.isEmpty {
                continuation.yield(SessionEvent(.slashCommandsPublished(commands)))
            }
        } catch {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "pi", "step": "initialize"])
        }
    }

    func emit(_ event: AgentEvent, turn: String? = nil) {
        continuation.yield(SessionEvent(event, nativeTurnID: turn))
    }

    private func configure(_ turn: TurnStart) async throws {
        let (baselineModel, baselineThinking, modelOverridden, thinkingOverridden, currentModel, catalog) = state.withLock {
            ($0.baselineModel, $0.baselineThinking, $0.modelOverridden, $0.thinkingOverridden, $0.currentModel, $0.models)
        }
        let explicitModel = turn.selection.model.flatMap { $0.isEmpty ? nil : $0 }
        let targetModel: String?
        if let explicitModel {
            targetModel = explicitModel
        } else if modelOverridden, let baselineModel {
            targetModel = baselineModel
        } else {
            targetModel = nil
        }

        if let targetModel, targetModel != currentModel {
            guard let split = PiMapping.splitModelID(targetModel, catalog: catalog) else {
                throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "pi", "model": targetModel])
            }
            do {
                let modelReply = try await connection.command("set_model", fields: [
                    "provider": .string(split.provider),
                    "modelId": .string(split.modelID),
                ], timeout: .seconds(20))
                state.withLock {
                    $0.currentModel = targetModel
                    $0.modelOverridden = (explicitModel != nil && explicitModel != $0.baselineModel)
                    // Pi's setModel resets thinkingLevel to the new model's default unless echoed.
                    $0.currentThinking = modelReply["thinkingLevel"]?.string
                    if let win = modelReply["contextWindow"]?.tokenCount, win > 0 {
                        $0.contextWindows[targetModel] = win
                    }
                }
            } catch let PiConnection.Failure.remote(_, message) {
                if case let .failed(error) = PiMapping.outcome(errorMessage: message, aborted: false, instance: instanceID, model: targetModel),
                   error.code != VPErrorCode.providerTurnFailed {
                    throw ProviderFailure(error)
                }
                throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "pi", "step": "set_model", "message": message])
            } catch PiConnection.Failure.closed {
                throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "pi"])
            } catch {
                throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "pi", "step": "set_model"])
            }
        }

        let effectiveModel = targetModel ?? state.withLock(\.currentModel)
        let explicitEffort = turn.selection.options[VPSelectionOption.effort].flatMap { $0.isEmpty ? nil : $0 }
        let catalogEntry = effectiveModel.flatMap { id in state.withLock { $0.models.first { $0.id == id } } }
        let desiredEffort: String?
        if let explicitEffort {
            desiredEffort = explicitEffort
        } else if thinkingOverridden || (explicitModel == nil && modelOverridden),
                  effectiveModel == baselineModel, let baselineThinking, !baselineThinking.isEmpty {
            desiredEffort = baselineThinking
        } else {
            desiredEffort = nil
        }
        if let desiredEffort, !desiredEffort.isEmpty {
            if let catalogEntry, !catalogEntry.efforts.isEmpty, !catalogEntry.efforts.contains(desiredEffort) {
                throw ProviderFailure(VPErrorCode.providerInvalidEffort, ["driver": "pi"])
            }
            if state.withLock(\.currentThinking) != desiredEffort {
                do {
                    _ = try await connection.command("set_thinking_level", fields: ["level": .string(desiredEffort)], timeout: .seconds(20))
                    state.withLock {
                        $0.currentThinking = desiredEffort
                        $0.thinkingOverridden = (explicitEffort != nil)
                    }
                } catch let PiConnection.Failure.remote(_, message) {
                    throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "pi", "step": "set_thinking_level", "message": message])
                } catch PiConnection.Failure.closed {
                    throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "pi"])
                } catch {
                    throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "pi", "step": "set_thinking_level"])
                }
            }
        } else if explicitEffort == nil && thinkingOverridden {
            state.withLock { $0.thinkingOverridden = false }
        }
    }

    func startTurn(_ turn: TurnStart) async throws {
        let text = PiMapping.promptText(turn.input)
        let images = PiMapping.images(turn.input)
        guard !text.isEmpty || !images.isEmpty else {
            throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "message"])
        }
        if images.isEmpty {
            let parsed = PiMapping.parseCompactCommand(text)
            if parsed.isCompact {
                try await startCompactionTurn(customInstructions: parsed.customInstructions)
                return
            }
        }
        let waitDeadline = ContinuousClock.now + .seconds(30)
        while state.withLock({ $0.compacting && !$0.closed }), ContinuousClock.now < waitDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        try await configure(turn)

        let nativeTurn = state.withLock { state -> String in
            state.turnCount += 1
            let id = "pi-turn-\(state.turnCount)"
            state.turn = id
            state.turnStartedEmitted = true
            state.streamingSeen = false
            state.compactingTurn = false
            state.handledPendingCompaction = false
            state.interrupted = false
            state.turnError = nil
            state.openTextBlocks = [:]
            state.openThinkingBlocks = [:]
            state.activeTools = [:]
            state.activeToolOutputSnapshots = [:]
            state.activeToolOutputTotalBytes = [:]
            state.retryOpen = false
            state.turnUsage = TurnUsageAccumulator()
            return id
        }
        emit(.turnStarted(nativeTurnID: nativeTurn), turn: nativeTurn)

        var fields: [String: JSONValue] = ["message": .string(text)]
        if !images.isEmpty { fields["images"] = .array(images) }

        let promptID = PiConnection.nextAsyncID()
        state.withLock {
            if $0.turn == nativeTurn { $0.promptCommandID = promptID }
        }
        guard connection.sendAsync("prompt", id: promptID, fields: fields) != nil else {
            state.withLock { if $0.turn == nativeTurn { $0.resetTurnState() } }
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "pi"])
        }
    }

    func steer(_ input: TurnInput) async throws {
        guard state.withLock({ $0.turn != nil && !$0.compactingTurn }) else {
            throw ProviderFailure(VPErrorCode.threadNotRunning, ["driver": "pi"])
        }
        let text = PiMapping.promptText([input])
        let images = PiMapping.images([input])
        guard !text.isEmpty || !images.isEmpty else {
            throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "message"])
        }
        var fields: [String: JSONValue] = ["message": .string(text), "streamingBehavior": "steer"]
        if !images.isEmpty { fields["images"] = .array(images) }
        do {
            _ = try await connection.command("prompt", fields: fields, timeout: .seconds(20))
        } catch let PiConnection.Failure.remote(_, message) {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "pi", "step": "steer", "message": message])
        } catch PiConnection.Failure.closed {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "pi"])
        } catch {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "pi", "step": "steer"])
        }
    }

    func interrupt() async throws {
        let (pending, turn) = state.withLock { state -> ([(String, Task<Void, Never>?)], String?) in
            state.interrupted = true
            return (state.drainPendingUI(), state.turn)
        }
        for (id, timer) in pending {
            timer?.cancel()
            connection.write(["type": "extension_ui_response", "id": .string(id), "cancelled": true])
            emit(.requestWithdrawn(nativeRequestID: id), turn: turn)
        }
        _ = try? await connection.command("clear_queue", timeout: .seconds(5))
        _ = try? await connection.command("abort", timeout: .seconds(15))
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        guard let pending = state.withLock({ $0.pendingUI.removeValue(forKey: nativeRequestID) }) else { throw DecisionSendError.notPending }
        pending.timer?.cancel()
        guard connection.write(PiMapping.extensionUIResponse(id: nativeRequestID, method: pending.method, decision: decision))
        else { throw DecisionSendError.incompleteWrite }
    }

    func compact() async throws {
        try await startCompactionTurn(customInstructions: nil)
    }

    private func startCompactionTurn(customInstructions: String?) async throws {
        guard state.withLock({ !$0.closed && $0.turn == nil }) else {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "pi"])
        }
        let nativeTurn = state.withLock { state -> String in
            state.turnCount += 1
            let id = "pi-compact-\(state.turnCount)"
            state.turn = id
            state.turnStartedEmitted = true
            state.compacting = true
            state.compactingTurn = true
            state.interrupted = false
            state.turnError = nil
            return id
        }
        emit(.turnStarted(nativeTurnID: nativeTurn), turn: nativeTurn)
        var fields: [String: JSONValue] = [:]
        if let customInstructions, !customInstructions.isEmpty {
            fields["customInstructions"] = .string(customInstructions)
        }
        Task.detached { [self] in
            let outcome: TurnOutcome
            do {
                let reply = try await connection.command("compact", fields: fields, timeout: .seconds(600))
                let window = state.withLock { state in state.currentModel.flatMap { state.contextWindows[$0] } }
                if let after = reply["estimatedTokensAfter"]?.tokenCount, after > 0 {
                    emit(.contextUpdated(ContextUsage(usedTokens: after, windowTokens: window.flatMap { $0 > 0 ? $0 : nil })), turn: nativeTurn)
                } else {
                    emit(.contextUpdated(nil), turn: nativeTurn)
                }
                outcome = .completed
            } catch let PiConnection.Failure.remote(_, message) {
                let (aborted, model) = state.withLock { ($0.interrupted, $0.currentModel) }
                outcome = PiMapping.outcome(errorMessage: message, aborted: aborted, instance: instanceID, model: model)
            } catch PiConnection.Failure.closed {
                return
            } catch {
                let (aborted, model) = state.withLock { ($0.interrupted, $0.currentModel) }
                outcome = PiMapping.outcome(errorMessage: "compaction_failed", aborted: aborted, instance: instanceID, model: model)
            }
            let finished = state.withLock { state -> Bool in
                state.compacting = false
                guard state.turn == nativeTurn, !state.closed else { return false }
                state.turn = nil
                state.compactingTurn = false
                return true
            }
            if finished {
                emit(.turnCompleted(outcome), turn: nativeTurn)
            }
        }
    }

    func close() async {
        let (wasOpen, pending) = state.withLock { state -> (Bool, [(String, Task<Void, Never>?)]) in
            defer { state.closed = true }
            return (!state.closed, state.drainPendingUI())
        }
        guard wasOpen else { return }
        for (_, timer) in pending { timer?.cancel() }
        if let process {
            await process.terminate(grace: .seconds(2))
            exitReporter?.report()
        }
        overlay?.cleanup()
        continuation.finish()
    }

    func ensureTurnStarted(_ nativeTurn: String?) {
        guard let nativeTurn else { return }
        let shouldEmit = state.withLock { state -> Bool in
            guard state.turn == nativeTurn, !state.turnStartedEmitted else { return false }
            state.turnStartedEmitted = true
            return true
        }
        if shouldEmit {
            emit(.turnStarted(nativeTurnID: nativeTurn), turn: nativeTurn)
        }
    }

    private func exited(_ error: DomainError) {
        let (open, pending) = state.withLock { state -> (Bool, [(String, Task<Void, Never>?)]) in
            defer { state.closed = true }
            return (!state.closed, state.drainPendingUI())
        }
        guard open else { return }
        for (_, timer) in pending { timer?.cancel() }
        overlay?.cleanup()
        continuation.yield(SessionEvent(.sessionExited(error)))
        continuation.finish()
    }
}
