import Foundation

/// Who issued a command. Authorization by device scope happens in the RPC
/// gateway; domain rules (e.g. signatures for remote high-risk approvals)
/// are enforced in `decide`.
public enum Origin: Codable, Sendable, Equatable {
    /// The Mac app or the `veil` CLI over the local socket.
    case local
    /// A paired device over the secure channel.
    case device(DeviceID)
    /// A thread's agent via the host MCP tools.
    case agent(ThreadID)
    /// Timers, effect results, recovery.
    case system

    var deviceID: DeviceID? { if case let .device(id) = self { id } else { nil } }
}

public struct AttachmentRef: Codable, Sendable, Equatable {
    public var blobID: String
    public var fileName: String
    public var mediaType: String
    public var byteSize: UInt64
    /// Absolute path on the host the agent reads: the stored blob, or a file
    /// referenced in place. Resolved and checked by the host before `decide`.
    public var path: String?

    public init(blobID: String, fileName: String, mediaType: String, byteSize: UInt64, path: String? = nil) {
        self.blobID = blobID
        self.fileName = fileName
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.path = path
    }

    public var isImage: Bool { mediaType.hasPrefix("image/") }
}

public struct MessageInput: Codable, Sendable, Equatable {
    public var clientMessageID: String?
    public var text: String
    public var attachments: [AttachmentRef]
    /// Threads referenced with `@thread` (THR-04): the agent gets a compact
    /// brief on each of them ahead of this message.
    public var threadRefs: [ThreadID]

    public init(text: String, clientMessageID: String? = nil, attachments: [AttachmentRef] = [], threadRefs: [ThreadID] = []) {
        self.text = text
        self.clientMessageID = clientMessageID
        self.attachments = attachments
        self.threadRefs = threadRefs
    }
}

public enum Delivery: String, Codable, Sendable { case queue, steer }

public struct NewThread: Sendable, Equatable {
    public var projectID: ProjectID?
    public var title: String?
    public var workMode: WorkMode
    public var workspaceMode: WorkspaceMode
    public var selection: ModelSelection
    public var runtimeMode: RuntimeMode
    public var initialMessage: MessageInput?
    public var forkedFromThreadID: ThreadID?
    public var forkedUpToOrdinal: UInt64?

    public init(projectID: ProjectID?, title: String? = nil, workMode: WorkMode = .direct, workspaceMode: WorkspaceMode,
                selection: ModelSelection, runtimeMode: RuntimeMode = .autoAcceptEdits, initialMessage: MessageInput? = nil,
                forkedFromThreadID: ThreadID? = nil, forkedUpToOrdinal: UInt64? = nil) {
        self.projectID = projectID
        self.title = title
        self.workMode = workMode
        self.workspaceMode = workspaceMode
        self.selection = selection
        self.runtimeMode = runtimeMode
        self.initialMessage = initialMessage
        self.forkedFromThreadID = forkedFromThreadID
        self.forkedUpToOrdinal = forkedUpToOrdinal
    }
}

public enum CheckpointPhase: String, Codable, Sendable { case before, after }

public struct PreparedWorkspace: Sendable, Equatable {
    public var path: String
    public var branch: String?
    public var isGit: Bool
    public var baseCheckpoint: String?

    public init(path: String, branch: String?, isGit: Bool, baseCheckpoint: String?) {
        self.path = path
        self.branch = branch
        self.isGit = isGit
        self.baseCheckpoint = baseCheckpoint
    }
}

public enum Command: Sendable {
    // Client intents.
    case addProject(rootPath: String, name: String, git: GitInfo, guardrails: GuardrailPolicy? = nil, defaults: ProjectDefaults? = nil)
    case updateProject(id: ProjectID, name: String?)
    case deleteProject(id: ProjectID)
    case createThread(NewThread)
    case sendMessage(threadID: ThreadID, message: MessageInput, delivery: Delivery, route: ModelSelection?)
    case interruptTurn(threadID: ThreadID)
    case cancelQueuedTurn(threadID: ThreadID, turnID: TurnID, steer: Bool)
    case respondToRequest(requestID: RequestID, decision: RequestDecision, signatureVerified: Bool)
    case setLifecycle(threadID: ThreadID, lifecycle: ThreadLifecycle?, pinned: Bool?)
    case setSelection(threadID: ThreadID, selection: ModelSelection?, runtimeMode: RuntimeMode?, workMode: WorkMode?)
    /// The user looked at the latest turn's changes (§5.11).
    case markReviewed(threadID: ThreadID)
    /// Turns a scratch thread's folder into a project, in place (HOST-03).
    case promoteScratch(threadID: ThreadID, name: String, git: GitInfo, defaults: ProjectDefaults? = nil)

    /// Host settings (OPS-01): how many turns may run at once (MA-01).
    case updateLimits(globalConcurrency: Int, perProjectConcurrency: Int)
    /// Host settings (I18N-08): preferred agent reply language.
    case updateReplyLanguage(ReplyLanguagePreference)
    /// Atomic host settings update (OPS-01).
    case updateHostSettings(globalConcurrency: Int?, perProjectConcurrency: Int?, replyLanguage: ReplyLanguagePreference?)
    /// Loaded declarative command guardrails (APR-04).
    case updateGuardrails(global: GuardrailPolicy?, projects: [ProjectID: GuardrailPolicy?])
    /// Loaded declarative project defaults from `.veil/project.json` (THR-01).
    case updateProjectDefaults(projects: [ProjectID: ProjectDefaults?])

    // System.
    case recoverAfterRestart
    case upsertInstances([InstanceRecord])
    case updateInstances([InstanceRecord])
    case createInstance(driver: String, displayName: String?)
    case updateInstance(id: InstanceID, displayName: String??, isDefault: Bool?, preferences: InstancePreferences? = nil)
    case setInstanceAuthMode(id: InstanceID, authMode: AuthMode)
    case deleteInstance(id: InstanceID)
    case environmentRevisions([InstanceID: UInt64])
    case reapIdleSessions(activeCutoff: Date, parkedCutoff: Date)

    // Effect results.
    case workspacePrepared(threadID: ThreadID, result: Result<PreparedWorkspace, DomainError>)
    case worktreeRecoveryPreserved(threadID: ThreadID, ref: String?)
    case checkpointCaptured(threadID: ThreadID, turnID: TurnID, phase: CheckpointPhase, ref: String?, stats: ChangeStats?, turnStats: ChangeStats? = nil,
                           branch: String? = nil, head: String? = nil)
    case updateLiveChangeStats(threadID: ThreadID, turnID: TurnID, stats: ChangeStats)
    case attributeChangedPaths(threadID: ThreadID, turnID: TurnID, paths: [String])
    /// A prompt can be rejected before the event pump delivers sessionReady.
    case turnStartFailed(turnID: TurnID, error: DomainError, sessionIsLive: Bool = false)
    /// The handoff for an agent switch went out with the turn (§8.3): what it
    /// carried, as notice arguments, and its full text for the timeline.
    case handoffDelivered(itemID: ItemID, manifest: [String: String], text: String)
    case effectCompleted

    // Agent activity, coalesced into batches by the session layer (§6.4).
    case agentEvents([AgentEventEnvelope])

    /// Browser task-space control (design §4.5.10).
    case browser(BrowserCommand)
    /// Host-owned approval request (e.g. one-shot secret execution).
    case openHostRequest(threadID: ThreadID, nativeID: String, kind: RequestKind, command: String?, cwd: String?, reason: String?, paths: [String])
    /// Records a completed provider + optional checkpoint rollback (THR-07).
    case recordRollback(threadID: ThreadID, targetTurnID: TurnID, restoredCheckpoint: String?, safetyCheckpoint: String?, rolledBackTurns: Int = 0)

    struct References {
        var turns: [TurnID] = []
        var requests: [RequestID] = []
        var threadTurnsFrom: [(threadID: ThreadID, fromTurnID: TurnID)] = []
    }

    /// Entities a command refers to, so the processor can load cold records
    /// before the pure `decide` runs.
    var references: References {
        switch self {
        case let .respondToRequest(requestID, _, _): References(requests: [requestID])
        case let .cancelQueuedTurn(_, turnID, _): References(turns: [turnID])
        case let .checkpointCaptured(_, turnID, _, _, _, _, _, _), let .turnStartFailed(turnID, _, _),
             let .updateLiveChangeStats(_, turnID, _), let .attributeChangedPaths(_, turnID, _): References(turns: [turnID])
        case let .agentEvents(batch): References(turns: batch.compactMap(\.turnID))
        case let .recordRollback(threadID, targetTurnID, _, _, _):
            References(turns: [targetTurnID], threadTurnsFrom: [(threadID, targetTurnID)])
        default: References()
        }
    }
}

public struct CommandEnvelope: Sendable {
    /// Idempotency key, generated by the submitter.
    public let id: CommandID
    public let origin: Origin
    /// Host clock at submission. `decide` uses it as "now", so it stays pure.
    public let issuedAt: Date
    public let command: Command
    /// The outbox entry this command reports on; deleted in the same transaction.
    public let completesEffect: EffectID?

    public init(id: CommandID, origin: Origin, issuedAt: Date, command: Command, completesEffect: EffectID? = nil) {
        self.id = id
        self.origin = origin
        self.issuedAt = issuedAt
        self.command = command
        self.completesEffect = completesEffect
    }
}

public enum CommandResult: Codable, Sendable, Equatable {
    case none
    case project(ProjectID, alreadyExisted: Bool)
    case thread(ThreadID, turn: TurnID?)
    case sent(turn: TurnID, item: ItemID, queued: Bool)
    case request(RequestID)
    case instance(InstanceID)
    case rolledBack(restoredCheckpoint: String?, safetyCheckpoint: String?, rolledBackTurns: Int)
}

/// "The intent is committed" — not "the agent finished" (§6.2).
public struct CommandReceipt: Codable, Sendable, Equatable {
    public let commandID: CommandID
    public let seq: UInt64
    public let result: CommandResult
}
