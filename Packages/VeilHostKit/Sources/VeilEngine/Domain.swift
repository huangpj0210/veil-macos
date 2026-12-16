import Foundation

public enum RuntimeMode: String, Codable, Sendable, CaseIterable, Comparable {
    case supervised, autoAcceptEdits, auto, fullAccess

    var rank: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

public enum WorkMode: String, Codable, Sendable { case direct, orchestrated }
public enum WorkspaceMode: String, Codable, Sendable { case main, worktree, scratch }
public enum ProjectStatus: String, Codable, Sendable { case inspecting, ready, unavailable }

public enum ThreadLifecycle: String, Codable, Sendable { case active, done, later, archived }

public enum ThreadStatus: String, Codable, Sendable {
    case idle, queued, preparing, starting, running
    case waitingApproval, waitingAnswer, waitingGate
    case failed, limited, cannotRun, waitingHandback, interrupted
}

public enum ThreadGroup: String, Codable, Sendable { case pinned, needsYou, inProgress, done, later, archived }

public enum TurnStatus: String, Codable, Sendable {
    case queued, starting, running, waitingRequest, completed, interrupted, failed, limited

    public var isTerminal: Bool {
        switch self {
        case .completed, .interrupted, .failed, .limited: true
        case .queued, .starting, .running, .waitingRequest: false
        }
    }

    /// Started and not yet finished: holds a concurrency slot.
    public var isActive: Bool { self == .starting || self == .running || self == .waitingRequest }
}

public enum ItemKind: String, Codable, Sendable {
    case userMessage, assistantMessage, reasoning, command, fileChange, toolCall, plan, webSearch, notice, error, agentSwitch
}

public enum ItemStatus: String, Codable, Sendable { case inProgress, completed, failed, declined, interrupted }

public enum RequestKind: String, Codable, Sendable {
    case commandApproval, fileChangeApproval, permissionApproval, mcpElicitation, question, gate, switchSuggestion, browserHandoff
    /// BRW-07: the agent asked for a site outside loopback and the declared ones.
    case browserSite
    /// §4.5.9: a page asked for a permission (location, camera…) the project did not declare.
    case browserPermission
    /// SRF-08: first agent use of a hosted browser or device in this project.
    case surfaceAccess
}

public enum Risk: String, Codable, Sendable, Comparable, CaseIterable {
    case low, medium, high
    public static func < (lhs: Self, rhs: Self) -> Bool { allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)! }
}

public enum RequestStatus: String, Codable, Sendable { case open, resolved, cancelled }

public enum DecisionKind: String, Codable, Sendable { case accept, acceptForSession, decline, declineForSession, cancel, answer }

public enum ProviderSetupState: String, Codable, Sendable {
    case checking, notInstalled, installing, notLoggedIn, loggingIn, ready, updateAvailable, versionTooLow, cannotAutoUpdate, error
    /// A manifest agent with no adapter in this host build: detected only,
    /// never set up and never picked for a thread.
    case unsupported

    /// Installed, logged in and recent enough to open sessions.
    public var isRunnable: Bool { self == .ready || self == .updateAvailable || self == .cannotAutoUpdate }
}

/// Who manages an installed CLI (§7.8), which decides how Veil may update it.
public enum InstallSource: String, Codable, Sendable { case standalone, homebrew, packageManager, versionManager, unknown }

/// What a passive probe learned about the signed-in account. Never
/// credentials or tokens (§7.3 C2). Display identity fields are populated
/// only for live `provider.usage` replies and stripped before storage.
public struct AccountInfo: Codable, Sendable, Equatable {
    public enum AccountNameKind: String, Codable, Sendable { case email, username, id }

    public enum UsageLayout: String, Codable, Sendable {
        case poolMatrix, cadenceArcs, creditVault, burnPace, tieredRail, horizonTracks, structuredStack
    }

    public enum UsageAccent: String, Codable, Sendable {
        case indigo, emerald, violet, amber, cobalt, cyan, terracotta
    }

    public struct ResetCredit: Codable, Sendable, Equatable {
        public var title: String
        public var expiresAt: Date?

        public init(title: String, expiresAt: Date? = nil) {
            self.title = title
            self.expiresAt = expiresAt
        }
    }

    public struct ResetCredits: Codable, Sendable, Equatable {
        public var availableCount: Int
        public var items: [ResetCredit]

        public init(availableCount: Int, items: [ResetCredit] = []) {
            self.availableCount = availableCount
            self.items = items
        }
    }

    /// One usage limit window, e.g. "31% of the weekly limit used" (PRV-09).
    public struct UsageWindow: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case monthly, spending }
        public struct Detail: Codable, Sendable, Equatable {
            public var label: String
            public var value: String

            public init(label: String, value: String) {
                self.label = label
                self.value = value
            }
        }

        public var usedPercent: Double
        public var windowMinutes: Int?
        public var resetsAt: Date?
        public var scope: String?
        /// Calendar periods and spending caps have no fixed duration in minutes.
        public var kind: Kind?
        public var usedAmount: String?
        public var limitAmount: String?
        public var remainingAmount: String?
        public var details: [Detail]
        public var subtitle: String?
        public var isBonus: Bool

        public init(
            usedPercent: Double,
            windowMinutes: Int? = nil,
            resetsAt: Date? = nil,
            scope: String? = nil,
            kind: Kind? = nil,
            usedAmount: String? = nil,
            limitAmount: String? = nil,
            remainingAmount: String? = nil,
            details: [Detail] = [],
            subtitle: String? = nil,
            isBonus: Bool = false
        ) {
            self.usedPercent = usedPercent
            self.windowMinutes = windowMinutes
            self.resetsAt = resetsAt
            self.scope = scope
            self.kind = kind
            self.usedAmount = usedAmount
            self.limitAmount = limitAmount
            self.remainingAmount = remainingAmount
            self.details = details
            self.subtitle = subtitle
            self.isBonus = isBonus
        }
    }

    public struct CreditBalance: Codable, Sendable, Equatable {
        public var amount: String?
        public var unlimited: Bool
        public var hasCredits: Bool

        public init(amount: String?, unlimited: Bool, hasCredits: Bool) {
            self.amount = amount
            self.unlimited = unlimited
            self.hasCredits = hasCredits
        }
    }

    /// Stable code for the kind of login: "chatgpt", "api_key", "amazon_bedrock", …
    public var kind: String
    /// The agent's plan code, e.g. "plus".
    public var plan: String?
    public var usage: [UsageWindow]
    public var credits: CreditBalance?
    public var accountName: String?
    public var accountNameKind: AccountNameKind?
    public var workspaceName: String?
    public var resetCredits: ResetCredits?
    public var layout: UsageLayout?
    public var accent: UsageAccent?

    public init(
        kind: String,
        plan: String? = nil,
        usage: [UsageWindow] = [],
        credits: CreditBalance? = nil,
        accountName: String? = nil,
        accountNameKind: AccountNameKind? = nil,
        workspaceName: String? = nil,
        resetCredits: ResetCredits? = nil,
        layout: UsageLayout? = nil,
        accent: UsageAccent? = nil
    ) {
        self.kind = kind
        self.plan = plan
        self.usage = usage
        self.credits = credits
        self.accountName = accountName
        self.accountNameKind = accountNameKind
        self.workspaceName = workspaceName
        self.resetCredits = resetCredits
        self.layout = layout
        self.accent = accent
    }

    /// Strips live-only display identity and reset voucher tickets before persisting to SQLite (§7.3 C2).
    public func redactedForStorage() -> AccountInfo {
        var copy = self
        copy.accountName = nil
        copy.accountNameKind = nil
        copy.workspaceName = nil
        copy.resetCredits = nil
        return copy
    }
}

public enum AuthMode: String, Codable, Sendable { case vendorCLI, apiKey, cloudProvider, partnerOAuth }
public enum McpSupport: String, Codable, Sendable { case none, stdio, http }
public enum LoginTargetKind: String, Codable, Sendable, Equatable { case accountPlan, region, modelProvider }

public struct ModelProviderOption: Codable, Sendable, Equatable {
    public var id: String
    public var displayName: String
    public var accountLogin: Bool
    public var apiKeyEnvVar: String?

    public init(id: String, displayName: String, accountLogin: Bool = false, apiKeyEnvVar: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.accountLogin = accountLogin
        self.apiKeyEnvVar = apiKeyEnvVar
    }
}
public enum SessionBinding: String, Codable, Sendable, Equatable { case shared, perModel, perModelAndEffort }

/// A host error. Never carries localized text: a stable code, arguments for
/// the client's template and suggested recovery actions (§18.3).
public struct DomainError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public enum Recovery: Codable, Sendable, Equatable {
        case runSetup(instance: InstanceID, driver: String)
        case retry
        case openSettings(section: String)
        case doctorFix(check: String)
    }

    public var code: String
    public var args: [String: String]
    public var recovery: [Recovery]

    public init(_ code: String, _ args: [String: String] = [:], recovery: [Recovery] = []) {
        self.code = code
        self.args = args
        self.recovery = recovery
    }

    public var description: String { args.isEmpty ? code : "\(code) \(args.sorted { $0.key < $1.key })" }
}

public struct ModelSelection: Codable, Sendable, Hashable {
    public var instance: InstanceID
    /// nil means the instance's default model.
    public var model: String?
    /// Reasoning effort and similar; the value space is published by the agent.
    public var options: [String: String]

    public init(instance: InstanceID, model: String? = nil, options: [String: String] = [:]) {
        self.instance = instance
        self.model = model
        self.options = options
    }
}


/// How one unified permission mode is realized by an agent (APR-08).
/// `nativeID` is the exact provider value or control combination when one exists;
/// nil means the adapter mediates approvals without a named provider mode.
/// `fallback` is set only when the unified mode itself is not supported.
public struct RuntimeModeSupport: Codable, Sendable, Equatable {
    public var nativeID: String?
    public var nativeName: String?
    public var fallback: RuntimeMode?

    public init(nativeID: String? = nil, nativeName: String? = nil, fallback: RuntimeMode? = nil) {
        self.nativeID = nativeID
        self.nativeName = nativeName
        self.fallback = fallback
    }
}

/// What an agent natively supports (§7.3). Only declared capabilities are ever
/// offered; nothing is simulated.
public struct Capabilities: Codable, Sendable, Equatable {
    public var supervisedReadOnly: Bool?
    public var nativeCompactWindow: Bool?
    public var toolFreeGeneration: Bool?
    public var longRunningGoal: Bool?
    public var reportsCacheExpiry: Bool?
    public var permissionModes: Set<RuntimeMode>
    /// Declared native realization for supported unified modes (APR-08).
    public var modeSupport: [RuntimeMode: RuntimeModeSupport] = [:]
    public var steer = false
    public var resume = false
    public var rollback = false
    public var fork = false
    public var planMode = false
    public var modelSwitchInSession = false
    public var appAccountModelExamples: [String] = []
    public var accountLoginTargets: [String: String] = [:]
    public var nativeHistoryInjection = false
    public var systemInstructions = false
    public var structuredOutput = false
    public var imageInput = false
    public var videoInput = false
    public var mcpInlineVideoResource = false
    public var mcp: McpSupport = .none
    public var nativeSubagents = false
    public var usageReporting = false
    public var accountUsage = false
    public var compaction = false
    public var isSynthetic = false
    public var loginTargetKind: LoginTargetKind = .accountPlan
    public var apiKeyEnvVar: String? = nil
    public var cloudProviders: [String]? = nil
    public var skillCommandPrefix: String? = nil
    public var declineFeedbackInApproval = false
    public var modelProviders: [ModelProviderOption] = []

    public init(permissionModes: Set<RuntimeMode> = [.supervised]) { self.permissionModes = permissionModes }

    /// Declared support for one mode, synthesizing the standard supervised fallback.
    public func support(for mode: RuntimeMode) -> RuntimeModeSupport {
        if let declared = modeSupport[mode] { return declared }
        return RuntimeModeSupport(fallback: permissionModes.contains(mode) ? nil : .supervised)
    }

    /// The mode actually used: an unsupported saved mode falls back to supervised.
    public func effectiveMode(_ requested: RuntimeMode) -> RuntimeMode {
        if permissionModes.contains(requested) { return requested }
        let fallback = support(for: requested).fallback ?? .supervised
        return permissionModes.contains(fallback) ? fallback : .supervised
    }
}

public struct GitInfo: Codable, Sendable, Equatable {
    public var isRepository: Bool
    public var defaultBranch: String?
    public var currentBranch: String?
    public var remoteURL: String?

    public init(isRepository: Bool, defaultBranch: String? = nil, currentBranch: String? = nil, remoteURL: String? = nil) {
        self.isRepository = isRepository
        self.defaultBranch = defaultBranch
        self.currentBranch = currentBranch
        self.remoteURL = remoteURL
    }
}

public struct ProjectDefaults: Codable, Sendable, Equatable {
    public var driver: String?
    public var model: String?
    public var runtimeMode: RuntimeMode?
    public var workspaceMode: WorkspaceMode?

    public init(driver: String? = nil, model: String? = nil, runtimeMode: RuntimeMode? = nil, workspaceMode: WorkspaceMode? = nil) {
        self.driver = driver
        self.model = model
        self.runtimeMode = runtimeMode
        self.workspaceMode = workspaceMode
    }
}

public struct ProjectRecord: Codable, Sendable, Equatable {
    public var id: ProjectID
    public var name: String
    public var rootPath: String
    public var status: ProjectStatus
    public var git: GitInfo?
    public var error: DomainError?
    public var guardrails: GuardrailPolicy? = nil
    public var defaults: ProjectDefaults? = nil
    public var createdAt: Date
}

public enum WorkspaceState: Codable, Sendable, Equatable {
    /// A merged checkout can be restored when the user reopens the thread.
    case released
    case preparing
    case ready(path: String, branch: String?, isGit: Bool)
    case failed(DomainError)

    public var path: String? { if case let .ready(path, _, _) = self { path } else { nil } }
    public var isReady: Bool { if case .ready = self { true } else { false } }
}

public struct ChangeStats: Codable, Sendable, Equatable {
    public var files: Int
    public var additions: Int
    public var deletions: Int

    public init(files: Int = 0, additions: Int = 0, deletions: Int = 0) {
        self.files = files
        self.additions = additions
        self.deletions = deletions
    }
}

public struct ThreadRecord: Codable, Sendable, Equatable {
    public var id: ThreadID
    public var projectID: ProjectID?
    public var title: String?
    public var suggestTitle: Bool?
    public var completionSummary: String?
    public var lifecycle: ThreadLifecycle
    public var pinned: Bool
    public var workMode: WorkMode
    public var workspaceMode: WorkspaceMode
    public var workspace: WorkspaceState
    public var releasedWorktree: ReleasedWorktree?
    public var selection: ModelSelection
    public var runtimeMode: RuntimeMode
    public var parentThreadID: ThreadID?
    public var delegation: Delegation?
    public var pipeline: PipelineRun?
    public var orchestrationPrompt: String?
    public var forkedFromThreadID: ThreadID? = nil
    public var forkedUpToOrdinal: UInt64? = nil
    /// Leading transcript rows imported without running a turn (ONB-18).
    public var importedThroughOrdinal: UInt64?
    package var historyLink: HistoryLink? = nil
    public var createdAt: Date
    public var updatedAt: Date

    // Scheduling.
    public var nextItemOrdinal: UInt64 = 1
    public var nextTurnOrdinal: UInt32 = 1
    public var activeTurnID: TurnID?
    public var queuedTurnIDs: [TurnID] = []
    public var lastTurnID: TurnID?
    /// Finished turn whose post-turn checkpoint has not been committed yet.
    /// Queued messages, steering and rollbacks wait for it (§5.2).
    public var settlingTurnID: TurnID?
    public var activeSessionID: SessionID?
    /// The last ordinary turn's selection, even if a one-off route has
    /// since replaced lastTurnID and the earlier turn has left the hot set.
    public var lastUnroutedSelection: ModelSelection?
    /// Driver of the last turn that actually started running on this thread
    /// (nil until a turn starts; falls back to `selection.instance`'s driver).
    public var lastRunDriver: String? = nil
    /// First checkpoint of the thread; change statistics are relative to it.
    public var baseCheckpoint: String?
    /// Parent for the next checkpoint commit.
    public var lastCheckpoint: String?

    // Derived on the host (§5.3); clients only render these.
    public var status: ThreadStatus = .idle
    public var group: ThreadGroup = .inProgress
    public var weakAttention = false
    public var statusError: DomainError?
    public var pendingRequestCount = 0
    public var changeStats = ChangeStats()
    public var checkpointPaths: [String]?
    public var workspaceOverlaps: [WorkspaceOverlap]?
    public var overlapScanPartial: Bool?
    /// Workspace-relative paths attributed to this thread on shared checkouts (`.main`); nil for isolated checkouts.
    public var attributedPaths: [String]? = nil
    /// Start of the active or latest turn, and its end once it finished.
    public var turnStartedAt: Date?
    public var turnCompletedAt: Date?
    /// The measurement applicable to the composer's selection (THR-14).
    public var context: SessionContext?
    /// Reset timestamp reported by the latest rate-limited turn (PRV-09).
    public var limitResetAt: Date? = nil
    /// Scheduled automatic resume time after rate-limit reset (PRV-09).
    public var resumeAfterResetAt: Date? = nil
    /// Last turn ordinal/ID for which idle compaction was already evaluated/prompted (THR-16).
    public var lastIdleCompactionTurnID: TurnID? = nil
    /// Set on team chats (MA-50): every turn belongs to a member.
    public var chat: ChatBinding? = nil
    /// The team member of the active or latest turn; nil outside chats.
    public var lastMemberID: String? = nil
    /// Bound engineering task, if this thread is the main thread of a task (ENG-03).
    public var taskID: TaskID? = nil
    /// True once the user explicitly renamed the thread; blocks automatic titles (VP-04).
    public var userRenamed: Bool = false
    /// Bounded first user prompt text for hover tooltips (THR-17).
    public var initialPrompt: String? = nil
}

/// Occupancy of a single native context, never accumulated across requests.
public struct ContextUsage: Codable, Sendable, Equatable {
    public var usedTokens: UInt64
    public var windowTokens: UInt64?
    public var autoCompactTokens: UInt64?

    public init(usedTokens: UInt64, windowTokens: UInt64? = nil, autoCompactTokens: UInt64? = nil) {
        self.usedTokens = usedTokens
        self.windowTokens = windowTokens
        self.autoCompactTokens = autoCompactTokens
    }
}

public struct SessionContext: Codable, Sendable, Equatable {
    public var usage: ContextUsage
    public var reportedAt: Date
    public var turnOrdinal: UInt32
    public var modelID: String?
}

public struct Usage: Codable, Sendable, Equatable {
    public var inputTokens: UInt64 = 0
    public var cachedInputTokens: UInt64 = 0
    public var outputTokens: UInt64 = 0
    public var reasoningTokens: UInt64 = 0

    public init(inputTokens: UInt64 = 0, cachedInputTokens: UInt64 = 0, outputTokens: UInt64 = 0, reasoningTokens: UInt64 = 0) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
    }
}

public struct TurnRecord: Codable, Sendable, Equatable {
    public var id: TurnID
    public var threadID: ThreadID
    public var ordinal: UInt32
    public var status: TurnStatus
    public var driver: String? = nil
    public var selection: ModelSelection
    /// Single-turn routing: after this turn the thread returns to its default (MA-23).
    public var isRouted: Bool
    /// Consecutive failed default turns immediately before this one, captured before eviction.
    public var priorFailures: Int?
    public var role: RoleAssignment?
    public var inputItemIDs: [ItemID]
    public var sessionID: SessionID?
    public var nativeTurnID: String?
    public var queuedAt: Date
    public var startedAt: Date?
    public var completedAt: Date?
    public var error: DomainError?
    public var limitResetAt: Date?
    public var usage: Usage?
    public var checkpointBefore: String?
    public var checkpointAfter: String?
    /// Commit HEAD before this turn started, for post-turn provenance attribution.
    public var headBefore: String? = nil
    /// What this turn changed: its before and after checkpoints compared.
    public var changeStats: ChangeStats?
    /// Workspace-relative paths attributed to this turn on shared checkouts (`.main`); nil for isolated checkouts.
    public var attributedPaths: [String]? = nil
    /// Why a queued turn cannot start (agent missing, not logged in…).
    public var blockedBy: DomainError?
    /// The user pressed stop before the agent acknowledged the turn (§7.10).
    public var delegationStopped: Bool?
    public var interruptRequested = false
    /// Message bodies waiting for the turn to start; cleared once handed over.
    public var pendingInput: [TurnInput] = []
    /// The thread switched agents with this turn (MA-21): its agent-switch item.
    public var handoffItemID: ItemID? = nil
    /// Slash commands must reach the provider unprefixed. Keep any gap open.
    public var handoffDeferred: Bool? = nil
    /// A maintenance turn compacting the session's context (THR-13): no
    /// steering in or out, same busy semantics as a normal turn.
    public var compaction = false
    /// Context tokens snapshotted right before compaction starts (THR-13).
    public var compactionBeforeTokens: UInt64? = nil
    public var compactionWindowTokens: UInt64? = nil
    /// This turn was already restarted on a fresh session after the agent
    /// reported its stored one gone. A second loss fails the turn.
    public var restartedAfterLostSession: Bool? = nil
    /// Why a team chat turn started (MA-56).
    public var cause: TurnCause? = nil
}

public struct CommandDetails: Codable, Sendable, Equatable {
    public var command: String
    public var cwd: String?
    public var exitCode: Int32?
    public var durationMillis: Int64?
    public var outputSummary: String?
    public var outputBytes: UInt64?
    public var outputBlobID: String? = nil

    public init(command: String, cwd: String? = nil, exitCode: Int32? = nil, durationMillis: Int64? = nil,
                outputSummary: String? = nil, outputBytes: UInt64? = nil, outputBlobID: String? = nil) {
        self.command = command
        self.cwd = cwd
        self.exitCode = exitCode
        self.durationMillis = durationMillis
        self.outputSummary = outputSummary
        self.outputBytes = outputBytes
        self.outputBlobID = outputBlobID
    }
}

public enum FileChangeKind: String, Codable, Sendable { case add, modify, delete, move }

public struct FileChangeRecord: Codable, Sendable, Equatable {
    public var path: String
    public var kind: FileChangeKind
    public var additions: Int?
    public var deletions: Int?
    public var movedFrom: String?

    public init(path: String, kind: FileChangeKind, additions: Int? = nil, deletions: Int? = nil, movedFrom: String? = nil) {
        self.path = path
        self.kind = kind
        self.additions = additions
        self.deletions = deletions
        self.movedFrom = movedFrom
    }
}

/// MA-33. The launching tool's item owns the child's identity, timestamps
/// and status. Only provider-reported information is available to viewers.
public struct NativeSubagent: Codable, Sendable, Equatable {
    public var driver: String
    public var name: String?
    public var model: String?
    public var progress: String?
    public var toolCount: UInt32 = 0
    public var reportedOutcome = false
    public var stepCount: UInt64 = 0
    public var reportedTokens: UInt64?

    public init(driver: String, name: String? = nil, model: String? = nil) {
        self.driver = driver
        self.name = name
        self.model = model
    }
}

public struct ToolCallDetails: Codable, Sendable, Equatable {
    public var server: String?
    public var tool: String
    public var argumentsSummary: String?
    public var resultSummary: String?
    public var subagent: NativeSubagent?

    public init(server: String? = nil, tool: String, argumentsSummary: String? = nil, resultSummary: String? = nil) {
        self.server = server
        self.tool = tool
        self.argumentsSummary = argumentsSummary
        self.resultSummary = resultSummary
    }
}

public enum PlanStepStatus: String, Codable, Sendable { case pending, inProgress, completed }

public struct PlanDetails: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public var text: String
        public var status: PlanStepStatus
        public init(text: String, status: PlanStepStatus) { self.text = text; self.status = status }
    }

    public var explanation: String?
    public var steps: [Step]

    public init(explanation: String? = nil, steps: [Step]) { self.explanation = explanation; self.steps = steps }
}

/// Host-generated timeline notice; rendered by clients from code and args.
public struct NoticeRecord: Codable, Sendable, Equatable {
    public var code: String
    public var args: [String: String]
    public init(code: String, args: [String: String] = [:]) { self.code = code; self.args = args }
}

public struct ItemRecord: Codable, Sendable, Equatable {
    public var id: ItemID
    public var threadID: ThreadID
    public var turnID: TurnID?
    public var ordinal: UInt64
    public var kind: ItemKind
    public var status: ItemStatus
    public var nativeID: String?
    public var command: CommandDetails?
    public var fileChanges: [FileChangeRecord]?
    public var toolCall: ToolCallDetails?
    public var plan: PlanDetails?
    public var notice: NoticeRecord?
    public var error: DomainError?
    public var clientMessageID: String?
    /// User messages: the files sent along (THR-04).
    public var attachments: [AttachmentRef]?
    /// User messages: threads referenced with `@thread` (THR-04).
    public var threadRefs: [ThreadID]?
    /// UTF-8 length of the stored text; the text itself lives in the store.
    public var textLength: Int
    public var createdAt: Date
    public var updatedAt: Date
}

public struct ModelInfo: Codable, Sendable, Equatable {
    /// A processing tier besides the standard one; name and description are agent-authored.
    public struct ServiceTier: Codable, Sendable, Equatable {
        public var id: String
        public var displayName: String?
        public var description: String?

        public init(id: String, displayName: String? = nil, description: String? = nil) {
            self.id = id
            self.displayName = displayName
            self.description = description
        }
    }

    public var id: String
    public var displayName: String?
    public var isDefault: Bool
    public var efforts: [String]
    public var defaultEffort: String?
    /// The adapter checked this model even if the agent offered no levels.
    public var effortOptionsKnown: Bool
    /// Left out of the agent's default list.
    public var hidden: Bool
    public var serviceTiers: [ServiceTier]
    /// nil means the standard tier.
    public var defaultServiceTier: String?
    /// The agent's upstream provider. The model id remains the routing key.
    public var providerID: String?
    public var providerName: String?
    /// CLI-only account variant. A resumed prompt session is bound to this model.
    public var promptLoginTarget: String?
    /// How sessions bind to this model when switching models or effort levels.
    public var sessionBinding: SessionBinding = .shared
    /// Whether this model allows external user-configured MCP servers.
    public var supportsExternalMCP = true
    /// Whether this model supports interactive mid-turn approval prompts.
    public var supportsInteractiveApproval = true

    public init(id: String, displayName: String? = nil, isDefault: Bool = false, efforts: [String] = [], defaultEffort: String? = nil,
                hidden: Bool = false, serviceTiers: [ServiceTier] = [], defaultServiceTier: String? = nil,
                providerID: String? = nil, providerName: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.isDefault = isDefault
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        effortOptionsKnown = !efforts.isEmpty
        self.hidden = hidden
        self.serviceTiers = serviceTiers
        self.defaultServiceTier = defaultServiceTier
        self.providerID = providerID
        self.providerName = providerName
    }
}

/// Per-instance user defaults saved on the host (OPS-01, PRV-08).
public struct InstancePreferences: Codable, Sendable, Equatable {
    public var defaultModel: String?
    public var defaultEffort: String?
    public var defaultServiceTier: String?
    public var defaultRuntimeMode: RuntimeMode?
    public var showHiddenModels: Bool
    public var compactWindow: UInt32?
    public var idleCompactionMode: String?
    public var fallbackInstanceID: InstanceID?
    public var autoSwitchOnLimit: Bool?
    public var autoSwitchAfterFailures: Int?

    public init(defaultModel: String? = nil, defaultEffort: String? = nil, defaultServiceTier: String? = nil,
                defaultRuntimeMode: RuntimeMode? = nil, showHiddenModels: Bool = false) {
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.defaultServiceTier = defaultServiceTier
        self.defaultRuntimeMode = defaultRuntimeMode
        self.showHiddenModels = showHiddenModels
    }
}

public struct InstanceRecord: Codable, Sendable, Equatable {
    /// Merge at commit time so concurrent sessions cannot overwrite each
    /// other's observations with their own stale copy of the catalog.
    mutating func observeModelOptions(_ observed: [ModelInfo]) {
        let hasDefault = models.contains(where: \.isDefault)
        var indices = Dictionary(models.indices.map { (models[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        for var next in observed {
            if let index = indices[next.id] {
                if !hasDefault { models[index].isDefault = next.isDefault }
                guard next.effortOptionsKnown else { continue }
                let previous = models[index].defaultEffort
                models[index].efforts = next.efforts
                models[index].defaultEffort = next.defaultEffort ?? previous.flatMap { next.efforts.contains($0) ? $0 : nil }
                models[index].effortOptionsKnown = true
            } else {
                if hasDefault { next.isDefault = false }
                indices[next.id] = models.count
                models.append(next)
            }
        }
    }

    public var id: InstanceID
    public var driver: String
    public var displayName: String?
    public var authMode: AuthMode
    public var cloudProvider: String? = nil
    public var state: ProviderSetupState
    public var capabilities: Capabilities
    public var models: [ModelInfo]
    public var version: String?
    public var executablePath: String?
    public var installSource: InstallSource?
    public var account: AccountInfo?
    public var error: DomainError?
    public var checkedAt: Date?
    /// Bundle update baseline, kept separate from the CLI version (ONB-05).
    public var installedAppVersion: String?
    public var availableVersion: String?
    /// Missing in older records, whose version provenance is unknown.
    public var availableVersionChecked: Bool?
    public var environmentRevision: UInt64?
    public var isDefault: Bool
    public var createdAt: Date?
    public var preferences: InstancePreferences
    public var slashCommands: [SlashCommandInfo]

    public init(id: InstanceID, driver: String, displayName: String? = nil, authMode: AuthMode, state: ProviderSetupState, capabilities: Capabilities,
                models: [ModelInfo], slashCommands: [SlashCommandInfo] = [], version: String? = nil, executablePath: String? = nil, installSource: InstallSource? = nil,
                account: AccountInfo? = nil, error: DomainError? = nil, checkedAt: Date? = nil, availableVersion: String? = nil,
                isDefault: Bool = false, createdAt: Date? = nil, preferences: InstancePreferences = InstancePreferences()) {
        self.id = id
        self.driver = driver
        self.displayName = displayName
        self.authMode = authMode
        self.state = state
        self.capabilities = capabilities
        self.models = models
        self.slashCommands = slashCommands
        self.version = version
        self.executablePath = executablePath
        self.installSource = installSource
        self.account = account
        self.error = error
        self.checkedAt = checkedAt
        self.availableVersion = availableVersion
        self.isDefault = isDefault
        self.createdAt = createdAt
        self.preferences = preferences
    }
}

public enum SessionStatus: String, Codable, Sendable { case active, parked, closed }

public struct SessionRecord: Codable, Sendable, Equatable {
    public var roleBinding: RoleAssignment?
    public var orchestrationPrompt: String?
    public var id: SessionID
    public var threadID: ThreadID
    public var instanceID: InstanceID
    public var driver: String
    public var nativeSessionID: String?
    /// Nil for native sessions with in-place switching. Headless CLI models
    /// retain their own resume id and context cursor within the same thread.
    public var boundModelID: String? = nil
    /// The reasoning level selected when this model-bound session was created;
    /// nil if the provider had not yet published it.
    public var boundEffort: String? = nil
    public var status: SessionStatus
    /// Last timeline ordinal this session has seen (§8.3).
    public var lastSyncedOrdinal: UInt64
    /// Timeline items from queued turns can interleave with an earlier reply.
    /// Track the last accepted turn separately.
    public var lastSyncedTurnOrdinal: UInt32 = 0
    /// Retained while parked, independently of the timeline's paging window.
    public var context: SessionContext?
    public var environmentRevision: UInt64? = nil
    public var createdAt: Date
    /// The team member this session belongs to (MA-50), and the handbook revision it was opened with.
    public var memberID: String? = nil
    public var memberRevision: Int? = nil
    /// The team state (roster and notes) this member's session was last told,
    /// as `MemberBrief.digest`. Nil until a turn went out on it.
    public var briefDigest: String? = nil
}
