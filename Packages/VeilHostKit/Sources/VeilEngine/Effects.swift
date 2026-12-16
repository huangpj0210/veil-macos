import Foundation

public struct TurnInput: Codable, Sendable, Equatable {
    public var itemID: ItemID
    public var text: String
    public var attachments: [AttachmentRef]
    /// Set on the background block carried over from another agent (§8.3):
    /// the driver it came from. It is context, never the user's request.
    public var handoffFrom: String?
    /// Threads the user referenced on this message (THR-04); the executor
    /// expands them into brief blocks ahead of it.
    public var threadRefs: [ThreadID]

    public init(itemID: ItemID, text: String, attachments: [AttachmentRef] = [], handoffFrom: String? = nil, threadRefs: [ThreadID] = []) {
        self.itemID = itemID
        self.text = text
        self.attachments = attachments
        self.handoffFrom = handoffFrom
        self.threadRefs = threadRefs
    }
}

/// What a turn on another agent must be told first (MA-21, MA-22): the
/// timeline it has not seen, between two ordinals.
public struct HandoffSpec: Codable, Sendable, Equatable {
    /// The agent-switch item that records what was carried.
    public var itemID: ItemID
    /// The target already saw everything up to here; 0 for a fresh session.
    public var afterOrdinal: UInt64
    /// Queued messages may precede the previous turn's final output.
    public var afterTurnOrdinal: UInt32?
    /// Exclusive timeline snapshot boundary when this turn actually starts.
    public var beforeOrdinal: UInt64
    public var fromDriver: String
    public var toDriver: String
    /// A parked session of the target picked up again: only what it missed.
    public var resumed: Bool
    /// When set, material is read from another thread (e.g. a forked parent).
    public var sourceThreadID: ThreadID? = nil

    public init(itemID: ItemID, afterOrdinal: UInt64, beforeOrdinal: UInt64, fromDriver: String, toDriver: String, resumed: Bool,
                afterTurnOrdinal: UInt32? = nil, sourceThreadID: ThreadID? = nil) {
        self.afterTurnOrdinal = afterTurnOrdinal
        self.itemID = itemID
        self.afterOrdinal = afterOrdinal
        self.beforeOrdinal = beforeOrdinal
        self.fromDriver = fromDriver
        self.toDriver = toDriver
        self.resumed = resumed
        self.sourceThreadID = sourceThreadID
    }
}

public struct StartTurnEffect: Codable, Sendable, Equatable {
    public var threadID: ThreadID
    public var turnID: TurnID
    public var sessionID: SessionID
    public var instanceID: InstanceID
    public var driver: String
    public var selection: ModelSelection
    public var runtimeMode: RuntimeMode
    public var workspacePath: String
    /// Set when the session already has a native identity to resume.
    public var resumeNativeSessionID: String?
    public var input: [TurnInput]
    /// The thread moved to this agent: build and deliver a handoff first.
    public var handoff: HandoffSpec? = nil
    /// Host instructions for the session, for agents with a native channel
    /// (§7.2): workspace rules now, orchestration and reply language later.
    public var systemInstructions: String? = nil
    /// A compaction turn: the session compacts instead of starting a normal turn.
    public var compaction = false
    /// Owning project ID (nil for scratch threads), used for per-project MCP/Skill overrides.
    public var readOnlyRole: Bool?
    public var stageReport: Bool?
    public var projectID: ProjectID? = nil
    /// The team member this turn belongs to (MA-50). The host reads the
    /// member's instructions and notes when it performs the effect.
    public var member: MemberRef? = nil

    public init(threadID: ThreadID, turnID: TurnID, sessionID: SessionID, instanceID: InstanceID, driver: String,
                selection: ModelSelection, runtimeMode: RuntimeMode, workspacePath: String,
                resumeNativeSessionID: String? = nil, input: [TurnInput], handoff: HandoffSpec? = nil,
                systemInstructions: String? = nil, compaction: Bool = false, projectID: ProjectID? = nil) {
        self.threadID = threadID
        self.turnID = turnID
        self.sessionID = sessionID
        self.instanceID = instanceID
        self.driver = driver
        self.selection = selection
        self.runtimeMode = runtimeMode
        self.workspacePath = workspacePath
        self.resumeNativeSessionID = resumeNativeSessionID
        self.input = input
        self.handoff = handoff
        self.systemInstructions = systemInstructions
        self.compaction = compaction
        self.projectID = projectID
    }
}

public struct PrepareWorkspaceEffect: Codable, Sendable, Equatable {
    public var threadID: ThreadID
    public var mode: WorkspaceMode
    public var parentPath: String?
    public var projectRoot: String?
    /// Target directory for a worktree or a scratch workspace.
    public var path: String?
    public var branch: String?
    public var baseBranch: String? = nil
    public var restoreHead: String?
    public var canonicalPath: String?
}

public struct CaptureCheckpointEffect: Codable, Sendable, Equatable {
    public var threadID: ThreadID
    public var turnID: TurnID
    public var phase: CheckpointPhase
    public var workspacePath: String
    public var ref: String
    public var parent: String?
    /// Checkpoint the change statistics are computed against (the thread's base).
    public var statsBase: String?
    /// The turn's own before-checkpoint, for the turn's change statistics.
    public var turnBase: String? = nil
    /// HEAD before the turn started, plus attribution context for `.after`.
    public var headBefore: String? = nil
    public var driver: String? = nil
    public var model: String? = nil
    public var promptItemID: ItemID? = nil
}

public struct PreserveWorktreeRecoveryEffect: Codable, Sendable, Equatable {
    public var threadID: ThreadID
    public var workspacePath: String
    public var ref: String

    public init(threadID: ThreadID, workspacePath: String, ref: String) {
        self.threadID = threadID
        self.workspacePath = workspacePath
        self.ref = ref
    }
}

public enum Effect: Codable, Sendable, Equatable {
    case prepareWorkspace(PrepareWorkspaceEffect)
    case captureCheckpoint(CaptureCheckpointEffect)
    case verifyPipeline(ThreadID, ItemID)
    case summarize(ThreadID, TurnID)
    case generateTitle(threadID: ThreadID, taskID: TaskID?, prompt: String)
    case taskDelivered(taskID: TaskID, deliveryID: TaskDeliveryID)
    case preserveWorktreeRecovery(PreserveWorktreeRecoveryEffect)
    case startTurn(StartTurnEffect)
    case steerTurn(sessionID: SessionID, turnID: TurnID, input: TurnInput)
    case interruptTurn(threadID: ThreadID, sessionID: SessionID, turnID: TurnID)
    case deliverDecision(sessionID: SessionID, requestID: RequestID, nativeRequestID: String, kind: RequestKind, decision: RequestDecision)
    case setRuntimeMode(sessionID: SessionID, runtimeMode: RuntimeMode)
    case closeSession(sessionID: SessionID)

    /// Effects that only make sense for a live agent process. They are dropped,
    /// not replayed, after a host restart (§6.2).
    public var isProcessBound: Bool {
        switch self {
        case .summarize, .generateTitle, .taskDelivered, .verifyPipeline, .startTurn, .steerTurn, .interruptTurn, .deliverDecision, .setRuntimeMode, .closeSession: true
        case .prepareWorkspace, .captureCheckpoint, .preserveWorktreeRecovery: false
        }
    }
}

public struct OutboxEntry: Codable, Sendable, Equatable {
    public let id: EffectID
    /// Effects in the same lane run in order; lanes run in parallel.
    public let lane: String
    public let effect: Effect
    public let bootID: String
    public let createdAt: Date
}
