import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Live OpenCode session backed by `opencode serve` HTTP + SSE.
final class OpenCodeSession: ProviderSession, @unchecked Sendable {
    enum Ownership: Sendable { case owned, other, unknown }

    struct PendingRequest: Sendable {
        let nativeID: String
        let sessionID: String
        let kind: RequestKind
        let isQuestion: Bool
        let questionIDs: [String]
    }

    struct ActiveTurn: Sendable {
        let nativeTurnID: String
        let modelSlug: String
        let isCompaction: Bool
        var turnStartedEmitted = false
        var promptMessageIDs: Set<String>
        var assistantOwnership: [String: Ownership] = [:]
        var unresolvedSteps: [String: [String: JSONValue]] = [:]
        var seenStepPartIDs: Set<String> = []
        var messageRoles: [String: String] = [:]
        var parts: [String: JSONValue] = [:]
        var partIDsByMessage: [String: [String]] = [:]
        var openPartIDs: Set<String> = []
        var completedItemIDs: Set<String> = []
        var toolNamesByCallID: [String: String] = [:]
        var commandOutputLengths: [String: Int] = [:]
        var usage = Usage()
        var lastStepFinish: JSONValue?
        var interrupted = false
        var retryOpen = false
        var contextOverflowError: JSONValue?
        var admissionAccepted = false
        var admissionMessageObserved = false
        var idleDuringAdmission = false
        var admissionPending = true
    }

    struct State: Sendable {
        var nativeSessionID: String?
        var lastAppliedMode: RuntimeMode
        var currentModelSlug: String?
        var currentVariant: String?
        var contextWindows: [String: UInt64] = [:]
        var modelVariants: [String: Set<String>] = [:]
        var knownCommands: Set<String> = []
        var defaultModelID: String?
        var activeTurn: ActiveTurn?
        var pendingRequests: [String: PendingRequest] = [:]
        var settledRequestIDs: Set<String> = []
        var childSessionToCallID: [String: String] = [:]
        var childSessionOwners: Set<String> = []
        var children: [String: NativeChild] = [:]
        var commandTasks: [String: Task<Void, Never>] = [:]
        var commandReceipts: [String: CheckedContinuation<Void, Never>] = [:]
        var commandWaiting: Set<String> = []
        var commandFailures: [String: DomainError] = [:]
        var closed = false
    }

    let client: OpenCodeClient
    private let server: OpenCodeServerProcess?
    let workspace: String
    let instanceID: InstanceID
    let systemInstructions: String?
    let request: SessionRequest
    let capabilities: Capabilities
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let exitReporter: ProcessExitReporter?
    private let trace: ProtocolTrace?
    let state: OSAllocatedUnfairLock<State>
    private var sseTask: Task<Void, Never>?
    private var exitTask: Task<Void, Never>?

    init(
        client: OpenCodeClient,
        server: OpenCodeServerProcess?,
        workspace: String,
        request: SessionRequest,
        capabilities: Capabilities = OpenCodeDriver.capabilities,
        trace: ProtocolTrace? = nil
    ) {
        self.client = client
        self.server = server
        self.workspace = workspace
        self.instanceID = request.instanceID
        self.systemInstructions = request.systemInstructions
        self.request = request
        self.capabilities = capabilities
        self.trace = trace
        self.exitReporter = nil
        self.state = OSAllocatedUnfairLock(initialState: State(lastAppliedMode: request.runtimeMode))
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
    }

    deinit {
        sseTask?.cancel()
        exitTask?.cancel()
    }

    func emit(_ event: AgentEvent, turn: String? = nil) {
        continuation.yield(SessionEvent(event, nativeTurnID: turn))
    }

    func initialize() async throws {
        // 1. Register built-in Veil MCP and user-enabled external MCP servers.
        for serverConfig in request.allMCPServers {
            let payload = OpenCodeMapping.mcpServerPayload(serverConfig)
            do {
                _ = try await client.json(method: "POST", path: "/mcp", body: payload, timeout: 15)
            } catch {
                if serverConfig.name == McpEndpoint.serverName {
                    throw ProviderFailure(VPErrorCode.mcpConnection, ["driver": "opencode", "server": serverConfig.name])
                }
            }
        }

        // 2. Fetch catalog and slash commands before creating/resuming the session.
        do {
            let providerJSON = try await client.json(method: "GET", path: "/provider", timeout: 20)
            let mapped = OpenCodeMapping.models(from: providerJSON, configuredDefault: request.defaultModelID)
            var variantMap: [String: Set<String>] = [:]
            for model in mapped.models {
                variantMap[model.id] = Set(model.efforts)
            }
            let firstDefault = mapped.models.first(where: \.isDefault)?.id ?? mapped.models.first?.id
            let resolvedVariants = variantMap
            state.withLock {
                $0.contextWindows = mapped.contextWindows
                $0.modelVariants = resolvedVariants
                $0.defaultModelID = firstDefault
            }
            if !mapped.models.isEmpty {
                emit(.modelsPublished(mapped.models))
            }
        } catch {
            // Catalog failure should not block resuming an existing session if the server is healthy.
        }

        if let commandJSON = try? await client.json(method: "GET", path: "/command", timeout: 10) {
            let commands = OpenCodeMapping.slashCommands(from: commandJSON)
            state.withLock {
                $0.knownCommands = Set(commands.map(\.name))
            }
            if !commands.isEmpty {
                emit(.slashCommandsPublished(commands))
            }
        }

        // 3. Connect SSE before creating/resuming so no initial events are missed.
        try await startEventStream()
        if let server {
            exitTask = Task.detached { [weak self] in
                let code = await server.waitForExit()
                guard let self else { return }
                self.handleTransportExit(reason: code.map { "exit_\($0)" } ?? "exited")
            }
        }

        // 4. Create or resume the OpenCode session with declarative permission rules.
        let rules = JSONValue.array(OpenCodeMapping.permissionRules(for: request.runtimeMode))
        let sessionID: String
        if let resumeID = request.resumeNativeSessionID, !resumeID.isEmpty {
            do {
                _ = try await client.json(method: "GET", path: "/session/\(resumeID)", timeout: 15)
            } catch let error as OpenCodeHTTPError where error.isNotFound {
                throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "opencode"])
            } catch {
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "session.get"])
            }
            _ = try? await client.json(
                method: "PATCH",
                path: "/session/\(resumeID)",
                body: ["permission": rules],
                timeout: 15
            )
            sessionID = resumeID
        } else {
            let created: JSONValue
            do {
                created = try await client.json(
                    method: "POST",
                    path: "/session",
                    body: ["permission": rules],
                    timeout: 20
                )
            } catch {
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "session.create"])
            }
            guard let id = created["id"]?.string, !id.isEmpty else {
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "session.create"])
            }
            sessionID = id
        }

        state.withLock {
            $0.nativeSessionID = sessionID
            $0.lastAppliedMode = request.runtimeMode
        }
        emit(.sessionReady(nativeSessionID: sessionID))
    }

    private func startEventStream() async throws {
        let taskHolder = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let settled = OSAllocatedUnfairLock(initialState: false)
        let contHolder = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (connected: CheckedContinuation<Void, Error>) in
                let cancelledAlready = contHolder.withLock { slot -> Bool in
                    if Task.isCancelled { return true }
                    slot = connected
                    return false
                }
                guard !cancelledAlready else {
                    let first = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if first { connected.resume(throwing: CancellationError()) }
                    return
                }
                let stream = client.subscribeEvents {
                    let first = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if first {
                        let cont = contHolder.withLock { c -> CheckedContinuation<Void, Error>? in defer { c = nil }; return c }
                        cont?.resume()
                    }
                }
                let task = Task.detached { [weak self] in
                    do {
                        for try await frame in stream {
                            self?.handleEvent(frame)
                        }
                        let first = settled.withLock { done -> Bool in
                            guard !done else { return false }
                            done = true
                            return true
                        }
                        if first {
                            let cont = contHolder.withLock { c -> CheckedContinuation<Void, Error>? in defer { c = nil }; return c }
                            cont?.resume(throwing: ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "event.subscribe"]))
                        } else {
                            self?.handleTransportExit(reason: "sse_closed")
                        }
                    } catch {
                        let first = settled.withLock { done -> Bool in
                            guard !done else { return false }
                            done = true
                            return true
                        }
                        if first {
                            let cont = contHolder.withLock { c -> CheckedContinuation<Void, Error>? in defer { c = nil }; return c }
                            cont?.resume(throwing: error)
                        } else if !Task.isCancelled {
                            self?.handleTransportExit(reason: "sse_error")
                        }
                    }
                }
                self.sseTask = task
                taskHolder.withLock { $0 = task }
            }
        } onCancel: {
            taskHolder.withLock { $0 }?.cancel()
            let first = settled.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if first {
                let cont = contHolder.withLock { c -> CheckedContinuation<Void, Error>? in defer { c = nil }; return c }
                cont?.resume(throwing: CancellationError())
            }
        }
    }

    private func handleTransportExit(reason: String) {
        let shouldEmit = state.withLock { state -> (Bool, ActiveTurn?, [String]) in
            guard !state.closed else { return (false, nil, []) }
            state.closed = true
            let turn = state.activeTurn
            state.activeTurn = nil
            let requestIDs = Array(state.pendingRequests.keys)
            state.pendingRequests.removeAll()
            let receipts = state.commandReceipts
            state.commandReceipts.removeAll()
            for (_, cont) in receipts { cont.resume() }
            for (_, task) in state.commandTasks { task.cancel() }
            state.commandTasks.removeAll()
            return (true, turn, requestIDs)
        }
        guard shouldEmit.0 else { return }
        if let turn = shouldEmit.1 {
            for reqID in shouldEmit.2 {
                emit(.requestWithdrawn(nativeRequestID: reqID), turn: turn.nativeTurnID)
            }
            if !turn.turnStartedEmitted {
                emit(.turnStarted(nativeTurnID: turn.nativeTurnID), turn: turn.nativeTurnID)
            }
            emit(.turnCompleted(.failed(DomainError(VPErrorCode.providerProcessExited, ["driver": "opencode", "reason": reason]))),
                 turn: turn.nativeTurnID)
        }
        emit(.sessionExited(DomainError(VPErrorCode.providerProcessExited, ["driver": "opencode", "reason": reason])))
        continuation.finish()
    }

    // MARK: - Turn Lifecycle

    func startTurn(_ turn: TurnStart) async throws {
        let (closed, sessionID, hasActive, lastMode, defaultModel, knownCommands) = state.withLock {
            ($0.closed, $0.nativeSessionID, $0.activeTurn != nil, $0.lastAppliedMode, $0.defaultModelID, $0.knownCommands)
        }
        guard !closed, let sessionID else {
            throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "opencode"])
        }
        guard !hasActive else {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "opencode", "step": "previous_turn_active"])
        }

        let targetSlug = turn.selection.model.flatMap { $0.isEmpty ? nil : $0 }
            ?? request.selection.model.flatMap { $0.isEmpty ? nil : $0 }
            ?? request.defaultModelID
            ?? defaultModel
        guard let targetSlug, let parsedModel = OpenCodeMapping.parseModelSlug(targetSlug) else {
            throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "opencode", "model": targetSlug ?? ""])
        }

        if lastMode != turn.runtimeMode {
            try await setRuntimeMode(turn.runtimeMode)
        }

        let (text, parts) = OpenCodeMapping.promptPayloadParts(from: turn.input)
        guard !parts.isEmpty else {
            throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "message"])
        }

        let requestedVariant = turn.selection.options[VPSelectionOption.effort].flatMap { $0.isEmpty ? nil : $0 }
        let resolvedVariant = resolveVariant(requestedVariant, for: targetSlug)
        let messageID = OpenCodeMapping.makeMessageID()

        state.withLock {
            $0.currentModelSlug = targetSlug
            $0.currentVariant = resolvedVariant
            $0.activeTurn = ActiveTurn(
                nativeTurnID: messageID,
                modelSlug: targetSlug,
                isCompaction: false,
                promptMessageIDs: [messageID]
            )
        }

        // Native slash commands (`/<cmd> [args]`) use `/session/{id}/command` which responds when generation ends.
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = trimmedText.firstMatch(of: /^\/(\S+)(?:\s+([\s\S]*))?$/),
           knownCommands.contains(String(match.1)) {
            let cmdName = String(match.1)
            let cmdArgs = match.2.map(String.init) ?? ""
            let fileParts = parts.filter { $0["type"]?.string == "file" }
            var body: [String: JSONValue] = [
                "messageID": .string(messageID),
                "command": .string(cmdName),
                "arguments": .string(cmdArgs),
                "model": .string(targetSlug),
                "parts": .array(fileParts),
            ]
            if let resolvedVariant { body["variant"] = .string(resolvedVariant) }
            try await submitCommandTurn(sessionID: sessionID, messageID: messageID, body: .object(body))
            return
        }

        var body: [String: JSONValue] = [
            "messageID": .string(messageID),
            "model": ["providerID": .string(parsedModel.providerID), "modelID": .string(parsedModel.modelID)],
            "parts": .array(parts),
        ]
        if let resolvedVariant { body["variant"] = .string(resolvedVariant) }
        if let systemInstructions, !systemInstructions.isEmpty { body["system"] = .string(systemInstructions) }

        do {
            _ = try await client.json(method: "POST", path: "/session/\(sessionID)/prompt_async", body: .object(body), timeout: 30)
            ensureTurnStarted(nativeTurnID: messageID)
            await completePromptAdmission(sessionID: sessionID, nativeTurnID: messageID)
        } catch let error as OpenCodeHTTPError {
            let alreadyStarted = state.withLock { state -> Bool in
                guard state.activeTurn?.nativeTurnID == messageID else { return false }
                let started = state.activeTurn?.turnStartedEmitted ?? false
                if !started { state.activeTurn = nil }
                return started
            }
            let failure = mapHTTPFailure(error, model: targetSlug)
            if alreadyStarted {
                finalizeTurn(expectedID: messageID, outcome: .failed(failure))
            } else {
                throw ProviderFailure(failure)
            }
        } catch {
            let alreadyStarted = state.withLock { state -> Bool in
                guard state.activeTurn?.nativeTurnID == messageID else { return false }
                let started = state.activeTurn?.turnStartedEmitted ?? false
                if !started { state.activeTurn = nil }
                return started
            }
            let failure = DomainError(VPErrorCode.turnStartFailed, ["driver": "opencode", "step": "prompt_async"])
            if alreadyStarted {
                finalizeTurn(expectedID: messageID, outcome: .failed(failure))
            } else {
                throw ProviderFailure(failure)
            }
        }
    }

    private func submitCommandTurn(sessionID: String, messageID: String, body: JSONValue) async throws {
        let client = self.client
        state.withLock { _ = $0.commandWaiting.insert(messageID) }
        let receiptTask = Task.detached { [weak self] in
            do {
                _ = try await client.json(method: "POST", path: "/session/\(sessionID)/command", body: body, timeout: 600)
                self?.ensureTurnStarted(nativeTurnID: messageID)
                self?.state.withLock { state in
                    if let cont = state.commandReceipts.removeValue(forKey: messageID) {
                        cont.resume()
                    }
                    state.commandTasks[messageID] = nil
                }
            } catch {
                guard let self else { return }
                let failure: DomainError = if let http = error as? OpenCodeHTTPError {
                    self.mapHTTPFailure(http, model: self.state.withLock({ $0.activeTurn?.modelSlug ?? $0.currentModelSlug }) ?? "")
                } else {
                    DomainError(VPErrorCode.turnStartFailed, ["driver": "opencode", "step": "command"])
                }
                let shouldFinalizeNow = self.state.withLock { state -> Bool in
                    let cont = state.commandReceipts.removeValue(forKey: messageID)
                    state.commandTasks[messageID] = nil
                    if state.commandWaiting.contains(messageID) {
                        state.commandFailures[messageID] = failure
                        cont?.resume()
                        return false
                    }
                    cont?.resume()
                    return true
                }
                if shouldFinalizeNow {
                    self.finalizeTurn(expectedID: messageID, outcome: .failed(failure))
                }
            }
        }
        state.withLock { $0.commandTasks[messageID] = receiptTask }

        // Wait up to 10s for message.updated admission receipt or command completion.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let needsRegister = state.withLock { state -> Bool in
                guard state.commandTasks[messageID] != nil, state.commandFailures[messageID] == nil else { return false }
                state.commandReceipts[messageID] = cont
                return true
            }
            if !needsRegister {
                cont.resume()
                return
            }
            Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                let expired = self.state.withLock { $0.commandReceipts.removeValue(forKey: messageID) }
                expired?.resume()
            }
        }

        enum PostWaitAction {
            case proceed
            case throwFailure(DomainError)
            case finalize(DomainError)
        }
        let action = state.withLock { state -> PostWaitAction in
            state.commandWaiting.remove(messageID)
            guard let failure = state.commandFailures.removeValue(forKey: messageID) else {
                return .proceed
            }
            let started = state.activeTurn?.nativeTurnID == messageID && (state.activeTurn?.turnStartedEmitted ?? false)
            if !started {
                if state.activeTurn?.nativeTurnID == messageID { state.activeTurn = nil }
                return .throwFailure(failure)
            }
            return .finalize(failure)
        }
        switch action {
        case let .throwFailure(failure):
            throw ProviderFailure(failure)
        case let .finalize(failure):
            finalizeTurn(expectedID: messageID, outcome: .failed(failure))
            return
        case .proceed:
            break
        }
        ensureTurnStarted(nativeTurnID: messageID)
        await completePromptAdmission(sessionID: sessionID, nativeTurnID: messageID)
    }

    func steer(_ input: TurnInput) async throws {
        let (closed, sessionID, active, currentSlug, currentVariant) = state.withLock {
            ($0.closed, $0.nativeSessionID, $0.activeTurn, $0.currentModelSlug, $0.currentVariant)
        }
        guard !closed, let sessionID, let active, !active.interrupted else {
            throw ProviderFailure(VPErrorCode.turnSteerUnsupported, ["driver": "opencode"])
        }
        let targetSlug = currentSlug ?? active.modelSlug
        guard let parsedModel = OpenCodeMapping.parseModelSlug(targetSlug) else {
            throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "opencode", "model": targetSlug])
        }
        let (_, parts) = OpenCodeMapping.promptPayloadParts(from: [input])
        guard !parts.isEmpty else {
            throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "message"])
        }
        let messageID = OpenCodeMapping.makeMessageID()
        state.withLock {
            if $0.activeTurn?.nativeTurnID == active.nativeTurnID {
                $0.activeTurn?.promptMessageIDs.insert(messageID)
            }
        }
        var body: [String: JSONValue] = [
            "messageID": .string(messageID),
            "model": ["providerID": .string(parsedModel.providerID), "modelID": .string(parsedModel.modelID)],
            "parts": .array(parts),
        ]
        if let currentVariant { body["variant"] = .string(currentVariant) }
        if let systemInstructions, !systemInstructions.isEmpty { body["system"] = .string(systemInstructions) }
        _ = try await client.json(method: "POST", path: "/session/\(sessionID)/prompt_async", body: .object(body), timeout: 30)
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws {
        let (closed, sessionID, lastMode) = state.withLock { ($0.closed, $0.nativeSessionID, $0.lastAppliedMode) }
        guard !closed, let sessionID else {
            throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "opencode"])
        }
        guard lastMode != mode else { return }
        do {
            _ = try await client.json(
                method: "PATCH",
                path: "/session/\(sessionID)",
                body: ["permission": .array(OpenCodeMapping.permissionRules(for: mode))],
                timeout: 15
            )
            state.withLock { $0.lastAppliedMode = mode }
        } catch {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "opencode", "step": "session.update"])
        }
    }

    func compact() async throws {
        let (closed, sessionID, hasActive, currentSlug, defaultModel) = state.withLock {
            ($0.closed, $0.nativeSessionID, $0.activeTurn != nil, $0.currentModelSlug, $0.defaultModelID)
        }
        guard !closed, let sessionID else {
            throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "opencode"])
        }
        guard !hasActive else {
            throw ProviderFailure(VPErrorCode.turnStartFailed, ["driver": "opencode", "step": "compact_busy"])
        }
        let targetSlug = currentSlug
            ?? request.selection.model.flatMap { $0.isEmpty ? nil : $0 }
            ?? request.defaultModelID
            ?? defaultModel
        guard let targetSlug, let parsedModel = OpenCodeMapping.parseModelSlug(targetSlug) else {
            throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "opencode", "model": targetSlug ?? ""])
        }
        let turnID = "opencode-compact-\(UUID().uuidString)"
        state.withLock {
            $0.activeTurn = ActiveTurn(
                nativeTurnID: turnID,
                modelSlug: targetSlug,
                isCompaction: true,
                turnStartedEmitted: true,
                promptMessageIDs: []
            )
        }
        emit(.turnStarted(nativeTurnID: turnID), turn: turnID)

        let body: JSONValue = [
            "providerID": .string(parsedModel.providerID),
            "modelID": .string(parsedModel.modelID),
            "auto": false,
        ]
        let task = Task.detached { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.client.json(method: "POST", path: "/session/\(sessionID)/summarize", body: body, timeout: 180)
                self.emit(.contextUpdated(nil), turn: turnID)
                let wasInterrupted = self.state.withLock { $0.activeTurn?.nativeTurnID == turnID && ($0.activeTurn?.interrupted ?? false) }
                self.finalizeTurn(expectedID: turnID, outcome: wasInterrupted ? .interrupted : .completed)
            } catch {
                let wasInterrupted = self.state.withLock { $0.activeTurn?.nativeTurnID == turnID && ($0.activeTurn?.interrupted ?? false) }
                let outcome: TurnOutcome = wasInterrupted ? .interrupted : .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": "opencode", "reason": "compact_failed"]))
                self.finalizeTurn(expectedID: turnID, outcome: outcome)
            }
            self.state.withLock { $0.commandTasks[turnID] = nil }
        }
        state.withLock { $0.commandTasks[turnID] = task }
    }

    func interrupt() async throws {
        let (sessionID, activeTurnID, tasks) = state.withLock { state -> (String?, String?, [Task<Void, Never>]) in
            state.activeTurn?.interrupted = true
            state.activeTurn?.admissionPending = false
            let tasks = Array(state.commandTasks.values)
            state.commandTasks.removeAll()
            for (_, cont) in state.commandReceipts { cont.resume() }
            state.commandReceipts.removeAll()
            return (state.nativeSessionID, state.activeTurn?.nativeTurnID, tasks)
        }
        for task in tasks { task.cancel() }
        guard let sessionID else { return }
        _ = try? await client.json(method: "POST", path: "/session/\(sessionID)/abort", timeout: 10)
        await abortDescendants(rootID: sessionID)
        if let activeTurnID {
            // If no idle event arrives promptly, interrupt still completes cleanly via SSE/abort.
            _ = activeTurnID
        }
    }

    private func abortDescendants(rootID: String) async {
        var visited: Set<String> = [rootID]
        var queue: [String] = [rootID]
        while let current = queue.first {
            queue.removeFirst()
            guard let children = (try? await client.json(method: "GET", path: "/session/\(current)/children", timeout: 5))?.array else {
                continue
            }
            for child in children {
                guard let childID = child["id"]?.string, visited.insert(childID).inserted else { continue }
                _ = try? await client.json(method: "POST", path: "/session/\(childID)/abort", timeout: 5)
                queue.append(childID)
            }
        }
    }

    func deliverDecision(requestID: RequestID, nativeRequestID: String, kind: RequestKind,
                         decision: RequestDecision) async throws -> DecisionDelivery {
        do {
            let reply = try await postDecision(nativeRequestID: nativeRequestID, decision: decision)
            switch reply {
            case .bool(true): return .confirmed
            case .bool(false): return .failed
            default: return .sent
            }
        } catch let error as OpenCodeHTTPError {
            guard let status = error.status, (400..<500).contains(status), status != 408 else { return .uncertain }
            return .failed
        } catch let failure as ProviderFailure where failure.error.code == VPErrorCode.requestNotFound {
            return .failed
        }
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        _ = try await postDecision(nativeRequestID: nativeRequestID, decision: decision)
    }

    private func postDecision(nativeRequestID: String, decision: RequestDecision) async throws -> JSONValue {
        let pending = state.withLock { state -> PendingRequest? in
            state.pendingRequests.removeValue(forKey: nativeRequestID)
        }
        guard let pending else {
            throw ProviderFailure(VPErrorCode.requestNotFound, ["request": nativeRequestID])
        }
        state.withLock { _ = $0.settledRequestIDs.insert(nativeRequestID) }

        if pending.isQuestion {
            if decision.kind == .decline || decision.kind == .declineForSession || decision.kind == .cancel {
                return try await client.json(method: "POST", path: "/question/\(nativeRequestID)/reject", timeout: 10)
            } else {
                let answers = OpenCodeMapping.questionAnswers(questionIDs: pending.questionIDs, decision: decision)
                let body: JSONValue = ["answers": .array(answers.map { .array($0.map(JSONValue.string)) })]
                return try await client.json(method: "POST", path: "/question/\(nativeRequestID)/reply", body: body, timeout: 10)
            }
        }

        let body = OpenCodeMapping.permissionReply(decision: decision)
        return try await client.json(method: "POST", path: "/permission/\(nativeRequestID)/reply", body: body, timeout: 10)
    }

    func rollback(turns: Int) async throws {
        guard turns > 0 else {
            throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "turns"])
        }
        let (closed, sessionID, hasActive, lastMode) = state.withLock {
            ($0.closed, $0.nativeSessionID, $0.activeTurn != nil, $0.lastAppliedMode)
        }
        guard !closed, let sessionID else {
            throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "opencode"])
        }
        guard !hasActive else {
            throw ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": "opencode"])
        }

        let sessionInfo = try await client.json(method: "GET", path: "/session/\(sessionID)", timeout: 15)
        let revertMarker = sessionInfo["revert"]?["messageID"]?.string
        let messagesResponse = try await client.json(method: "GET", path: "/session/\(sessionID)/message", timeout: 15)
        var userMessageIDs: [String] = []
        for entry in messagesResponse.array ?? [] {
            guard let info = entry["info"], let id = info["id"]?.string else { continue }
            if id == revertMarker { break }
            if info["role"]?.string == "user" {
                userMessageIDs.append(id)
            }
        }
        guard turns <= userMessageIDs.count else {
            throw ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": "opencode"])
        }

        let boundaryIndex = userMessageIDs.count - turns
        let boundaryMessageID = userMessageIDs[boundaryIndex]
        let forked = try await client.json(
            method: "POST",
            path: "/session/\(sessionID)/fork",
            body: ["messageID": .string(boundaryMessageID)],
            timeout: 20
        )
        guard let forkedID = forked["id"]?.string, !forkedID.isEmpty else {
            throw ProviderFailure(VPErrorCode.turnRollbackUnsupported, ["driver": "opencode"])
        }
        _ = try? await client.json(
            method: "PATCH",
            path: "/session/\(forkedID)",
            body: ["permission": .array(OpenCodeMapping.permissionRules(for: lastMode))],
            timeout: 15
        )
        state.withLock { $0.nativeSessionID = forkedID }
        emit(.sessionReady(nativeSessionID: forkedID))
    }

    func close() async {
        let (tasks, receipts) = state.withLock { state -> ([Task<Void, Never>], [CheckedContinuation<Void, Never>]) in
            state.closed = true
            let tasks = Array(state.commandTasks.values)
            let receipts = Array(state.commandReceipts.values)
            state.commandTasks.removeAll()
            state.commandReceipts.removeAll()
            return (tasks, receipts)
        }
        for cont in receipts { cont.resume() }
        for task in tasks { task.cancel() }
        sseTask?.cancel()
        exitTask?.cancel()
        await server?.terminate()
        continuation.finish()
    }

    // MARK: - Helpers

    private func resolveVariant(_ requested: String?, for slug: String) -> String? {
        guard let requested, !requested.isEmpty else { return nil }
        let known = state.withLock { $0.modelVariants[slug] }
        if let known, !known.isEmpty, !known.contains(requested) {
            return nil
        }
        return requested
    }

    private func mapHTTPFailure(_ error: OpenCodeHTTPError, model: String) -> DomainError {
        if error.isUnauthorized {
            return DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "opencode", "need": "model_provider"],
                               recovery: [.runSetup(instance: instanceID, driver: "opencode")])
        }
        if error.status == 429 {
            return DomainError(VPErrorCode.providerRateLimited, ["driver": "opencode"])
        }
        if error.isNotFound || error.body.localizedCaseInsensitiveContains("model not found") {
            return DomainError(VPErrorCode.providerModelUnavailable, ["driver": "opencode", "model": model])
        }
        let message = OpenCodeMapping.readableErrorMessage(message: nil, status: error.status, body: error.body) ?? error.detail
        return DomainError(VPErrorCode.turnStartFailed, ["driver": "opencode", "step": "prompt_async", "message": message])
    }

    private func completePromptAdmission(sessionID: String, nativeTurnID: String) async {
        let shouldReconcile = state.withLock { state -> Bool in
            guard var turn = state.activeTurn, turn.nativeTurnID == nativeTurnID, turn.admissionPending else {
                return false
            }
            turn.admissionAccepted = true
            let ready = turn.admissionAccepted && turn.admissionMessageObserved
            if ready && turn.idleDuringAdmission {
                state.activeTurn = turn
                return true
            }
            if ready {
                turn.admissionPending = false
            }
            state.activeTurn = turn
            return false
        }
        guard shouldReconcile else { return }
        if let statuses = try? await client.json(method: "GET", path: "/session/status", timeout: 5) {
            let statusType = statuses[sessionID]?["type"]?.string
            if statusType == nil || statusType == "idle" {
                let interrupted = state.withLock { $0.activeTurn?.interrupted ?? false }
                finalizeTurn(expectedID: nativeTurnID, outcome: interrupted ? .interrupted : .completed)
            } else {
                state.withLock {
                    if $0.activeTurn?.nativeTurnID == nativeTurnID {
                        $0.activeTurn?.admissionPending = false
                    }
                }
            }
        }
    }
}
