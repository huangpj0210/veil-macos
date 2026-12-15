import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// One CLI invocation per turn. --resume restores both model and effort.
/// The engine keeps a session per selection and hands off missing context.
actor ZCodePromptSession: ProviderSession {
    nonisolated let capabilities: Capabilities = {
        var value = ZCodeDriver.capabilities
        value.modelSwitchInSession = false
        return value
    }()
    nonisolated let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let installation: ZCodeDriver.Installation
    private let request: SessionRequest
    private let model: ModelInfo
    private let effort: String?
    private var resume: String?
    private var child: ChildProcess?
    private var interrupted = false
    private var closed = false

    init(installation: ZCodeDriver.Installation, request: SessionRequest, model: ModelInfo) {
        self.installation = installation
        self.request = request
        self.model = model
        effort = ZCodeMapping.effort(for: request.selection, catalog: [model])
        resume = request.resumeNativeSessionID
        (events, continuation) = AsyncStream.makeStream()
    }

    static func arguments(_ turn: TurnStart, resume: String?, instructions: String?) throws -> [String] {
        // The vendor defaults to yolo when -p is used. Always pass the
        // explicitly selected native mode, on resume as well as initial open.
        var args = ["--output-format", "stream-json", "--mode", ZCodeMapping.mode(turn.runtimeMode)]
        if let resume {
            guard ZCodePromptStream.validID(resume) else { throw ProviderFailure(VPErrorCode.providerSessionLost) }
            args += ["--resume", resume]
        }
        for attachment in turn.input.flatMap(\.attachments) {
            guard let path = attachment.path, path.hasPrefix("/"), !path.contains("\0") else {
                throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "attachment"])
            }
            args += ["--attach", path]
        }
        var text = ZCodeMapping.content(turn.input, instructions: resume == nil ? instructions : nil)
        guard !text.contains("\0") else { throw ProviderFailure(VPErrorCode.invalidArgument, ["field": "text"]) }
        // Prevent the CLI interpreting a chat message as a login, logout or
        // other local control command. Setup is a separate local-only action.
        if let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first, first == "/" || first == "-" {
            text = "<user_message>\n" + text + "\n</user_message>"
        }
        if text.isEmpty { text = "<attachments/>" }
        args += ["--prompt", text]
        return args
    }

    func startTurn(_ turn: TurnStart) throws {
        guard !closed, child == nil else { throw ProviderFailure(VPErrorCode.turnStartFailed) }
        guard turn.selection.model == model.id else { throw ZCodePlanCatalog.unavailable }
        guard ZCodeMapping.effort(for: turn.selection, catalog: [model]) == effort else { throw ZCodePlanCatalog.invalidEffort }
        let args = try Self.arguments(turn, resume: resume, instructions: request.systemInstructions)
        let runtime = try ZCodeStandalone(installation: installation, environment: request.environment,
                                          instance: request.instanceID, model: model.id, effort: effort, mcp: request.mcp)
        let process: ChildProcess
        do {
            process = try ChildProcess(executable: installation.helper, arguments: [runtime.cli] + args,
                                       environment: runtime.environment, directory: request.workspacePath, pipeStdin: false)
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "zcode", "reason": "spawn"])
        }
        request.processObserver?.started(process.stamp, kind: "zcode", owner: request.sessionID.rawValue)
        child = process
        interrupted = false
        Task { await run(process, runtime: runtime) }
    }

    private func run(_ process: ChildProcess, runtime: ZCodeStandalone) async {
        defer { withExtendedLifetime(runtime) {} }
        // Never trace raw CLI output. Diagnostics and session.updated may
        // include HTTP metadata. Keep only a known failure classification.
        async let loginRequired = Self.needsLogin(process.stderr)
        var stream = ZCodePromptStream(instance: request.instanceID, model: model.id, resume: resume, effort: effort)
        var buffer = Data()
        do {
            for await chunk in process.stdout {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer[..<newline]
                    if !line.isEmpty {
                        for event in try stream.consume(line) { continuation.yield(event) }
                    }
                    buffer.removeSubrange(...newline)
                }
                if buffer.count > 16 * 1024 * 1024 { throw ProviderFailure(VPErrorCode.providerProtocolError) }
            }
            if !buffer.isEmpty {
                for event in try stream.consume(buffer) { continuation.yield(event) }
            }
        } catch {
            stream.outcome = .failed((error as? ProviderFailure)?.error ?? DomainError(VPErrorCode.providerProtocolError, ["driver": "zcode"]))
            await process.terminate(grace: .milliseconds(250))
        }
        let code = await process.wait()
        let needsLogin = await loginRequired
        request.processObserver?.exited(process.stamp)
        guard child === process else { return }
        child = nil
        guard !closed else { return }
        if let native = stream.nativeSessionID { resume = native }
        let outcome = stream.finish(code: code, needsLogin: needsLogin, interrupted: interrupted)
        continuation.yield(SessionEvent(.turnCompleted(outcome), nativeTurnID: stream.turnID))
    }

    private static func needsLogin(_ stderr: AsyncStream<Data>) async -> Bool {
        var tail = Data()
        var matched = false
        for await chunk in stderr {
            tail.append(chunk)
            if tail.range(of: Data("Select a model before sending a message".utf8)) != nil { matched = true }
            tail = tail.suffix(64)
        }
        return matched
    }

    func interrupt() async {
        guard let process = child else { return }
        interrupted = true
        await process.terminate(grace: .milliseconds(400))
    }

    func close() async {
        closed = true
        await interrupt()
        continuation.finish()
    }

    func steer(_ input: TurnInput) throws { throw ProviderFailure(VPErrorCode.turnSteerUnsupported) }
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) throws {
        throw ProviderFailure(VPErrorCode.providerProtocolError)
    }
}

/// Decode the routing fields before accepting events. Ignore diagnostics,
/// validate the actual model and emit exactly one terminal event after exit.
struct ZCodePromptStream {
    let instance: InstanceID
    let model: String
    let resume: String?
    let effort: String?
    private let events = ZCodeEvents()
    private(set) var nativeSessionID: String?
    private(set) var turnID: String?
    private(set) var sawResult = false
    var outcome: TurnOutcome?

    private struct Frame: Decodable {
        let type: String
        let sessionId: String?
        let turnId: String?
    }

    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /sess_[A-Za-z0-9_-]{1,120}/) != nil
    }

    mutating func consume(_ raw: Data) throws -> [SessionEvent] {
        // A frame cut mid-character is repaired once and read from that copy.
        var line = raw
        var decoded = try? JSONDecoder().decode(Frame.self, from: raw)
        if decoded == nil, let repaired = LenientJSON.repair(raw) {
            line = repaired
            decoded = try? JSONDecoder().decode(Frame.self, from: repaired)
        }
        guard let frame = decoded else { return [] }
        switch frame.type {
        case "session.updated":
            // Diagnostics may precede the first turn or belong to another one.
            guard let nativeSessionID, frame.sessionId == nativeSessionID, frame.turnId == turnID else { return [] }
        case "turn.started", "model.streaming", "tool.updated", "part.started", "part.upserted", "turn.completed", "turn.failed", "result": break
        default: return []
        }
        guard let sid = frame.sessionId, Self.validID(sid), sid == (resume ?? sid), sid == (nativeSessionID ?? sid) else {
            throw ProviderFailure(VPErrorCode.providerSessionLost, ["driver": "zcode"])
        }
        if frame.type == "result" {
            sawResult = nativeSessionID != nil
            return []
        }
        let envelope = try JSONValue.parse(line)
        var output: [SessionEvent] = []
        if frame.type == "turn.started" {
            let ref = envelope["payload"]?["intent"]?["modelSelection"]
            let expected = ZCodeMapping.modelRef(model, effort: nil)
            guard ref?["providerId"] == expected["providerId"], ref?["modelId"] == expected["modelId"] else {
                throw ZCodePlanCatalog.unavailable
            }
            if let effort, ref?["options"]?["reasoningLevel"]?.string != effort {
                throw ZCodePlanCatalog.invalidEffort
            }
            if nativeSessionID == nil {
                nativeSessionID = sid
                turnID = frame.turnId
                output.append(SessionEvent(.sessionReady(nativeSessionID: sid)))
            } else { return [] }
        }
        guard nativeSessionID != nil || frame.type == "turn.failed" else { return [] }
        events.handle(envelope, instance: instance, model: model) { event in
            if case let .turnCompleted(result) = event.event {
                if outcome == nil || outcome == .completed { outcome = result }
            } else { output.append(event) }
        }
        return output
    }

    func finish(code: Int32, needsLogin: Bool, interrupted: Bool) -> TurnOutcome {
        if interrupted { return .interrupted }
        if needsLogin {
            return .failed(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "zcode"],
                                       recovery: [.runSetup(instance: instance, driver: "zcode")]))
        }
        if let outcome, outcome != .completed { return outcome }
        guard code == 0, sawResult, outcome == .completed else {
            return .failed(DomainError(VPErrorCode.providerProcessExited, ["driver": "zcode", "status": String(code)]))
        }
        return .completed
    }
}
