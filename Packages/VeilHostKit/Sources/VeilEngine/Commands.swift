import Foundation

/// Who issued a command. Only local processes reach the VP socket (§12.2);
/// domain rules such as "a child may not exceed its parent" live in `decide`.
public enum Origin: Codable, Sendable, Equatable {
    /// The Mac app or the `veil` CLI over the local socket.
    case local
    /// A thread's agent via the host MCP tools.
    case agent(ThreadID)
    /// Timers, effect results, recovery.
    case system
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
    /// Internal messages carry a localized timeline notice, never a spoofed user bubble.
    var notice: NoticeRecord?
    public var orchestrationPrompt: String?
    public var role: RoleAssignment?
    /// Why a team chat turn starts (MA-56). The host sets it for the timeline.
    public var cause: TurnCause?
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

/// Transcript rows carry no provider instructions, delivery mode or runnable work.
public struct ImportedMessage: Sendable, Equatable {
    public enum Speaker: Sendable { case user, assistant }
    public let speaker: Speaker
    public let text: String

    public init(speaker: Speaker, text: String) {
        self.speaker = speaker
        self.text = text
    }
}

public struct NewThread: Sendable, Equatable {
    public var importedHistory: [ImportedMessage] = []
    public var projectID: ProjectID?
    public var title: String?
    public var workMode: WorkMode
    public var workspaceMode: WorkspaceMode
    public var baseBranch: String? = nil
    public var selection: ModelSelection
    public var runtimeMode: RuntimeMode
    public var initialMessage: MessageInput?
    public var initialRoute: ModelSelection?
    public var sideChatParent: ThreadID?
    public var orchestrationPrompt: String?
    public var delegation: Delegation?
    public var forkedFromThreadID: ThreadID?
    public var forkedUpToOrdinal: UInt64?
    /// A team chat (MA-50). Its first message, if any, names the member who answers.
    public var chat: ChatBinding?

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
    indirect case syncHistory(HistoryMutation)
    case renameThread(threadID: ThreadID, title: String)
    /// Engineering tasks (doc 06 §6.1).
    case task(TaskCommand)
    case titleReady(threadID: ThreadID, taskID: TaskID?, title: String)
    case resumeAfterRestart(ThreadID, TurnID, String)
    case summaryReady(ThreadID, TurnID, title: String?, summary: String?)
    case integrationResult(ThreadID, step: String, conflicts: [String])
    case startPipeline(ThreadID, PipelineRun)
    case stageReport(ThreadID, SessionID, PipelineReport)
    case pipelineTerminal(ThreadID, ItemID, String)
    case pipelineVerified(ThreadID, ItemID, Int32?)
    case delegate(NewThread, maxDepth: Int, maxFanout: Int)
    case configureOrchestration(ThreadID, WorkMode, ModelSelection?, String?)
    /// Team chats (MA-50).
    case chat(ChatCommand)
    case sendMessage(threadID: ThreadID, message: MessageInput, delivery: Delivery, route: ModelSelection?)
    case interruptTurn(threadID: ThreadID)
    case cancelQueuedTurn(threadID: ThreadID, turnID: TurnID, steer: Bool)
    case respondToRequest(requestID: RequestID, decision: RequestDecision)
    case setLifecycle(threadID: ThreadID, lifecycle: ThreadLifecycle?, pinned: Bool?)
    case setSelection(threadID: ThreadID, selection: ModelSelection?, runtimeMode: RuntimeMode?, workMode: WorkMode?)
    case setResumeAfterReset(threadID: ThreadID, enabled: Bool)
    /// Dismiss only the interruption caused by a host restart.
    case dismissRestartInterruption(threadID: ThreadID)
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
    case setInstanceAuthMode(id: InstanceID, authMode: AuthMode, cloudProvider: String? = nil)
    case deleteInstance(id: InstanceID)
    case environmentRevisions([InstanceID: UInt64])
    case checkDelegationBudgets
    case triggerDueResetResumes
    case reapIdleSessions(activeCutoff: Date, parkedCutoff: Date)
    case evaluateIdleCompactions(idleThreshold: TimeInterval = 300)

    // Effect results.
    case beginWorktreeCleanup(threadID: ThreadID, workspace: WorkspaceState, path: String, head: String)
    case finishWorktreeCleanup(threadID: ThreadID, removed: Bool)
    case workspacePrepared(threadID: ThreadID, result: Result<PreparedWorkspace, DomainError>)
    case workspaceAccessFailed(threadID: ThreadID, turnID: TurnID, error: DomainError)
    case workspaceCheckpointFailed(threadID: ThreadID, turnID: TurnID, error: DomainError)
    case worktreeRecoveryPreserved(threadID: ThreadID, ref: String?)
    case checkpointCaptured(threadID: ThreadID, turnID: TurnID, phase: CheckpointPhase, ref: String?, stats: ChangeStats?, turnStats: ChangeStats? = nil,
                           branch: String? = nil, head: String? = nil, changedPaths: [String]? = nil)
    case updateLiveChangeStats(threadID: ThreadID, turnID: TurnID, stats: ChangeStats)
    case attributeChangedPaths(threadID: ThreadID, turnID: TurnID, paths: [String])
    /// A prompt can be rejected before the event pump delivers sessionReady.
    /// `restartInput` is set only when the stored native session could not be
    /// resumed, so none of the turn's input was sent: it is that input as the
    /// engine issued it. The session is then dropped and the turn started once
    /// more on a fresh one. Nil for every other failure, a lost session
    /// reported after the open included.
    case turnStartFailed(turnID: TurnID, error: DomainError, sessionIsLive: Bool = false, restartInput: [TurnInput]? = nil)
    /// The handoff for an agent switch went out with the turn (§8.3): what it
    /// carried, as notice arguments, and its full text for the timeline.
    case handoffDelivered(itemID: ItemID, manifest: [String: String], text: String)
    case decisionDelivered(requestID: RequestID, delivery: DecisionDelivery)
    case effectCompleted

    // Agent activity, coalesced into batches by the session layer (§6.4).
    case agentEvents([AgentEventEnvelope])

    /// Browser task-space control (design §4.5.10).
    case browser(BrowserCommand)
    /// Records mobile/simulator control changes for audit (APR-05).
    case recordMobileControl(threadID: ThreadID?, previous: String, outcome: String)
    /// Host-owned approval request (e.g. one-shot secret execution).
    case openHostRequest(threadID: ThreadID, nativeID: String, kind: RequestKind, command: String?, cwd: String?, reason: String?, paths: [String])
    /// Records a completed provider + optional checkpoint rollback (THR-07).
    case recordRollback(threadID: ThreadID, targetTurnID: TurnID, restoredCheckpoint: String?, safetyCheckpoint: String?, rolledBackTurns: Int = 0)

    struct References {
        var turns: [TurnID] = []
        var requests: [RequestID] = []
        var items: [ItemID] = []
        var tasks: [TaskID] = []
        var tasksByThread: [ThreadID] = []
        var threadTurnsFrom: [(threadID: ThreadID, fromTurnID: TurnID)] = []
    }

    /// Entities a command refers to, so the processor can load cold records
    /// before the pure `decide` runs.
    var references: References {
        switch self {
        case let .respondToRequest(requestID, _), let .decisionDelivered(requestID, _): References(requests: [requestID])
        case let .cancelQueuedTurn(threadID, turnID, _): References(turns: [turnID], tasksByThread: [threadID])
        case let .chat(.proposalAnswer(_, itemID, _, _)), let .handoffDelivered(itemID, _, _): References(items: [itemID])
        case let .checkpointCaptured(threadID, turnID, _, _, _, _, _, _, _), let .workspaceAccessFailed(threadID, turnID, _),
             let .workspaceCheckpointFailed(threadID, turnID, _), let .updateLiveChangeStats(threadID, turnID, _),
             let .attributeChangedPaths(threadID, turnID, _):
            References(turns: [turnID], tasksByThread: [threadID])
        case let .turnStartFailed(turnID, _, _, _): References(turns: [turnID])
        case let .agentEvents(batch):
            References(turns: batch.compactMap(\.turnID), requests: batch.compactMap {
                if case let .decisionConfirmed(id) = $0.event { return id }
                return nil
            })
        case let .recordRollback(threadID, targetTurnID, _, _, _):
            References(turns: [targetTurnID], tasksByThread: [threadID], threadTurnsFrom: [(threadID, targetTurnID)])
        case let .sendMessage(threadID, _, _, _), let .interruptTurn(threadID),
             let .setLifecycle(threadID, _, _), let .setSelection(threadID, _, _, _),
             let .renameThread(threadID, _), let .promoteScratch(threadID, _, _, _):
            References(tasksByThread: [threadID])
        case let .titleReady(threadID, taskID, _):
            References(tasks: taskID.map { [$0] } ?? [], tasksByThread: [threadID])
        case let .task(cmd):
            switch cmd {
            case let .create(spec, _):
                References(tasks: spec.parentTaskID.map { [$0] } ?? [], tasksByThread: spec.trackThreadID.map { [$0] } ?? [])
            case let .start(taskID, _, _), let .update(taskID, _, _, _, _, _, _, _, _),
                 let .deliver(taskID, _, _, _, _, _, _, _), let .enrichDelivery(taskID, _, _, _, _, _),
                 let .review(taskID, _, _, _, _), let .cancel(taskID), let .reopen(taskID),
                 let .untrack(taskID), let .archive(taskID), let .recordVerification(taskID, _, _),
                 let .recordIntegration(taskID, _, _, _):
                References(tasks: [taskID])
            case .clearDeletedMember:
                References()
            }
        default: References()
        }
    }
}

public struct CommandEnvelope: Sendable {
    /// Idempotency key, generated by the submitter.
    public let id: CommandID
    public let origin: Origin
    /// Describes the local UI for audit only. Never used for authorization.
    public let entryPoint: LocalEntryPoint
    /// Host clock at submission. `decide` uses it as "now", so it stays pure.
    public let issuedAt: Date
    public let command: Command
    /// The outbox entry this command reports on; deleted in the same transaction.
    public let completesEffect: EffectID?

    public init(id: CommandID, origin: Origin, issuedAt: Date, command: Command, completesEffect: EffectID? = nil, entryPoint: LocalEntryPoint = .local) {
        self.id = id
        self.origin = origin
        self.entryPoint = entryPoint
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
    case task(TaskID, thread: ThreadID?, alreadyApplied: Bool)
}

/// "The intent is committed" — not "the agent finished" (§6.2).
public struct CommandReceipt: Codable, Sendable, Equatable {
    public let commandID: CommandID
    public let seq: UInt64
    public let result: CommandResult
}
