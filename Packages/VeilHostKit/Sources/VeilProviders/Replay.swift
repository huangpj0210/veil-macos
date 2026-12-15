import Foundation
import os
import VeilEngine

/// The replay agent (§7.11): plays scripted agent activity through the real
/// engine and UI without any subscription. Used for tests, UI development,
/// performance baselines, the built-in example thread and the iOS demo mode.
public struct ReplayScript: Codable, Sendable {
    public enum Action: Codable, Sendable {
        case reasoning(id: String, text: String)
        case message(id: String, text: String)
        case command(id: String, command: String, approval: Bool, exitCode: Int32, output: String)
        case fileChange(id: String, path: String, kind: FileChangeKind, additions: Int, deletions: Int, approval: Bool)
        /// Really writes `content` to a workspace-relative path, so the
        /// example thread has a genuine diff to review (ONB-12).
        case writeFile(id: String, path: String, content: String, approval: Bool)
        case question(id: String, text: String, options: [String])
        case plan([PlanDetails.Step])
        case context(ContextUsage)
        case fail(code: String)
        case limit
        /// Calls a host MCP tool (e.g. `veil_browser_open`) with JSON arguments,
        /// over the session's real MCP endpoint (§8.6).
        case tool(id: String, name: String, arguments: String)
    }

    public var turns: [[Action]]
    /// The model catalog to publish instead of the single "Replay" model, so
    /// pickers can be developed and demonstrated without a subscription.
    public var models: [ModelInfo]?

    public init(turns: [[Action]], models: [ModelInfo]? = nil) {
        self.turns = turns
        self.models = models
    }

    /// A short, generic turn that exercises streaming, an approval and a result.
    /// After an agent switch it says where its background came from.
    public static func standard(echo input: String, carriedFrom: String? = nil) -> [Action] {
        let topic = input.split(whereSeparator: \.isNewline).first.map(String.init)?.prefix(80) ?? ""
        return [
            .reasoning(id: "r", text: carriedFrom.map { "Read the thread's background from \($0), then the request." }
                ?? "Reading the request and the workspace layout."),
            .message(id: "m1", text: "Looking into: \(topic)"),
            .command(id: "c1", command: "ls", approval: true, exitCode: 0, output: "README.md\nSources\nTests\n"),
            .message(id: "m2", text: "Done. This is a replayed session; no model was called."),
        ]
    }
}

public struct ReplayDriver: ProviderDriver {
    public let kind: String
    public let script: ReplayScript?
    /// Delay between streamed chunks.
    public let pace: Duration
    public let isSynthetic: Bool

    public var descriptor: DriverDescriptor {
        DriverDescriptor(isSynthetic: isSynthetic, receivesBuiltinMCP: true)
    }

    /// `kind`: tests run a second replay agent under another name to switch between agents.
    public init(script: ReplayScript? = nil, pace: Duration = .milliseconds(25), kind: String = "replay", isSynthetic: Bool = true) {
        self.kind = kind
        self.script = script
        self.pace = pace
        self.isSynthetic = isSynthetic
    }

    public static var capabilities: Capabilities {
        var capabilities = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        capabilities.mcp = .http
        capabilities.resume = true
        capabilities.modelSwitchInSession = true
        capabilities.declineFeedbackInApproval = true
        return capabilities
    }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        var capabilities = Self.capabilities
        capabilities.isSynthetic = isSynthetic
        return ProbeResult(state: .ready, version: "1", capabilities: capabilities,
                           models: script?.models ?? [ModelInfo(id: "replay", displayName: "Replay", isDefault: true)])
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        ReplaySession(script: script, pace: pace, mcp: request.mcp, nativeID: request.resumeNativeSessionID ?? "replay-\(request.sessionID.rawValue)",
                      workspace: request.workspacePath, runtimeMode: request.runtimeMode)
    }
}

final class ReplaySession: ProviderSession {
    let capabilities = ReplayDriver.capabilities
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let script: ReplayScript?
    private let pace: Duration
    private let workspace: String
    private let mcp: McpEndpoint?

    private struct State {
        var turnIndex = 0
        var task: Task<Void, Never>?
        var waiting: [String: CheckedContinuation<RequestDecision, Never>] = [:]
        var interrupted = false
        var runtimeMode: RuntimeMode = .supervised
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(script: ReplayScript?, pace: Duration, mcp: McpEndpoint? = nil, nativeID: String, workspace: String, runtimeMode: RuntimeMode = .supervised) {
        self.mcp = mcp
        self.script = script
        self.pace = pace
        self.workspace = workspace
        (events, continuation) = AsyncStream<SessionEvent>.makeStream()
        state.withLock { $0.runtimeMode = runtimeMode }
        continuation.yield(SessionEvent(.sessionReady(nativeSessionID: nativeID)))
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws {
        state.withLock { $0.runtimeMode = mode }
    }

    func startTurn(_ turn: TurnStart) async throws {
        let index = state.withLock { state -> Int in
            state.interrupted = false
            state.runtimeMode = turn.runtimeMode
            defer { state.turnIndex += 1 }
            return state.turnIndex
        }
        let nativeTurn = "turn-\(index + 1)"
        let text = turn.input.filter { $0.handoffFrom == nil }.map(\.text).joined(separator: "\n")
        let actions = script.map { $0.turns.isEmpty ? [] : $0.turns[index % $0.turns.count] }
            ?? ReplayScript.standard(echo: text, carriedFrom: turn.input.lazy.compactMap(\.handoffFrom).first)
        continuation.yield(SessionEvent(.turnStarted(nativeTurnID: nativeTurn), nativeTurnID: nativeTurn))
        let task = Task { [self] in await play(actions, turn: nativeTurn) }
        state.withLock { $0.task = task }
    }

    private func emit(_ event: AgentEvent, _ turn: String) {
        continuation.yield(SessionEvent(event, nativeTurnID: turn))
    }

    private var isInterrupted: Bool { state.withLock { $0.interrupted } || Task.isCancelled }
    private var autoApproveFullAccess: Bool { state.withLock { $0.runtimeMode == .fullAccess } }

    private func play(_ actions: [ReplayScript.Action], turn: String) async {
        for action in actions {
            guard !isInterrupted else { break }
            switch action {
            case let .reasoning(id, text):
                await stream(id: "\(turn)-\(id)", kind: .reasoning, text: text, turn: turn)
            case let .message(id, text):
                await stream(id: "\(turn)-\(id)", kind: .assistantMessage, text: text, turn: turn)
            case let .command(id, command, approval, exitCode, output):
                let itemID = "\(turn)-\(id)"
                let details = CommandDetails(command: command, cwd: nil)
                emit(.itemStarted(AgentItem(nativeID: itemID, kind: .command, command: details)), turn)
                if approval, !autoApproveFullAccess {
                    let decision = await ask(AgentRequest(nativeID: "\(itemID)-approval", kind: .commandApproval, nativeItemID: itemID, command: command,
                                                          options: [DecisionOption(id: "accept", kind: .accept),
                                                                    DecisionOption(id: "decline", kind: .decline)],
                                                          autoApproveAfterGuardrails: true), turn: turn)
                    guard decision.kind == .accept || decision.kind == .acceptForSession else {
                        emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .command, status: .declined, command: details)), turn)
                        if let note = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                            await stream(id: "\(itemID)-declined", kind: .assistantMessage, text: "Declined: \(note)", turn: turn)
                        }
                        continue
                    }
                }
                if !output.isEmpty {
                    let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
                    for (idx, line) in lines.enumerated() {
                        guard !isInterrupted else { break }
                        let suffix = idx < lines.count - 1 ? "\n" : ""
                        let chunk = String(line) + suffix
                        if !chunk.isEmpty {
                            emit(.commandOutputDelta(nativeItemID: itemID, chunk: chunk), turn)
                        }
                        try? await Task.sleep(for: pace)
                    }
                } else {
                    try? await Task.sleep(for: pace * 4)
                }
                var finished = details
                finished.exitCode = exitCode
                finished.outputSummary = output
                finished.outputBytes = UInt64(output.utf8.count)
                emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .command, status: exitCode == 0 ? .completed : .failed,
                                              command: finished, commandFullOutput: output)), turn)
            case let .fileChange(id, path, kind, additions, deletions, approval):
                let itemID = "\(turn)-\(id)"
                let change = [FileChangeRecord(path: path, kind: kind, additions: additions, deletions: deletions)]
                emit(.itemStarted(AgentItem(nativeID: itemID, kind: .fileChange, fileChanges: change)), turn)
                var status = ItemStatus.completed
                if approval, !autoApproveFullAccess {
                    let decision = await ask(AgentRequest(nativeID: "\(itemID)-approval", kind: .fileChangeApproval, nativeItemID: itemID, paths: [path],
                                                          autoApproveAfterGuardrails: true),
                                             turn: turn)
                    if decision.kind == .decline || decision.kind == .declineForSession || decision.kind == .cancel {
                        status = .declined
                        if let note = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                            emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .fileChange, status: status, fileChanges: change)), turn)
                            await stream(id: "\(itemID)-declined", kind: .assistantMessage, text: "Declined: \(note)", turn: turn)
                            continue
                        }
                    }
                }
                emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .fileChange, status: status, fileChanges: change)), turn)
            case let .writeFile(id, path, content, approval):
                let itemID = "\(turn)-\(id)"
                guard let target = Self.contained(path, in: workspace) else {
                    emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .fileChange, status: .failed,
                                                  fileChanges: [FileChangeRecord(path: path, kind: .modify)])), turn)
                    continue
                }
                let previous = try? String(contentsOfFile: target, encoding: .utf8)
                let lines = { (text: String?) in text.map { $0.split(separator: "\n", omittingEmptySubsequences: false).count - ($0.hasSuffix("\n") ? 1 : 0) } ?? 0 }
                let change = [FileChangeRecord(path: path, kind: previous == nil ? .add : .modify, additions: lines(content), deletions: lines(previous))]
                emit(.itemStarted(AgentItem(nativeID: itemID, kind: .fileChange, fileChanges: change)), turn)
                if approval, !autoApproveFullAccess {
                    let decision = await ask(AgentRequest(nativeID: "\(itemID)-approval", kind: .fileChangeApproval, nativeItemID: itemID, paths: [path],
                                                          autoApproveAfterGuardrails: true),
                                             turn: turn)
                    if decision.kind == .decline || decision.kind == .declineForSession || decision.kind == .cancel {
                        emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .fileChange, status: .declined, fileChanges: change)), turn)
                        if let note = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                            await stream(id: "\(itemID)-declined", kind: .assistantMessage, text: "Declined: \(note)", turn: turn)
                        }
                        continue
                    }
                }
                let written: Bool = {
                    do {
                        try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                        try content.write(toFile: target, atomically: true, encoding: .utf8)
                        return true
                    } catch {
                        return false
                    }
                }()
                emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .fileChange, status: written ? .completed : .failed, fileChanges: change)), turn)
            case let .question(id, text, options):
                _ = await ask(AgentRequest(nativeID: "\(turn)-\(id)", kind: .question,
                                           questions: [QuestionRecord(id: id, text: text, options: options.map { .init(label: $0) })]), turn: turn)
            case let .plan(steps):
                emit(.planUpdated(PlanDetails(steps: steps)), turn)
            case let .context(usage):
                emit(.contextUpdated(usage), turn)
            case let .fail(code):
                emit(.turnCompleted(.failed(DomainError(code))), turn)
                return
            case let .tool(id, name, arguments):
                let itemID = "\(turn)-\(id)"
                emit(.itemStarted(AgentItem(nativeID: itemID, kind: .toolCall, toolCall: ToolCallDetails(server: "veil", tool: name, argumentsSummary: arguments))), turn)
                let (ok, summary) = await callTool(name, arguments: arguments)
                emit(.itemCompleted(AgentItem(nativeID: itemID, kind: .toolCall, status: ok ? .completed : .failed,
                                              toolCall: ToolCallDetails(server: "veil", tool: name, argumentsSummary: arguments, resultSummary: summary))), turn)
            case .limit:
                emit(.turnCompleted(.limited(resetAt: nil)), turn)
                return
            }
        }
        emit(.usageUpdated(Usage(inputTokens: 1200, outputTokens: 180)), turn)
        emit(.turnCompleted(isInterrupted ? .interrupted : .completed), turn)
    }

    /// One MCP `tools/call` over HTTP; the result's text, shortened for the timeline.
    private func callTool(_ name: String, arguments: String) async -> (Bool, String) {
        guard let mcp, let url = URL(string: mcp.url) else { return (false, "no MCP endpoint") }
        let args = (try? JSONValue.parse(Data(arguments.utf8))) ?? .object([:])
        let body: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": args]]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(mcp.token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? body.serialized()
        request.timeoutInterval = 180
        guard let (data, _) = try? await URLSession.shared.data(for: request), let reply = try? JSONValue.parse(data) else { return (false, "MCP request failed") }
        let text = reply["result"]?["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: "\n") ?? reply["error"]?["message"]?.string ?? ""
        return (reply["result"]?["isError"]?.bool != true && reply["error"] == nil, String(text.prefix(4000)))
    }

    /// The absolute path for a workspace-relative one; nil if it would escape.
    static func contained(_ path: String, in workspace: String) -> String? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let root = URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path
        let candidate = URL(fileURLWithPath: root).appendingPathComponent(path).resolvingSymlinksInPath().path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard candidate == root || candidate.hasPrefix(prefix) else { return nil }
        return candidate
    }

    private func stream(id: String, kind: ItemKind, text: String, turn: String) async {
        var chunk = ""
        for character in text {
            chunk.append(character)
            if character == " " || chunk.count >= 8 {
                emit(.textDelta(nativeItemID: id, kind: kind, text: chunk), turn)
                chunk = ""
                try? await Task.sleep(for: pace)
                if isInterrupted { return }
            }
        }
        if !chunk.isEmpty { emit(.textDelta(nativeItemID: id, kind: kind, text: chunk), turn) }
        emit(.itemCompleted(AgentItem(nativeID: id, kind: kind, status: .completed)), turn)
    }

    private func ask(_ request: AgentRequest, turn: String) async -> RequestDecision {
        await withCheckedContinuation { waiter in
            let active = state.withLock { state -> Bool in
                guard !state.interrupted else { return false }
                state.waiting[request.nativeID] = waiter
                return true
            }
            guard active else {
                waiter.resume(returning: RequestDecision(kind: .cancel))
                return
            }
            emit(.requestOpened(request), turn)
        }
    }

    func steer(_ input: TurnInput) async throws {
        throw ProviderFailure(DomainError("turn.steer_unsupported", ["driver": "replay"]))
    }

    func interrupt() async throws {
        let waiters = state.withLock { state -> [CheckedContinuation<RequestDecision, Never>] in
            state.interrupted = true
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
        waiters.forEach { $0.resume(returning: RequestDecision(kind: .cancel)) }
    }

    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        let waiter = state.withLock { $0.waiting.removeValue(forKey: nativeRequestID) }
        guard let waiter else { throw DecisionSendError.notPending }
        waiter.resume(returning: decision)
    }

    func deliverDecision(requestID: RequestID, nativeRequestID: String, kind: RequestKind,
                         decision: RequestDecision) async throws -> DecisionDelivery {
        try await respond(nativeRequestID: nativeRequestID, kind: kind, decision: decision)
        return .confirmed
    }

    func close() async {
        try? await interrupt()
        state.withLock { $0.task?.cancel() }
        continuation.finish()
    }
}
