import Foundation
@testable import VeilEngine

/// A small harness that drives the pure decider like the processor does.
struct Harness {
    var state: EngineState
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var outbox: [OutboxEntry] = []
    var events: [EventPayload] = []
    let codex = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bd")
    let kiro = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0be")

    init(globalConcurrency: Int = 8, perProject: Int = 4, codexState: ProviderSetupState = .ready) {
        state = EngineState(config: EngineConfig(worktreesRoot: "/Users/me/.veil/worktrees", scratchRoot: "/Users/me/.veil/scratch",
                                                 globalConcurrency: globalConcurrency, perProjectConcurrency: perProject),
                            bootID: "boot-1")
        var steerable = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .fullAccess])
        steerable.steer = true
        steerable.resume = true
        state.instances[codex] = InstanceRecord(id: codex, driver: "codex", authMode: .vendorCLI, state: codexState, capabilities: steerable,
                                                models: [ModelInfo(id: "gpt-5", isDefault: true)])
        state.instances[kiro] = InstanceRecord(id: kiro, driver: "kiro", authMode: .vendorCLI, state: .ready,
                                               capabilities: Capabilities(permissionModes: [.supervised, .fullAccess]), models: [])
    }

    @discardableResult
    mutating func run(_ command: Command, origin: Origin = .local, id: CommandID? = nil) throws -> Decision {
        clock = clock.addingTimeInterval(1)
        let envelope = CommandEnvelope(id: id ?? CommandID.make(), origin: origin, issuedAt: clock, command: command)
        let decision = try Decider.decide(envelope, state: state)
        state = decision.state
        outbox.append(contentsOf: decision.outbox)
        events.append(contentsOf: decision.events)
        return decision
    }

    mutating func addProject(git: Bool = true, path: String = "/Users/me/src/app") throws -> ProjectID {
        let decision = try run(.addProject(rootPath: path, name: (path as NSString).lastPathComponent,
                                           git: GitInfo(isRepository: git, defaultBranch: git ? "main" : nil, currentBranch: git ? "main" : nil)))
        guard case let .project(id, _) = decision.result else { fatalError("no project") }
        return id
    }

    mutating func createThread(project: ProjectID?, mode: WorkspaceMode = .main, message: String? = "Fix the login bug",
                               instance: InstanceID? = nil) throws -> (ThreadID, TurnID?) {
        let decision = try run(.createThread(NewThread(projectID: project, workspaceMode: mode, selection: ModelSelection(instance: instance ?? codex),
                                                       initialMessage: message.map { MessageInput(text: $0) })))
        guard case let .thread(thread, turn) = decision.result else { fatalError("no thread") }
        return (thread, turn)
    }

    func session(of turn: TurnID) -> SessionID { state.turns[turn]!.sessionID! }

    mutating func agent(_ thread: ThreadID, _ turn: TurnID, _ events: AgentEvent...) throws {
        let session = session(of: turn)
        try run(.agentEvents(events.map { AgentEventEnvelope(threadID: thread, sessionID: session, turnID: turn, event: $0) }), origin: .system)
    }

    mutating func takeOutbox() -> [Effect] {
        defer { outbox.removeAll() }
        return outbox.map(\.effect)
    }

    func thread(_ id: ThreadID) -> ThreadRecord { state.threads[id]! }
    func turn(_ id: TurnID) -> TurnRecord { state.turns[id]! }
}

extension Effect {
    var name: String {
        switch self {
        case .summarize: "summarize"
        case .generateTitle: "generateTitle"
        case .taskDelivered: "taskDelivered"
        case .verifyPipeline: "verifyPipeline"
        case .prepareWorkspace: "prepareWorkspace"
        case let .captureCheckpoint(effect): "checkpoint.\(effect.phase.rawValue)"
        case .preserveWorktreeRecovery: "preserveWorktreeRecovery"
        case .startTurn: "startTurn"
        case .steerTurn: "steerTurn"
        case .interruptTurn: "interruptTurn"
        case .deliverDecision: "deliverDecision"
        case .setRuntimeMode: "setRuntimeMode"
        case .closeSession: "closeSession"
        }
    }
}
