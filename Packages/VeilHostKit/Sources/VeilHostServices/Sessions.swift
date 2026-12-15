import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

/// Coalesces agent events from every session and submits them as one command
/// per tick (~30/s), so all threads' streaming text lands in one transaction
/// per tick (§6.4).
final class EventPump: Sendable {
    private let buffer = OSAllocatedUnfairLock(initialState: [AgentEventEnvelope]())
    private let wake: AsyncStream<Void>.Continuation
    private let task: Task<Void, Never>

    init(interval: Duration = .milliseconds(33), submit: @escaping @Sendable ([AgentEventEnvelope]) async -> Void) {
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        let buffer = buffer
        task = Task.detached {
            for await _ in signals {
                try? await Task.sleep(for: interval)
                let batch = buffer.withLock { pending -> [AgentEventEnvelope] in
                    defer { pending.removeAll(keepingCapacity: true) }
                    return pending
                }
                if !batch.isEmpty { await submit(Self.merge(batch)) }
            }
            let remainder = buffer.withLock { pending -> [AgentEventEnvelope] in
                defer { pending.removeAll(keepingCapacity: false) }
                return pending
            }
            if !remainder.isEmpty { await submit(Self.merge(remainder)) }
        }
    }

    func add(_ envelope: AgentEventEnvelope) {
        buffer.withLock { $0.append(envelope) }
        wake.yield()
    }

    /// Let the last submission finish before a replacement host opens the store.
    func stop() async {
        wake.finish()
        await task.value
    }

    /// Joins consecutive text increments for the same item.
    static func merge(_ batch: [AgentEventEnvelope]) -> [AgentEventEnvelope] {
        var merged: [AgentEventEnvelope] = []
        merged.reserveCapacity(batch.count)
        for envelope in batch {
            if case let .textDelta(item, kind, text) = envelope.event, let last = merged.last,
               case let .textDelta(lastItem, lastKind, lastText) = last.event, lastItem == item, lastKind == kind,
               last.threadID == envelope.threadID, last.sessionID == envelope.sessionID, last.turnID == envelope.turnID {
                merged[merged.count - 1].event = .textDelta(nativeItemID: item, kind: kind, text: lastText + text)
            } else {
                merged.append(envelope)
            }
        }
        return merged
    }
}

/// Maps agent-native turn ids to Veil turns, so late events land on the turn
/// they belong to rather than on whatever runs now.
final class TurnTracker: Sendable {
    private struct State {
        var current: TurnID?
        var lastCompleted: TurnID?
        var native: [String: TurnID] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func begin(_ turn: TurnID) {
        state.withLock {
            $0.current = turn
            $0.lastCompleted = nil
        }
    }

    func finish(_ turn: TurnID?) {
        guard let turn else { return }
        state.withLock { state in
            if state.current == turn {
                state.current = nil
                state.lastCompleted = turn
            }
        }
    }

    func resolve(_ event: SessionEvent) -> TurnID? {
        state.withLock { state in
            if let native = event.nativeTurnID {
                if let known = state.native[native] { return known }
                if let current = state.current {
                    state.native[native] = current
                    return current
                }
            }
            if let current = state.current { return current }
            switch event.event {
            case .usageUpdated, .contextUpdated:
                return state.lastCompleted
            default:
                return nil
            }
        }
    }
}

/// Live agent sessions and the effects that talk to them.
actor SessionManager {
    struct Live {
        let session: any ProviderSession
        let threadID: ThreadID
        let instanceID: InstanceID
        let driver: String
        let revision: UInt64
        let compactWindow: UInt32?
        let mcpTokens: [String]
        let toolScope: SessionToolScope
        let tracker: TurnTracker
        let reader: Task<Void, Never>
    }

    enum StartTurnOutcome: Sendable {
        case delivered
        case skippedInactive
        /// The stored native session could not be resumed. The session never
        /// opened, so none of the turn's input was sent.
        case resumeRefused
    }

    struct TurnLaunchState: Sendable {
        var isActive: Bool
        var isInterruptRequested: Bool
        var runtimeMode: RuntimeMode?

        var modeUnavailable: Bool
        var toolScope: SessionToolScope

        init(isActive: Bool, isInterruptRequested: Bool = false, runtimeMode: RuntimeMode? = nil,
             modeUnavailable: Bool = false, toolScope: SessionToolScope = .init(.ordinary)) {
            self.toolScope = toolScope
            self.modeUnavailable = modeUnavailable
            self.isActive = isActive
            self.isInterruptRequested = isInterruptRequested
            self.runtimeMode = runtimeMode
        }
    }

    private let drivers: DriverRegistry
    private let pump: EventPump
    private let library: AgentLibrary
    private let instance: @Sendable (InstanceID) async -> InstanceRecord?
    private let observer: any ProcessObserver
    private let traceDirectory: String?
    private let diagnostics: ProtocolDiagnostics?
    /// Issues a host MCP credential for a thread's session (§8.6).
    private let mcp: HostMCPServer?
    private let commandOutput: CommandOutputHub?
    private let blobs: Blobs?
    private let turnLaunchState: @Sendable (TurnID) async -> TurnLaunchState
    private var live: [SessionID: Live] = [:]
    private var inFlightEnsures: [SessionID: Task<Live, any Error>] = [:]
    private var closedInstances: Set<InstanceID> = []
    private var closing = false
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "sessions")

    init(drivers: DriverRegistry, pump: EventPump, library: AgentLibrary,
         instance: @escaping @Sendable (InstanceID) async -> InstanceRecord?, observer: any ProcessObserver, traceDirectory: String?,
         diagnostics: ProtocolDiagnostics? = nil, mcp: HostMCPServer? = nil, commandOutput: CommandOutputHub? = nil, blobs: Blobs? = nil,
         turnLaunchState: @escaping @Sendable (TurnID) async -> TurnLaunchState = { _ in TurnLaunchState(isActive: true) }) {
        self.drivers = drivers
        self.pump = pump
        self.library = library
        self.instance = instance
        self.observer = observer
        self.traceDirectory = traceDirectory
        self.diagnostics = diagnostics
        self.mcp = mcp
        self.commandOutput = commandOutput
        self.blobs = blobs
        self.turnLaunchState = turnLaunchState
    }

    var liveCount: Int { live.count }

    private func ensure(_ effect: StartTurnEffect, toolScope: SessionToolScope) async throws -> Live {
        guard !closing else { throw ProviderFailure(VPErrorCode.hostShuttingDown) }
        closedInstances.remove(effect.instanceID)
        // The effect worker serializes opens in the thread's lane. Only a
        // cache miss needs the environment, MCP endpoint or native resume id.
        let revision = await library.revision(effect.instanceID)
        let compactWindow = await instance(effect.instanceID)?.preferences.compactWindow
        // The lane is idle between turns. Never terminate a different thread
        // that still has a command, approval or stream in flight.
        // A native client may cache tools/list. Refresh its credential and
        // catalog when this session's member permissions change.
        let obsolete = live.filter { id, entry in
            entry.threadID == effect.threadID && entry.instanceID == effect.instanceID &&
                (entry.revision != revision || entry.compactWindow != compactWindow ||
                 (id == effect.sessionID && entry.toolScope != toolScope))
        }
        for (id, entry) in obsolete {
            live[id] = nil
            revokeTokens(entry.mcpTokens)
            entry.reader.cancel()
            await entry.session.close()
            await entry.reader.value
        }
        if let existing = live[effect.sessionID] {
            guard existing.threadID == effect.threadID, existing.instanceID == effect.instanceID, existing.driver == effect.driver else {
                throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": effect.driver])
            }
            return existing
        }
        if let task = inFlightEnsures[effect.sessionID] {
            return try await task.value
        }
        let task = Task<Live, any Error> { try await openLiveSession(effect, toolScope: toolScope) }
        inFlightEnsures[effect.sessionID] = task
        defer { inFlightEnsures.removeValue(forKey: effect.sessionID) }
        return try await task.value
    }

    private func openLiveSession(_ effect: StartTurnEffect, toolScope: SessionToolScope) async throws -> Live {
        guard let driver = drivers[effect.driver] else { throw ProviderFailure(VPErrorCode.providerNotFound, ["driver": effect.driver]) }
        guard let record = await instance(effect.instanceID) else { throw ProviderFailure(VPErrorCode.providerNotFound) }
        let selected = record.models.first { $0.id == effect.selection.model }
        let includeServers = effect.readOnlyRole != true && toolScope.context != .answer && (selected?.supportsExternalMCP ?? true)
        let launch: (environment: [String: String], revision: UInt64, servers: [SessionMCPServer])
        let compatSpecs: [CompatServerSpec]
        do {
            try await library.verifyInstallation(record)
            launch = try await library.launch(record, projectID: effect.projectID, includeServers: includeServers)
            compatSpecs = includeServers ? try await library.compatServers(for: record, projectID: effect.projectID) : []
        }
        catch let error as DomainError { throw ProviderFailure(error) }
        catch { throw ProviderFailure(VPErrorCode.isolationFailed) }
        if effect.resumeNativeSessionID != nil, record.capabilities.resume != true {
            // The live process disappeared after scheduling. Do not open an
            // empty conversation under the identity of a non-resumable one.
            throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": effect.driver])
        }
        var request = SessionRequest(threadID: effect.threadID, sessionID: effect.sessionID, instanceID: effect.instanceID,
                                     workspacePath: effect.workspacePath, selection: effect.selection, runtimeMode: effect.runtimeMode,
                                     resumeNativeSessionID: effect.resumeNativeSessionID, systemInstructions: effect.systemInstructions,
                                     environment: launch.environment,
                                     executablePath: record.executablePath, processObserver: observer,
                                     traceDirectory: (launch.servers.isEmpty && compatSpecs.isEmpty) ? traceDirectory : nil)
        request.diagnostics = diagnostics
        request.externalMCP = launch.servers
        request.environmentRevision = launch.revision
        if record.capabilities.nativeCompactWindow == true { request.compactWindow = record.preferences.compactWindow }
        request.selectedModel = selected
        request.defaultModelID = record.models.first(where: \.isDefault)?.id
        request.environment["VEIL_THREAD_ID"] = effect.threadID.rawValue
        request.environment["VEIL_DRIVER"] = effect.driver
        if let model = effect.selection.model ?? request.defaultModelID {
            request.environment["VEIL_MODEL"] = model
        }
        var issuedTokens: [String] = []
        let disabledBuiltin = await library.disabledBuiltinGroups(for: record, projectID: effect.projectID)
        if effect.stageReport == true, disabledBuiltin.contains(.tasks) { throw ProviderFailure(VPErrorCode.providerUnsupported) }
        if effect.readOnlyRole != true || effect.stageReport == true, disabledBuiltin.count < VPBuiltinMcpGroup.allCases.count,
           let builtinEndpoint = mcp?.issue(
            for: effect.threadID, sessionID: effect.sessionID, reportOnly: effect.readOnlyRole == true,
            stageReporting: effect.stageReport == true, videoInput: record.capabilities.videoInput,
            inlineVideoResource: record.capabilities.mcpInlineVideoResource,
            disabledGroups: disabledBuiltin, scope: toolScope
        ) {
            request.mcp = builtinEndpoint
            issuedTokens.append(builtinEndpoint.token)
        }
        let prefersStdioBridge = driver.descriptor.isolation?.http == false
        for spec in compatSpecs {
            guard let mcp else {
                revokeTokens(issuedTokens)
                throw ProviderFailure(VPErrorCode.mcpConnection)
            }
            let endpoint: McpEndpoint
            do {
                endpoint = try mcp.issueCompat(spec, thread: effect.threadID, workspacePath: effect.workspacePath)
            } catch let error as DomainError {
                revokeTokens(issuedTokens)
                throw ProviderFailure(error)
            } catch {
                revokeTokens(issuedTokens)
                throw ProviderFailure(VPErrorCode.mcpConnection)
            }
            issuedTokens.append(endpoint.token)
            let server = prefersStdioBridge
                ? (endpoint.stdioServer(name: spec.name) ?? endpoint.httpServer(name: spec.name))
                : endpoint.httpServer(name: spec.name)
            request.externalMCP.append(server)
        }
        // The host MCP endpoint is on loopback; a system or environment proxy must not intercept it.
        if !issuedTokens.isEmpty { request.environment = Self.bypassingProxyForLoopback(request.environment) }
        let session: any ProviderSession
        do { session = try await driver.openSession(request) }
        catch {
            revokeTokens(issuedTokens)
            throw error
        }
        let currentInstance = await instance(effect.instanceID)
        if closing || closedInstances.contains(effect.instanceID) || currentInstance == nil {
            revokeTokens(issuedTokens)
            await session.close()
            throw ProviderFailure(closing ? VPErrorCode.hostShuttingDown : VPErrorCode.providerNotFound)
        }
        if let previous = live.removeValue(forKey: effect.sessionID) {
            revokeTokens(previous.mcpTokens)
            previous.reader.cancel()
            await previous.session.close()
            await previous.reader.value
        }
        let tracker = TurnTracker()
        let threadID = effect.threadID, sessionID = effect.sessionID, pump = pump
        let commandOutput = commandOutput, blobs = blobs
        let reader = Task.detached { [weak self] in
            var exitError: DomainError?
            for await event in session.events {
                if case let .sessionExited(error) = event.event {
                    exitError = error
                    break
                }
                if case let .commandOutputDelta(nativeItemID, chunk) = event.event {
                    await commandOutput?.append(sessionID: sessionID, nativeItemID: nativeItemID, chunk: Data(chunk.utf8))
                    continue
                }
                var forwarded = event.event
                if case .itemCompleted(var item) = forwarded, item.kind == .command {
                    let snapshot = await commandOutput?.snapshotBytes(sessionID: sessionID, nativeItemID: item.nativeID)
                    let fullOutput: String? = {
                        if let explicit = item.commandFullOutput, !explicit.isEmpty { return explicit }
                        if let data = snapshot?.data, !data.isEmpty { return String(decoding: data, as: UTF8.self) }
                        return nil
                    }()
                    if let fullOutput, !fullOutput.isEmpty, var command = item.command {
                        let raw = Data(fullOutput.utf8)
                        let bounded = raw.count > Blobs.maxBytes ? Data(raw.suffix(Blobs.maxBytes)) : raw
                        if let ref = try? blobs?.put(fileName: "output.txt", mediaType: "text/plain", data: bounded) {
                            command.outputBlobID = ref.blobID
                        }
                        if command.outputSummary?.isEmpty != false {
                            command.outputSummary = Self.summarizeCommandOutput(fullOutput)
                        }
                        if command.outputBytes == nil {
                            command.outputBytes = UInt64(raw.count)
                        }
                        item.command = command
                    }
                    await commandOutput?.finish(sessionID: sessionID, nativeItemID: item.nativeID,
                                                finalOutput: fullOutput.map { Data($0.utf8) })
                    item.commandFullOutput = nil
                    forwarded = .itemCompleted(item)
                }
                let resolvedTurn = tracker.resolve(event)
                if case .turnCompleted = forwarded {
                    await commandOutput?.finishSession(sessionID)
                    tracker.finish(resolvedTurn)
                }
                pump.add(AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: resolvedTurn, event: forwarded))
            }
            await self?.ended(sessionID, tracker: tracker, error: exitError)
        }
        let entry = Live(session: session, threadID: threadID, instanceID: effect.instanceID, driver: effect.driver, revision: launch.revision,
                         compactWindow: record.preferences.compactWindow, mcpTokens: issuedTokens, toolScope: toolScope, tracker: tracker, reader: reader)
        live[effect.sessionID] = entry
        return entry
    }

    private func revokeTokens(_ tokens: [String]) {
        for token in tokens { mcp?.revoke(token) }
    }

    /// Retire the matching reader before announcing the exit. A native
    /// resume can reuse the session id, but never the old reader's tracker.
    private func ended(_ sessionID: SessionID, tracker: TurnTracker, error: DomainError?) async {
        guard let entry = live[sessionID], entry.tracker === tracker else { return }
        live[sessionID] = nil
        revokeTokens(entry.mcpTokens)
        await commandOutput?.finishSession(sessionID)
        let exit = SessionEvent(.sessionExited(error))
        pump.add(AgentEventEnvelope(threadID: entry.threadID, sessionID: sessionID, turnID: tracker.resolve(exit), event: exit.event))
    }

    private static func summarizeCommandOutput(_ output: String, keep: Int = 5) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > keep * 2 + 1 else { return String(output.prefix(4000)) }
        return (lines.prefix(keep) + ["…"] + lines.suffix(keep)).joined(separator: "\n")
    }

    /// Adds loopback to NO_PROXY/no_proxy, keeping whatever the user already listed.
    static func bypassingProxyForLoopback(_ environment: [String: String]) -> [String: String] {
        var result = environment
        for key in ["NO_PROXY", "no_proxy"] {
            var entries = (result[key] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for host in ["127.0.0.1", "localhost", "::1"] where !entries.contains(host) { entries.append(host) }
            result[key] = entries.joined(separator: ",")
        }
        return result
    }

    func isLive(_ id: SessionID) -> Bool { live[id] != nil }

    /// Skip preparatory work for an outbox turn that has already finished.
    func isTurnActive(_ id: TurnID) async -> Bool { await turnLaunchState(id).isActive }

    private func unavailableMode(_ effect: StartTurnEffect) -> (Command, StartTurnOutcome) {
        (.turnStartFailed(turnID: effect.turnID, error: DomainError(VPErrorCode.providerUnsupportedMode),
                          sessionIsLive: live[effect.sessionID] != nil), .skippedInactive)
    }

    func startTurn(_ effect: StartTurnEffect) async -> (command: Command, outcome: StartTurnOutcome) {
        let initial = await turnLaunchState(effect.turnID)
        guard initial.isActive else { return (.effectCompleted, .skippedInactive) }
        if initial.isInterruptRequested {
            return (.agentEvents([AgentEventEnvelope(threadID: effect.threadID, sessionID: effect.sessionID,
                                                     turnID: effect.turnID, event: .turnCompleted(.interrupted))]),
                    .skippedInactive)
        }
        guard !initial.modeUnavailable else { return unavailableMode(effect) }
        var effectiveEffect = effect
        if let latestMode = initial.runtimeMode {
            effectiveEffect.runtimeMode = latestMode
        }
        let entry: Live
        do {
            entry = try await ensure(effectiveEffect, toolScope: initial.toolScope)
        } catch let failure as ProviderFailure {
            let isLive = live[effect.sessionID] != nil
            // A live entry was never asked to resume anything.
            let refusedResume = !isLive && effect.resumeNativeSessionID != nil && failure.error.code == VPErrorCode.providerSessionLost
            return (.turnStartFailed(turnID: effect.turnID, error: failure.error, sessionIsLive: isLive),
                    refusedResume ? .resumeRefused : .skippedInactive)
        } catch {
            log.error("open session failed: \(String(describing: error), privacy: .public)")
            return (.turnStartFailed(turnID: effect.turnID, error: DomainError(VPErrorCode.turnStartFailed),
                                     sessionIsLive: live[effect.sessionID] != nil), .skippedInactive)
        }
        do {
            let postEnsure = await turnLaunchState(effect.turnID)
            guard postEnsure.isActive else { return (.effectCompleted, .skippedInactive) }
            if postEnsure.isInterruptRequested {
                return (.agentEvents([AgentEventEnvelope(threadID: effect.threadID, sessionID: effect.sessionID,
                                                         turnID: effect.turnID, event: .turnCompleted(.interrupted))]),
                        .skippedInactive)
            }
            guard !postEnsure.modeUnavailable else { return unavailableMode(effect) }
            let launchMode = postEnsure.runtimeMode ?? effectiveEffect.runtimeMode
            if launchMode != effectiveEffect.runtimeMode {
                try? await entry.session.setRuntimeMode(launchMode)
            }
            entry.tracker.begin(effect.turnID)
            if effectiveEffect.compaction {
                try await entry.session.compact()
            } else {
                try await entry.session.startTurn(TurnStart(turnID: effect.turnID, input: effectiveEffect.input,
                                                            selection: effectiveEffect.selection, runtimeMode: launchMode))
            }
            return (.effectCompleted, .delivered)
        } catch let failure as ProviderFailure {
            return (.turnStartFailed(turnID: effect.turnID, error: failure.error, sessionIsLive: live[effect.sessionID] != nil), .skippedInactive)
        } catch {
            log.error("start turn failed: \(String(describing: error), privacy: .public)")
            return (.turnStartFailed(turnID: effect.turnID, error: DomainError(VPErrorCode.turnStartFailed), sessionIsLive: live[effect.sessionID] != nil), .skippedInactive)
        }
    }

    func setRuntimeMode(sessionID: SessionID, runtimeMode: RuntimeMode) async -> Command {
        do { try await live[sessionID]?.session.setRuntimeMode(runtimeMode) } catch {
            log.error("set runtime mode failed: \(String(describing: error), privacy: .public)")
        }
        return .effectCompleted
    }

    func steer(sessionID: SessionID, input: TurnInput) async -> Command {
        do { try await live[sessionID]?.session.steer(input) } catch {
            log.error("steer failed: \(String(describing: error), privacy: .public)")
        }
        return .effectCompleted
    }

    func interrupt(threadID: ThreadID, sessionID: SessionID, turnID: TurnID) async -> Command {
        guard await turnLaunchState(turnID).isActive else { return .effectCompleted }
        guard let entry = live[sessionID] else {
            // The agent process is gone; settle the turn rather than leave it running.
            return .agentEvents([AgentEventEnvelope(threadID: threadID, sessionID: sessionID, turnID: turnID, event: .turnCompleted(.interrupted))])
        }
        do { try await entry.session.interrupt() } catch {
            log.error("interrupt failed: \(String(describing: error), privacy: .public)")
        }
        return .effectCompleted
    }

    func deliver(sessionID: SessionID, requestID: RequestID, nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async -> Command {
        guard let session = live[sessionID]?.session else { return .decisionDelivered(requestID: requestID, delivery: .failed) }
        let delivery = await Self.delivery(to: session, requestID: requestID, nativeRequestID: nativeRequestID, kind: kind, decision: decision)
        return .decisionDelivered(requestID: requestID, delivery: delivery)
    }

    static func delivery(to session: any ProviderSession, requestID: RequestID, nativeRequestID: String,
                         kind: RequestKind, decision: RequestDecision) async -> DecisionDelivery {
        do {
            return try await session.deliverDecision(requestID: requestID, nativeRequestID: nativeRequestID, kind: kind, decision: decision)
        } catch DecisionSendError.notPending {
            return .failed
        } catch {
            // A partial write, lost reply or timeout may have reached the agent.
            // Do not retry or log provider errors containing the answer.
            return .uncertain
        }
    }

    func rollback(sessionID: SessionID, threadID: ThreadID, instanceID: InstanceID, driver: String,
                  workspacePath: String, selection: ModelSelection, runtimeMode: RuntimeMode,
                  resumeNativeSessionID: String?, turns: Int) async throws {
        let effect = StartTurnEffect(threadID: threadID, turnID: TurnID("trn_rollback"), sessionID: sessionID,
                                     instanceID: instanceID, driver: driver, selection: selection,
                                     runtimeMode: runtimeMode, workspacePath: workspacePath,
                                     resumeNativeSessionID: resumeNativeSessionID, input: [])
        let entry = try await ensure(effect, toolScope: live[sessionID]?.toolScope ?? .init(.ordinary))
        try await entry.session.rollback(turns: turns)
    }

    func close(sessionID: SessionID) async -> Command {
        guard let entry = live.removeValue(forKey: sessionID) else { return .effectCompleted }
        revokeTokens(entry.mcpTokens)
        entry.reader.cancel()
        await entry.session.close()
        await entry.reader.value
        await commandOutput?.finishSession(sessionID)
        return .effectCompleted
    }

    func closeInstance(_ id: InstanceID) async {
        closedInstances.insert(id)
        let matching = live.filter { $0.value.instanceID == id }
        for (sessionID, entry) in matching {
            live[sessionID] = nil
            revokeTokens(entry.mcpTokens)
            entry.reader.cancel()
            await entry.session.close()
            await entry.reader.value
            await commandOutput?.finishSession(sessionID)
        }
    }

    func closeAll() async {
        closing = true
        let entries = Array(live)
        live.removeAll()
        for (sessionID, entry) in entries {
            revokeTokens(entry.mcpTokens)
            entry.reader.cancel()
            await entry.session.close()
            await entry.reader.value
            await commandOutput?.finishSession(sessionID)
        }
    }
}
