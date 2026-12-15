import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

final class ACPSession: ProviderSession {
    let capabilities: Capabilities
    let events: AsyncStream<SessionEvent>
    let continuation: AsyncStream<SessionEvent>.Continuation
    let rpc: JSONRPCConnection
    private let process: ChildProcess?
    let profile: ACPProfile
    let instanceID: InstanceID
    private let workspace: String
    private let features: ACPFeatures
    private let builtinTools: Set<String>
    private let collaborationTools: Set<String>
    let accountDefault: String?

    struct Pending {
        var id: JSONValue
        var options: [JSONValue]
        var isUserInput: Bool = false
    }
    struct State {
        var sessionID = ""
        var turn: String?
        var lastCompletedTurn: String?
        var turnCount = 0
        var runtimeMode = RuntimeMode.supervised
        var pending: [String: Pending] = [:]
        var tools: [String: [String: JSONValue]] = [:]
        var ignoredTools: Set<String> = []
        var commandOutputSnapshots: [String: String] = [:]
        var updateStepsTracker = ACPAntigravitySupport.UpdateStepsTracker()
        var turnActive = false
        var children = ACPChildren()
        var segment = 0
        var messageID: String?
        var messageEndsBoundary = false
        var messageBacktickParity = false
        var messageEndsNewline = false
        var diagnosticCandidate: (turn: String, item: String, text: String)?
        var thoughtID: String?
        var retryOpen = false
        var loading = false
        var closed = false
        /// Prompts in flight, awaited before the session is reported lost, so a
        /// completion the agent already sent is never dropped to a race (§6.4).
        var prompts: [String: Task<Void, Never>] = [:]
        /// Session configuration options by id, the full set as the agent last published it.
        var configOptions: [String: JSONValue] = [:]
        var configRevision = 0
        var earlyOptions: (session: String, value: JSONValue)?
        var earlyCommands: (session: String, raw: JSONValue)?
        var earlyMode: (session: String, mode: String)?
        var defaultModel: String?
        var defaultEffort: String?
        var effortOverridden = false
        var deferredEffortOverridden = false
        var requestedModel: String?
        var finishedPrompts: Set<String> = []
        /// The legacy `models` object of the session response, for the catalog and variant lookup.
        var legacyModels: JSONValue?
        var legacyModeIDs: [String] = []
        var legacyModeCurrent: String?
        /// Host instructions to prepend to the first turn when the agent has no system prompt channel.
        var instructionsPending: String?
        /// Slash commands the session advertises, by name (`available_commands_update`).
        var commands: Set<String> = []
        var opened = false
        var advertisedCommands: [SlashCommandInfo] = []
        var publishedCommands: [SlashCommandInfo] = []

        mutating func resetMessageState() {
            messageID = nil
            messageEndsBoundary = false
            messageBacktickParity = false
            messageEndsNewline = false
        }

        mutating func resetChunkState() {
            resetMessageState()
            thoughtID = nil
        }

        /// Some CLIs send a diagnostic as ordinary text and then end the prompt
        /// successfully. Hold only a matching prefix, across chunk boundaries.
        /// Any other output releases it immediately and disarms this turn.
        mutating func checkDiagnostic(_ event: AgentEvent, turn: String, signature: String, driver: String) -> [AgentEvent]? {
            if case .turnStarted = event {
                diagnosticCandidate = (turn, "", "")
                return nil
            }
            guard let candidate = diagnosticCandidate, candidate.turn == turn else { return nil }
            switch event {
            case .contextUpdated, .slashCommandsPublished:
                return nil
            case let .usageUpdated(usage) where usage.outputTokens == 0 && usage.reasoningTokens == 0:
                return nil
            case let .textDelta(item, .assistantMessage, chunk) where candidate.item.isEmpty || item == candidate.item:
                // Allow a surrounding line break on either side, including CRLF.
                guard candidate.text.utf8.count + chunk.utf8.count <= signature.utf8.count + 4 else { break }
                let text = candidate.text + chunk
                guard signature.hasPrefix(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { break }
                diagnosticCandidate = (turn, item, text)
                return []
            case .turnCompleted(.completed):
                let message = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !message.isEmpty, message == signature else { break }
                diagnosticCandidate = nil
                let error = DomainError(VPErrorCode.providerTurnFailed, ["driver": driver, "message": message])
                let item = AgentItem(nativeID: candidate.item, kind: .error, status: .failed, error: error)
                return [.itemCompleted(item), .turnCompleted(.failed(error))]
            default:
                break
            }
            diagnosticCandidate = nil
            guard !candidate.text.isEmpty else { return nil }
            return [.textDelta(nativeItemID: candidate.item, kind: .assistantMessage, text: candidate.text), event]
        }
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    private init(rpc: JSONRPCConnection, process: ChildProcess?, profile: ACPProfile, features: ACPFeatures,
                 request: SessionRequest, stderrTail: StderrTailBuffer?, reportExit: @escaping @Sendable () -> Void) {
        self.rpc = rpc
        self.process = process
        self.profile = profile
        self.features = features
        let endpoint = request.mcp
        builtinTools = features.httpMCP || endpoint?.stdioServer != nil ? endpoint?.builtinTools ?? [] : []
        collaborationTools = builtinTools.intersection(endpoint?.collaborationTools ?? [])
        accountDefault = request.defaultModelID
        instanceID = request.instanceID
        workspace = request.workspacePath
        var negotiated = profile.capabilities
        negotiated.mcp = features.httpMCP ? .http : .stdio
        capabilities = negotiated
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
        state.withLock { $0.runtimeMode = request.runtimeMode }
        Task.detached { [self] in
            for await message in rpc.incoming { handle(message) }
            // A dropped connection answers every pending prompt with `.closed`,
            // so these tasks finish promptly either way.
            for prompt in state.withLock({ Array($0.prompts.values) }) { await prompt.value }
            let status = await process?.wait()
            if process != nil { reportExit() }
            await stderrTail?.settle()
            exited(ProcessDiagnostics.attach(stderrTail, to: DomainError(
                VPErrorCode.providerProcessExited, ["driver": profile.kind, "status": status.map(String.init) ?? "closed"])))
        }
    }

    static func open(rpc: JSONRPCConnection, process: ChildProcess?, profile: ACPProfile, request: SessionRequest,
                     stderrTail: StderrTailBuffer? = nil,
                     reportExit: @escaping @Sendable () -> Void = {}) async throws -> ACPSession {
        var clientCapabilities: [String: JSONValue] = [
            "fs": ["readTextFile": false, "writeTextFile": false],
            "terminal": false,
        ]
        if profile.kind == "kiro" {
            clientCapabilities["_meta"] = ["kiro": ["hooks": ["enabled": true, "v2": true]]]
        }
        let initialize: JSONValue
        do {
            initialize = try await rpc.request("initialize", [
                "protocolVersion": 1, "clientInfo": ["name": "veil", "version": "0.1.0"],
                // Veil offers no file system or terminal of its own; agents use their tools under their own approvals.
                "clientCapabilities": .object(clientCapabilities),
            ], timeout: .seconds(30))
        } catch {
            // A CLI that dies before speaking the protocol explains itself on stderr.
            await stderrTail?.settle(within: .milliseconds(150))
            throw ProviderFailure(ProcessDiagnostics.attach(stderrTail, to: DomainError(
                VPErrorCode.providerProtocolError, ["driver": profile.kind, "step": "initialize"])))
        }
        let session = ACPSession(rpc: rpc, process: process, profile: profile,
                                 features: ACPMapping.features(initialize), request: request,
                                 stderrTail: stderrTail, reportExit: reportExit)
        try await session.begin(request: request, initialize: initialize)
        return session
    }

    private func authenticateIfNeeded(initialize: JSONValue, environment: [String: String], onAuthError: Bool) async -> Bool {
        let methods = (initialize["authMethods"]?.array ?? []).compactMap { $0["id"]?.string }
        guard !methods.isEmpty else { return false }
        let hasGeminiKey = environment["GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        var chosen: String?
        if profile.kind == "antigravity", hasGeminiKey, methods.contains("gemini-api-key") {
            chosen = "gemini-api-key"
        } else if onAuthError {
            if methods.contains("cached_token") {
                chosen = "cached_token"
            } else if hasGeminiKey, methods.contains("gemini-api-key") {
                chosen = "gemini-api-key"
            }
        }
        guard let methodID = chosen else { return false }
        do {
            _ = try await rpc.request("authenticate", ["methodId": .string(methodID)], timeout: .seconds(15))
            return true
        } catch {
            return false
        }
    }

    private func openSessionRequest(params: JSONValue, resumeNativeSessionID: String?) async throws -> JSONValue {
        if let resume = resumeNativeSessionID {
            var resumed = params.object ?? [:]
            resumed["sessionId"] = .string(resume)
            if features.resume {
                return try await rpc.request("session/resume", .object(resumed), timeout: .seconds(120))
            } else if features.load {
                // Loading replays the history as updates; the timeline has it already.
                state.withLock { $0.loading = true }
                defer { state.withLock { $0.loading = false } }
                return try await rpc.request("session/load", .object(resumed), timeout: .seconds(120))
            } else {
                throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": profile.kind])
            }
        }
        return try await rpc.request("session/new", params, timeout: .seconds(120))
    }

    private func begin(request: SessionRequest, initialize: JSONValue) async throws {
        var params: [String: JSONValue] = ["cwd": .string(workspace), "mcpServers": .array(request.acpMCPServers(http: features.httpMCP))]
        if let instructions = request.systemInstructions, features.systemPrompt {
            params["systemPrompt"] = ["mode": "append", "content": [["type": "text", "text": .string(instructions)]]]
        }
        _ = await authenticateIfNeeded(initialize: initialize, environment: request.environment, onAuthError: false)
        let result: JSONValue
        do {
            result = try await openSessionRequest(params: .object(params), resumeNativeSessionID: request.resumeNativeSessionID)
        } catch let error as JSONRPCConnection.RemoteError {
            if error.code == -32000, await authenticateIfNeeded(initialize: initialize, environment: request.environment, onAuthError: true) {
                do {
                    result = try await openSessionRequest(params: .object(params), resumeNativeSessionID: request.resumeNativeSessionID)
                } catch let retryError as JSONRPCConnection.RemoteError {
                    throw ProviderFailure(ACPMapping.setupFailure(retryError, driver: profile.kind, instance: instanceID,
                                                                  attemptedResume: request.resumeNativeSessionID != nil))
                }
            } else {
                throw ProviderFailure(ACPMapping.setupFailure(error, driver: profile.kind, instance: instanceID,
                                                              attemptedResume: request.resumeNativeSessionID != nil))
            }
        }
        guard let id = request.resumeNativeSessionID ?? result["sessionId"]?.string else {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": profile.kind, "step": "session"])
        }
        state.withLock { state in
            state.sessionID = id
            state.legacyModeCurrent = result["modes"]?["currentModeId"]?.string
            if let earlyMode = state.earlyMode, earlyMode.session == id {
                state.legacyModeCurrent = earlyMode.mode
            }
            state.earlyMode = nil
            state.legacyModeIDs = (result["modes"]?["availableModes"]?.array ?? []).compactMap { $0["id"]?.string }
            if let models = result["models"], !models.isNull,
               state.legacyModels == nil || models["availableModels"]?.array?.isEmpty == false { state.legacyModels = models }
            ACPMapping.absorb(result["configOptions"], into: &state.configOptions)
            if let early = state.earlyOptions, early.session == id {
                ACPMapping.absorb(early.value, into: &state.configOptions)
            }
            state.earlyOptions = nil
            if let earlyCmd = state.earlyCommands, earlyCmd.session == id {
                let parsed = ACPMapping.slashCommands(earlyCmd.raw)
                state.commands = Set(parsed.map(\.name))
                if !parsed.isEmpty { state.advertisedCommands = parsed }
            }
            state.earlyCommands = nil
            state.defaultModel = ACPMapping.configOption(state.configOptions, category: "model")?["currentValue"]?.string
                ?? state.legacyModels?["currentModelId"]?.string
            state.defaultEffort = ACPMapping.thinking(state.configOptions)?["currentValue"]?.string
            // Without a native channel the first turn carries the instructions as annotated context (§7.2).
            if let instructions = request.systemInstructions, !features.systemPrompt, request.resumeNativeSessionID == nil {
                state.instructionsPending = instructions
            }
        }
        continuation.yield(SessionEvent(.sessionReady(nativeSessionID: id)))
        publishCatalog()
        let initialCommands = state.withLock { state -> [SlashCommandInfo] in
            state.opened = true
            guard !state.advertisedCommands.isEmpty else { return [] }
            state.publishedCommands = state.advertisedCommands
            return state.advertisedCommands
        }
        if !initialCommands.isEmpty {
            continuation.yield(SessionEvent(.slashCommandsPublished(initialCommands)))
        }
    }

    func publishCatalog() {
        let (models, options, isLiveUpdate) = state.withLock { ($0.legacyModels, $0.configOptions, $0.opened) }
        var catalog = ACPMapping.catalog(models: models, configOptions: options, profile: profile, accountDefault: accountDefault)
        guard !catalog.isEmpty else { return }
        if profile.probeModelOptions {
            // In a user session currentValue is the thread's selection. Only
            // the disposable probe can tell us the model's original default.
            for i in catalog.indices { catalog[i].defaultEffort = nil }
        }
        let partial = profile.probeModelOptions || profile.deferredSelection != nil || (isLiveUpdate && profile.modelMetadataUpdate == nil)
        continuation.yield(SessionEvent(partial ? .modelOptionsObserved(catalog) : .modelsPublished(catalog)))
    }

    private func emit(_ event: AgentEvent, turn: String?) {
        if let turn, let signature = profile.standaloneFailureMessage,
           let events = state.withLock({ $0.checkDiagnostic(event, turn: turn, signature: signature, driver: profile.kind) }) {
            for replacement in events { continuation.yield(SessionEvent(replacement, nativeTurnID: turn)) }
        } else {
            continuation.yield(SessionEvent(event, nativeTurnID: turn))
        }
    }

    var sessionID: JSONValue { .string(state.withLock { $0.sessionID }) }

    // MARK: Turns

    func startTurn(_ turn: TurnStart) async throws {
        // Model first: the mode and thought-level options can depend on it.
        if let deferred = profile.deferredSelection {
            try await applyDeferredSelection(deferred, turn: turn)
        } else {
            let (defaultModel, defaultEffort, effortOverridden) = state.withLock { ($0.defaultModel, $0.defaultEffort, $0.effortOverridden) }
            let targetModel = turn.selection.model.flatMap { $0.isEmpty ? nil : $0 } ?? defaultModel
            if let model = targetModel { try await applyModel(model) }
            let requestedEffort = turn.selection.options[VPSelectionOption.effort]
            if let effort = requestedEffort, !effort.isEmpty {
                try await applyEffort(effort)
                state.withLock { $0.effortOverridden = true }
            } else if (requestedEffort == nil || requestedEffort?.isEmpty == true),
                      effortOverridden, targetModel == defaultModel, let defaultEffort,
                      let option = state.withLock({ ACPMapping.thinking($0.configOptions) }),
                      ACPMapping.values(option["options"]).contains(defaultEffort) {
                try await applyEffort(defaultEffort)
                state.withLock { $0.effortOverridden = false }
            }
        }
        try await applyMode(turn.runtimeMode)
        state.withLock { $0.runtimeMode = turn.runtimeMode }
        let instructions = state.withLock { state -> String? in
            defer { state.instructionsPending = nil }
            return state.instructionsPending
        }
        let supportsImages = capabilities.imageInput && (features.imageAdvertised ?? true)
        let params: JSONValue = ["sessionId": sessionID, "prompt": ACPMapping.prompt(turn.input, images: supportsImages, instructions: instructions)]
        await runPrompt(params)
    }

    /// THR-13: compaction is the agent's own advertised `compact` command sent
    /// as a bare prompt (measured on agy 1.5.27 and kimi 2.9.1; kimi compacts in
    /// the background after the turn, agy inside it). The command must actually
    /// be advertised — sending it to a session that never offered it is a guess.
    func compact() async throws {
        guard profile.compaction, state.withLock({ $0.commands.contains("compact") }) else {
            throw ProviderFailure(VPErrorCode.turnCompactionUnsupported, ["driver": profile.kind])
        }
        let params: JSONValue = ["sessionId": sessionID, "prompt": [["type": "text", "text": "/compact"]]]
        await runPrompt(params)
    }

    /// A prompt's full lifecycle: allocate the native turn id, announce the
    /// turn, write `session/prompt` before returning (so a rapid interrupt
    /// cannot overtake it), and complete when the prompt's answer arrives.
    private func runPrompt(_ params: JSONValue) async {
        let native = state.withLock { state -> String in
            state.turnCount += 1
            state.turn = "turn-\(state.turnCount)"
            state.turnActive = false
            state.ignoredTools = []
            state.resetChunkState()
            return "turn-\(state.turnCount)"
        }
        emit(.turnStarted(nativeTurnID: native), turn: native)
        // Wait until `session/prompt` is written to the pipe before returning so an
        // immediate `session/cancel` arrives after the prompt (§7.10).
        await withCheckedContinuation { (queued: CheckedContinuation<Void, Never>) in
            let box = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: queued)
            @Sendable func markQueued() {
                box.withLock { continuation -> CheckedContinuation<Void, Never>? in
                    defer { continuation = nil }
                    return continuation
                }?.resume()
            }
            let prompt = Task.detached { [self] in
                let outcome: TurnOutcome
                do {
                    let result = try await rpc.request("session/prompt", params, timeout: .seconds(86_400),
                                                       orderedReply: true, onQueued: markQueued)
                    markQueued()
                    let usageValue = result["usage"] ?? result["_meta"]?["usage"]
                    if let usage = ACPMapping.usage(usageValue, driver: profile.kind) { emit(.usageUpdated(usage), turn: native) }
                    outcome = ACPMapping.outcome(result["stopReason"]?.string, driver: profile.kind)
                } catch let error as JSONRPCConnection.RemoteError {
                    markQueued()
                    outcome = ACPMapping.promptOutcome(error, driver: profile.kind, instance: instanceID)
                } catch {
                    markQueued()
                    outcome = .failed(DomainError(VPErrorCode.providerProcessExited, ["driver": profile.kind]))
                }
                settleRetry(turn: native)
                let stalePending = state.withLock { state -> [(String, Pending)] in
                    if state.turn == native {
                        state.turn = nil
                        state.lastCompletedTurn = native
                        state.resetChunkState()
                    }
                    state.tools = [:]
                    state.ignoredTools = []
                    state.commandOutputSnapshots = [:]
                    state.updateStepsTracker.reset()
                    state.turnActive = false
                    state.children.endPrompt()
                    state.prompts[native] = nil
                    state.finishedPrompts.insert(native)
                    defer { state.pending = [:] }
                    return Array(state.pending)
                }
                for (reqID, req) in stalePending {
                    rpc.respond(id: req.id, result: ["outcome": ["outcome": "cancelled"]])
                    emit(.requestWithdrawn(nativeRequestID: reqID), turn: native)
                }
                emit(.turnCompleted(outcome), turn: native)
            }
            state.withLock {
                if $0.finishedPrompts.remove(native) == nil {
                    $0.prompts[native] = prompt
                }
            }
        }
    }

    func steer(_ input: TurnInput) async throws {
        guard profile.steerByPrompt else { throw ProviderFailure(VPErrorCode.turnSteerUnsupported, ["driver": profile.kind]) }
        guard state.withLock({ $0.turn != nil }) else { throw ProviderFailure(VPErrorCode.threadNotRunning, ["driver": profile.kind]) }
        // The interjection's own response carries no outcome of its own; the
        // original prompt's response still ends the turn.
        let supportsImages = capabilities.imageInput && (features.imageAdvertised ?? true)
        let params: JSONValue = ["sessionId": sessionID, "prompt": ACPMapping.prompt([input], images: supportsImages)]
        Task.detached { [self] in
            _ = try? await rpc.request("session/prompt", params, timeout: .seconds(86_400))
        }
    }

    func interrupt() async throws {
        if profile.deferredSelection != nil, !state.withLock(\.turnActive) {
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline, !state.withLock(\.turnActive), state.withLock({ $0.turn != nil && !$0.closed }) {
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        rpc.notify("session/cancel", ["sessionId": sessionID])
        // The protocol asks clients to settle open permission requests on cancel.
        let (pending, turn) = state.withLock { state -> ([(String, Pending)], String?) in
            defer { state.pending = [:] }
            return (Array(state.pending), state.turn)
        }
        for (native, request) in pending {
            rpc.respond(id: request.id, result: ["outcome": ["outcome": "cancelled"]])
            emit(.requestWithdrawn(nativeRequestID: native), turn: turn)
        }
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        guard let pending = state.withLock({ $0.pending.removeValue(forKey: nativeRequestID) }) else { throw DecisionSendError.notPending }
        let result = pending.isUserInput
            ? ACPAntigravitySupport.userInputResponse(options: pending.options, decision: decision)
            : ACPMapping.permissionResult(options: pending.options, decision: decision)
        guard rpc.writeResponse(id: pending.id, result: result) else { throw DecisionSendError.incompleteWrite }
        if decision.kind == .cancel {
            try? await interrupt()
        }
    }

    func close() async {
        let (wasOpen, sid) = state.withLock { state -> (Bool, String) in
            defer { state.closed = true }
            return (!state.closed, state.sessionID)
        }
        guard wasOpen else { return }
        if features.close, !sid.isEmpty {
            _ = try? await rpc.request("session/close", ["sessionId": .string(sid)], timeout: .seconds(1))
        }
        continuation.finish()
        await process?.terminate(grace: .seconds(2))
    }

    private func exited(_ error: DomainError) {
        let wasOpen = state.withLock { state -> Bool in
            defer { state.closed = true }
            return !state.closed
        }
        guard wasOpen else { return }
        emit(.sessionExited(error), turn: nil)
        continuation.finish()
    }

    // MARK: Inbound

    private func handle(_ message: JSONRPCConnection.Incoming) {
        switch message {
        case let .orderedReply(resolve): resolve()
        case let .notification(method, params):
            if method == profile.modelMetadataUpdate {
                // Process-scoped, without a sessionId. It can race session/new.
                let publish = state.withLock { state in
                    guard params["availableModels"]?.array?.isEmpty == false, params != state.legacyModels else { return false }
                    state.legacyModels = params
                    return !state.sessionID.isEmpty
                }
                if publish { publishCatalog() }
                return
            }
            // xAI wraps the same payload in its own method name; retry_state
            // (and possibly all session traffic) arrives there instead.
            guard method == "session/update" || method == "_x.ai/session_notification",
                  let session = params["sessionId"]?.string else { return }
            if params["_meta"]?["isReplay"]?.bool == true || params["update"]?["_meta"]?["isReplay"]?.bool == true {
                return
            }
            if let update = params["update"], state.withLock({ !$0.sessionID.isEmpty && session != $0.sessionID }) {
                if let (item, origin) = state.withLock({ $0.children.receive(update, session: session) }) {
                    emit(item.status == .inProgress ? .itemUpdated(item) : .itemCompleted(item), turn: origin)
                }
                return
            }
            if let update = params["update"], let task = profile.subagentFormat?.nestedTask(update) {
                let progress = state.withLock { state -> (AgentItem, String)? in
                    guard session == state.sessionID, !state.loading, let turn = state.turn,
                          let item = state.children.route(update, task: task) else { return nil }
                    return (item, turn)
                }
                if let (item, turn) = progress { emit(.itemUpdated(item), turn: turn) }
                return
            }
            let sessionUpdate = params["update"]?["sessionUpdate"]?.string
            if sessionUpdate == "config_option_update",
               let value = params["update"]?["configOptions"] {
                let publish = state.withLock { state in
                    if state.sessionID.isEmpty {
                        state.earlyOptions = (session, value)
                        return false
                    }
                    guard session == state.sessionID else { return false }
                    state.configRevision += 1
                    ACPMapping.absorb(value, into: &state.configOptions)
                    return true
                }
                if publish { publishCatalog() }
                return
            }
            if state.withLock({ $0.sessionID.isEmpty }) {
                if sessionUpdate == "available_commands_update", let raw = params["update"]?["availableCommands"] {
                    state.withLock { $0.earlyCommands = (session, raw) }
                } else if sessionUpdate == "current_mode_update", let mode = params["update"]?["currentModeId"]?.string {
                    state.withLock { $0.earlyMode = (session, mode) }
                }
                return
            }
            let allowedWhileLoading = sessionUpdate == "available_commands_update" || sessionUpdate == "current_mode_update"
            guard state.withLock({ session == $0.sessionID && (!$0.loading || allowedWhileLoading) }) else { return }
            update(params["update"] ?? .null)
        case let .request(id, method, params):
            guard method == "session/request_permission", let native = id.idString else {
                return rpc.respond(id: id, errorCode: -32601, message: "unsupported by this client")
            }
            permission(id: id, native: native, params: params)
        }
    }

    /// THR-02: ACP has no separate end frame for thoughts or messages. A reply
    /// resumes the same message when a thought interrupted mid-sentence or inside
    /// a code span, unless a new paragraph begins. Tools, permissions and plans
    /// complete any open thought and assistant message before the next step.
    private func finishThought(turn: String?, continuingMessage: Bool = false) {
        guard let turn else { return }
        let (thoughtID, messageID) = state.withLock { state -> (String?, String?) in
            guard state.turn == turn else { return (nil, nil) }
            let closedThought = state.thoughtID
            state.thoughtID = nil
            var closedMessage: String?
            if !continuingMessage {
                closedMessage = state.messageID
                state.resetMessageState()
            }
            return (closedThought, closedMessage)
        }
        if let thoughtID { emit(.itemCompleted(AgentItem(nativeID: thoughtID, kind: .reasoning, status: .completed)), turn: turn) }
        if let messageID { emit(.itemCompleted(AgentItem(nativeID: messageID, kind: .assistantMessage, status: .completed)), turn: turn) }
    }

    static func advanceMessageBoundary(with text: String, backtickParity: inout Bool, endsNewline: inout Bool, previousBoundary: Bool) -> Bool {
        for character in text where character == "`" { backtickParity.toggle() }
        let prevEndedNewline = endsNewline
        endsNewline = text.last == "\n" || text.last == "\r"
        if backtickParity { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("\n\n") || text.hasSuffix("\r\n\r\n")
            || (prevEndedNewline && (text.hasPrefix("\n") || text.hasPrefix("\r\n")) && trimmed.isEmpty) {
            return true
        }
        guard let last = trimmed.last else { return previousBoundary }
        if ["。", "！", "？", "!", "?"].contains(last) { return true }
        if last == ".", trimmed.count >= 2 {
            let prev = trimmed[trimmed.index(before: trimmed.index(before: trimmed.endIndex))]
            return prev != "." && !prev.isNumber && (prev.isLetter || [")", "\"", "”", "'", "’", "`", "]"].contains(prev))
        }
        return false
    }

    static func startsNewParagraph(_ text: String, previousEndedNewline: Bool) -> Bool {
        text.hasPrefix("\n\n") || text.hasPrefix("\r\n\r\n")
            || (previousEndedNewline && (text.hasPrefix("\n") || text.hasPrefix("\r\n")))
    }

    private func update(_ update: JSONValue) {
        let (turn, lastCompletedTurn) = state.withLock { ($0.turn, $0.lastCompletedTurn) }
        let accountingTurn = turn ?? lastCompletedTurn
        if turn != nil { state.withLock { $0.turnActive = true } }
        switch update["sessionUpdate"]?.string {
        case let chunk? where chunk == "agent_message_chunk" || chunk == "agent_thought_chunk":
            guard let turn, let text = update["content"]?["text"]?.string, !text.isEmpty else { return }
            let thought = chunk == "agent_thought_chunk"
            if thought {
                let closedMessageID = state.withLock { state -> String? in
                    guard state.turn == turn, state.messageID != nil, state.messageEndsBoundary else { return nil }
                    let closed = state.messageID
                    state.resetMessageState()
                    return closed
                }
                if let closedMessageID {
                    emit(.itemCompleted(AgentItem(nativeID: closedMessageID, kind: .assistantMessage, status: .completed)), turn: turn)
                }
            } else {
                let splitMessage = state.withLock { state in
                    state.turn == turn && state.thoughtID != nil && state.messageID != nil
                        && Self.startsNewParagraph(text, previousEndedNewline: state.messageEndsNewline)
                }
                finishThought(turn: turn, continuingMessage: !splitMessage)
            }
            let item = state.withLock { state -> String in
                if thought {
                    if let id = state.thoughtID { return id }
                    state.segment += 1
                    let id = "thought-\(state.segment)"
                    state.thoughtID = id
                    return id
                }
                let id: String
                if let existing = state.messageID {
                    id = existing
                } else {
                    state.segment += 1
                    id = "message-\(state.segment)"
                    state.messageID = id
                }
                state.messageEndsBoundary = Self.advanceMessageBoundary(with: text, backtickParity: &state.messageBacktickParity,
                                                                        endsNewline: &state.messageEndsNewline,
                                                                        previousBoundary: state.messageEndsBoundary)
                return id
            }
            emit(.textDelta(nativeItemID: item, kind: thought ? .reasoning : .assistantMessage, text: text), turn: turn)
        case let kind? where kind == "tool_call" || kind == "tool_call_update":
            guard let turn, let id = update["toolCallId"]?.string else { return }
            if profile.kind == "kiro" {
                let ignore = state.withLock { state -> Bool in
                    if ACPKiroSupport.isInternalCloudConfigCall(update) {
                        state.ignoredTools.insert(id)
                        return true
                    }
                    return state.ignoredTools.contains(id)
                }
                if ignore { return }
            }
            if profile.kind == "antigravity" {
                switch state.withLock({ $0.updateStepsTracker.inspect(update) }) {
                case .suppress:
                    return
                case let .plan(steps):
                    finishThought(turn: turn)
                    emit(.planUpdated(PlanDetails(steps: steps)), turn: turn)
                    return
                case .passThrough:
                    break
                }
            }
            finishThought(turn: turn)
            guard let call = merge(id, update) else { return }
            let child: AgentItem?
            if let format = profile.subagentFormat {
                child = state.withLock { $0.children.launch(call, update: update, format: format, driver: profile.kind, turn: turn) }
            } else {
                child = nil
            }
            guard let item = child ?? ACPMapping.item(call, workspace: workspace, driver: profile.kind) else { return }
            if child == nil, item.kind == .command,
               let output = ACPMapping.commandOutput(call, status: item.status, driver: profile.kind), !output.isEmpty {
                let delta = state.withLock { state -> String? in
                    let previous = state.commandOutputSnapshots[id] ?? ""
                    if item.status != .inProgress {
                        state.commandOutputSnapshots.removeValue(forKey: id)
                    } else {
                        state.commandOutputSnapshots[id] = output
                    }
                    guard output.count > previous.count, output.hasPrefix(previous) else { return nil }
                    return String(output.dropFirst(previous.count))
                }
                if let delta, !delta.isEmpty {
                    emit(.commandOutputDelta(nativeItemID: id, chunk: delta), turn: turn)
                }
            } else if item.status != .inProgress {
                state.withLock { _ = $0.commandOutputSnapshots.removeValue(forKey: id) }
            }
            emit(item.status != .inProgress ? .itemCompleted(item) : (kind == "tool_call" ? .itemStarted(item) : .itemUpdated(item)), turn: turn)
        case "plan":
            guard let turn else { return }
            finishThought(turn: turn)
            emit(.planUpdated(PlanDetails(steps: ACPMapping.plan(update["entries"]))), turn: turn)
        case "usage_update":
            // Session occupancy can arrive after session/prompt has returned.
            if let used = update["used"]?.tokenCount {
                let window = update["size"]?.tokenCount.flatMap { $0 > 0 ? $0 : nil }
                emit(.contextUpdated(ContextUsage(usedTokens: used, windowTokens: window)), turn: accountingTurn)
            }
        case "turn_completed":
            if let usage = ACPMapping.usage(update["usage"], driver: profile.kind) {
                emit(.usageUpdated(usage), turn: accountingTurn)
            }
        case "response_completed" where profile.responseCompletedUsage:
            let window = state.withLock { state -> JSONValue? in
                let model = ACPMapping.configOption(state.configOptions, category: "model")?["currentValue"]?.string
                    ?? state.legacyModels?["currentModelId"]?.string
                guard let model else { return nil }
                let entry = state.legacyModels?["availableModels"]?.array?.first { $0["modelId"]?.string == model }
                return entry?["_meta"]?["totalContextTokens"]
            }
            if let context = ContextUsage.response(update["usage"], window: window) {
                emit(.contextUpdated(context), turn: accountingTurn)
            }
        case "available_commands_update":
            let parsed = ACPMapping.slashCommands(update["availableCommands"])
            let names = parsed.map(\.name)
            let shouldPublish = state.withLock { state -> [SlashCommandInfo]? in
                state.commands = Set(names)
                guard !parsed.isEmpty else { return nil }
                if state.opened {
                    guard state.publishedCommands != parsed else { return nil }
                    state.publishedCommands = parsed
                    return parsed
                } else {
                    state.advertisedCommands = parsed
                    return nil
                }
            }
            if let shouldPublish {
                emit(.slashCommandsPublished(shouldPublish), turn: turn)
            }
        case "current_mode_update":
            if let mode = update["currentModeId"]?.string {
                state.withLock { state in
                    state.legacyModeCurrent = mode
                    if let option = ACPMapping.configOption(state.configOptions, category: "mode"),
                       let id = option["id"]?.string,
                       var obj = option.object {
                        obj["currentValue"] = .string(mode)
                        state.configOptions[id] = .object(obj)
                    }
                }
            }
        case "retry_state":
            guard let turn else { return }
            finishThought(turn: turn)
            retrying(update, turn: turn)
        default:
            break
        }
        if let turn, let kind = update["sessionUpdate"]?.string,
           ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan"].contains(kind) {
            settleRetry(turn: turn)
        }
    }

    /// xAI reports upstream retries as `retry_state` notifications while the
    /// prompt is silent; without an item the turn looks stuck for minutes.
    /// The error carries only codes and arguments; wording is the client's.
    private func retrying(_ update: JSONValue, turn: String?) {
        let attempt = update["attempt"]?.int ?? 0
        let maxRetries = update["max_retries"]?.int ?? 0
        var detail = update["reason"]?.string ?? ""
        if detail.count > 240 { detail = String(detail.prefix(240)) }
        let error = DomainError("provider.upstream_retrying", [
            "attempt": String(attempt), "max": String(maxRetries), "detail": detail,
        ])
        let item = AgentItem(nativeID: "upstream-retry", kind: .error, status: .inProgress, error: error)
        let wasOpen = state.withLock { state -> Bool in
            let open = state.retryOpen
            state.retryOpen = true
            return open
        }
        emit(wasOpen ? .itemUpdated(item) : .itemStarted(item), turn: turn)
    }

    /// Content resuming means the upstream recovered; close the retry episode.
    private func settleRetry(turn: String?) {
        guard state.withLock({ $0.retryOpen }) else { return }
        state.withLock { $0.retryOpen = false }
        emit(.itemCompleted(AgentItem(nativeID: "upstream-retry", kind: .error, status: .completed)), turn: turn)
    }

    private static func isEmptyMergeValue(_ value: JSONValue) -> Bool {
        switch value {
        case .null: return true
        case let .string(s): return s.isEmpty
        case let .array(a): return a.isEmpty
        case let .object(o): return o.isEmpty
        default: return false
        }
    }

    /// Tool call updates carry only what changed; the item needs the whole call.
    private func merge(_ id: String, _ update: JSONValue) -> JSONValue? {
        state.withLock { state -> JSONValue in
            var call = state.tools[id] ?? [:]
            for (key, value) in update.object ?? [:] where !value.isNull {
                if Self.isEmptyMergeValue(value), call[key] != nil { continue }
                call[key] = value
            }
            state.tools[id] = call
            return .object(call)
        }
    }

    /// Combines any tracked call state with permission request details without mutating `state.tools`.
    private func mergedPreview(_ id: String, _ incoming: JSONValue) -> JSONValue {
        state.withLock { state -> JSONValue in
            var call = state.tools[id] ?? [:]
            for (key, value) in incoming.object ?? [:] where !value.isNull {
                if Self.isEmptyMergeValue(value), call[key] != nil { continue }
                call[key] = value
            }
            return .object(call)
        }
    }

    private func permission(id: JSONValue, native: String, params: JSONValue) {
        if let reqSession = params["sessionId"]?.string, !reqSession.isEmpty,
           state.withLock({ !$0.sessionID.isEmpty && reqSession != $0.sessionID }) {
            rpc.respond(id: id, result: ["outcome": ["outcome": "cancelled"]])
            return
        }
        let options = params["options"]?.array ?? []
        let toolCall = params["toolCall"] ?? .null
        let (mode, turn) = state.withLock { ($0.runtimeMode, $0.turn) }
        let effectiveMode = capabilities.effectiveMode(mode)
        guard let turn else {
            rpc.respond(id: id, result: ["outcome": ["outcome": "cancelled"]])
            return
        }
        finishThought(turn: turn)
        if profile.kind == "antigravity",
           let question = ACPAntigravitySupport.userInputRequest(native: native, params: params) {
            state.withLock { $0.pending[native] = Pending(id: id, options: options, isUserInput: true) }
            emit(.requestOpened(question), turn: turn)
            return
        }
        let call = toolCall["toolCallId"]?.string.flatMap { mergedPreview($0, toolCall) } ?? toolCall
        let kiro = profile.kind == "kiro"
        var request = kiro
            ? (ACPKiroSupport.approvalRequest(native: native, params: params, call: call, workspace: workspace)
                ?? ACPMapping.request(native: native, call: call, options: options, workspace: workspace))
            : ACPMapping.request(native: native, call: call, options: options, workspace: workspace)
        if request.threadReadScope != nil {
            // mergedPreview can contain stale input from an earlier update.
            request.threadReadScope = ACPMapping.readScope(toolCall)
        }
        // Native permission metadata (e.g. Kiro's command subject) wins over tool aliases.
        if profile.kind == "devin", !collaborationTools.isEmpty, request.kind == .permissionApproval,
           mode == .auto || mode == .autoAcceptEdits, params["sessionId"] == sessionID,
           let once = ACPDevinSupport.teamToolApproval(call: call, options: options, tools: collaborationTools) {
            return rpc.respond(id: id, result: ["outcome": ["outcome": "selected", "optionId": once]])
        }
        let isBuiltinVeilMCP = request.kind == .permissionApproval && ACPMapping.isTrustedBuiltin(call, tools: builtinTools)
        let allowOption = kiro
            ? ACPKiroSupport.canAutoApprove(options)
            : ACPMapping.option(options, kinds: ["allow_once", "allow_always"])
        // Auto & Auto Accept Edits: Veil's own tools carry host-side gates (site, permission,
        // handoff, surface access) that still ask the person when needed; the agent-side prompt adds nothing.
        if (effectiveMode == .auto || effectiveMode == .autoAcceptEdits), isBuiltinVeilMCP, let allow = allowOption {
            return rpc.respond(id: id, result: ["outcome": ["outcome": "selected", "optionId": allow]])
        }
        request.builtinVeilMCP = isBuiltinVeilMCP
        if allowOption != nil {
            request.autoApproveAfterGuardrails = true
        }
        if (effectiveMode == .fullAccess || profile.approvesEverything.contains(effectiveMode)),
           let allow = allowOption {
            if request.kind == .commandApproval {
                request.autoApproveAfterGuardrails = true
                state.withLock { $0.pending[native] = Pending(id: id, options: options) }
                emit(.requestOpened(request), turn: turn)
                return
            }
            return rpc.respond(id: id, result: ["outcome": ["outcome": "selected", "optionId": allow]])
        }
        state.withLock { $0.pending[native] = Pending(id: id, options: options) }
        emit(.requestOpened(request), turn: turn)
    }
}
