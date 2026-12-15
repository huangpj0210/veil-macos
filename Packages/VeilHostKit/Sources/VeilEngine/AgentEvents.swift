import Foundation

/// The provider-agnostic vocabulary every adapter translates its native
/// protocol into. Adapters never touch engine state directly.
public enum AgentEvent: Sendable, Equatable {
    case sessionReady(nativeSessionID: String)
    case turnStarted(nativeTurnID: String?)
    case itemStarted(AgentItem)
    case itemUpdated(AgentItem)
    case itemCompleted(AgentItem)
    /// A text increment; creates the item if the agent never announced it.
    case textDelta(nativeItemID: String, kind: ItemKind, text: String)
    /// Live command output increment (THR-02, §6.4); bypasses the event store.
    case commandOutputDelta(nativeItemID: String, chunk: String)
    case planUpdated(PlanDetails)
    case requestOpened(AgentRequest)
    /// Only emitted after matching the agent's acknowledgement to our own write.
    case decisionConfirmed(RequestID)
    /// The agent withdrew a pending request (e.g. it was answered elsewhere).
    case requestWithdrawn(nativeRequestID: String)
    case usageUpdated(Usage)
    /// Native session occupancy (THR-14). Nil invalidates it at a reset boundary.
    case contextUpdated(ContextUsage?)
    /// The agent's own model list, as it published it (ACP `session/new`,
    /// Codex `model/list`); it replaces the instance's catalog.
    case modelsPublished([ModelInfo])
    /// A thread's live configuration describes only some models. Its current
    /// model and effort are thread choices, not changes to account defaults.
    case modelOptionsObserved([ModelInfo])
    /// Native slash commands and built-in skills advertised by this instance.
    case slashCommandsPublished([SlashCommandInfo])
    case turnCompleted(TurnOutcome)
    case sessionExited(DomainError?)
}

public struct AgentEventEnvelope: Sendable, Equatable {
    public var threadID: ThreadID
    public var sessionID: SessionID
    public var turnID: TurnID?
    public var event: AgentEvent

    public init(threadID: ThreadID, sessionID: SessionID, turnID: TurnID?, event: AgentEvent) {
        self.threadID = threadID
        self.sessionID = sessionID
        self.turnID = turnID
        self.event = event
    }
}

public struct AgentItem: Sendable, Equatable {
    public var nativeID: String
    public var kind: ItemKind
    public var status: ItemStatus
    /// Full text when the agent provides it (replaces accumulated deltas).
    public var text: String?
    public var command: CommandDetails?
    /// Ephemeral full command output carried on completion to persist to blobs (§6.4); never stored in ItemRecord.
    public var commandFullOutput: String? = nil
    public var fileChanges: [FileChangeRecord]?
    public var toolCall: ToolCallDetails?
    /// Only the changed native child content. Unlike the small preview this
    /// is persisted separately and read on demand through item.body.
    public var subagentContext: [SubagentContent] = []
    public var plan: PlanDetails?
    public var error: DomainError?

    public init(nativeID: String, kind: ItemKind, status: ItemStatus = .inProgress, text: String? = nil,
                command: CommandDetails? = nil, commandFullOutput: String? = nil, fileChanges: [FileChangeRecord]? = nil,
                toolCall: ToolCallDetails? = nil, plan: PlanDetails? = nil, error: DomainError? = nil) {
        self.nativeID = nativeID
        self.kind = kind
        self.status = status
        self.text = text
        self.command = command
        self.commandFullOutput = commandFullOutput
        self.fileChanges = fileChanges
        self.toolCall = toolCall
        self.plan = plan
        self.error = error
    }
}

public struct AgentRequest: Sendable, Equatable {
    public var nativeID: String
    public var kind: RequestKind
    public var nativeItemID: String?
    public var command: String?
    public var cwd: String?
    public var reason: String?
    public var paths: [String]
    /// Native decision options, passed through unchanged. Empty means the
    /// adapter maps the standard decisions itself.
    public var options: [DecisionOption]
    public var questions: [QuestionRecord]
    public var sourceLabel: String?
    public var autoApproveAfterGuardrails: Bool
    public var threadReadScope: ThreadReadScope?
    public var builtinVeilMCP: Bool
    public var stageReportApproval: Bool

    public init(nativeID: String, kind: RequestKind, nativeItemID: String? = nil, command: String? = nil, cwd: String? = nil,
                reason: String? = nil, paths: [String] = [], options: [DecisionOption] = [], questions: [QuestionRecord] = [],
                sourceLabel: String? = nil, autoApproveAfterGuardrails: Bool = false, builtinVeilMCP: Bool = false,
                stageReportApproval: Bool = false) {
        self.nativeID = nativeID
        self.kind = kind
        self.nativeItemID = nativeItemID
        self.command = command
        self.cwd = cwd
        self.reason = reason
        self.paths = paths
        self.options = options
        self.questions = questions
        self.sourceLabel = sourceLabel
        self.autoApproveAfterGuardrails = autoApproveAfterGuardrails
        self.builtinVeilMCP = builtinVeilMCP
        self.stageReportApproval = stageReportApproval
    }
}

public enum TurnOutcome: Sendable, Equatable {
    case completed
    case interrupted
    case failed(DomainError)
    case limited(resetAt: Date?)
}
