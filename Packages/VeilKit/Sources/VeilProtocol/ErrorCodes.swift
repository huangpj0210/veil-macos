/// Stable error codes (§18.3). Clients map them to localized text; the host
/// never sends sentences.
public enum VPErrorCode {
    public static let protocolUnsupportedVersion = "protocol.unsupported_version"
    public static let protocolMalformedFrame = "protocol.malformed_frame"
    public static let protocolFrameTooLarge = "protocol.frame_too_large"
    public static let protocolHelloRequired = "protocol.hello_required"
    public static let protocolUnknownOp = "protocol.unknown_op"
    public static let protocolWrongShape = "protocol.wrong_shape"
    public static let protocolInvalidPayload = "protocol.invalid_payload"
    public static let protocolMissingCommandID = "protocol.missing_command_id"
    public static let protocolDuplicateStream = "protocol.duplicate_stream"
    public static let notAuthorized = "auth.not_authorized"

    public static let isolationFailed = "provider.isolation_failed"
    public static let isolationUnsupported = "provider.isolation_unsupported"
    public static let invalidSkill = "skill.invalid"
    public static let invalidServer = "mcp.invalid"
    public static let secretUnavailable = "mcp.secret_unavailable"
    public static let mcpConnection = "mcp.connection_failed"
    public static let libraryConflict = "library.conflict"

    public static let mobileUnavailable = "mobile.unavailable"
    public static let mobileActionFailed = "mobile.action_failed"
    public static let hostInternal = "host.internal"
    public static let hostShuttingDown = "host.shutting_down"
    public static let hostDatabaseIncompatible = "host.database_incompatible"
    public static let connectionClosed = "connection.closed"
    public static let connectionHostUnreachable = "connection.host_unreachable"
    public static let subscriptionResync = "subscription.resync"

    public static let invalidArgument = "request.invalid_argument"
    public static let commandConflict = "command.conflict"

    public static let projectNotFound = "project.not_found"
    public static let projectPathNotFound = "project.path_not_found"
    public static let projectNotDirectory = "project.not_a_directory"
    public static let projectUnavailable = "project.unavailable"
    public static let projectInUse = "project.in_use"

    public static let threadNotFound = "thread.not_found"
    public static let threadArchived = "thread.archived"
    public static let threadCannotRun = "thread.cannot_run"
    public static let threadNotRunning = "thread.not_running"
    public static let threadWorkspaceNotReady = "thread.workspace_not_ready"
    public static let threadBusy = "thread.busy"

    public static let turnSteerUnsupported = "turn.steer_unsupported"
    /// `/compact` where the agent declares no compaction capability.
    public static let turnCompactionUnsupported = "turn.compaction_unsupported"
    /// `/compact` before the agent holds any conversation worth compacting.
    public static let turnNothingToCompact = "turn.nothing_to_compact"
    public static let turnRollbackUnsupported = "turn.rollback_unsupported"
    public static let turnStartFailed = "turn.start_failed"
    public static let turnInterruptedByRestart = "turn.interrupted_by_restart"
    public static let turnInterruptedByUser = "turn.interrupted_by_user"

    public static let requestNotFound = "request.not_found"
    public static let requestAlreadyResolved = "request.already_resolved"
    public static let requestUnknownOption = "request.unknown_option"
    public static let requestScopeTooLow = "request.scope_too_low"

    public static let itemNotFound = "item.not_found"

    public static let attachmentTooLarge = "attachment.too_large"
    public static let attachmentNotFound = "attachment.not_found"

    public static let providerNotFound = "provider.not_found"
    public static let providerNotInstalled = "provider.not_installed"
    public static let providerNotLoggedIn = "provider.not_logged_in"
    public static let providerVersionTooLow = "provider.version_too_low"
    public static let providerInstanceNameTaken = "provider.instance_name_taken"
    public static let providerInstanceInUse = "provider.instance_in_use"
    /// The installed version has known problems; updating is the fix. A
    /// warning on an otherwise runnable agent, not a blocker.
    public static let providerVersionKnownBad = "provider.version_known_bad"
    /// A known agent this host build has no adapter for yet.
    public static let providerUnsupported = "provider.unsupported"
    public static let providerUnsupportedMode = "provider.unsupported_mode"
    public static let providerAuthModeNotAllowed = "provider.auth_mode_not_allowed"
    public static let providerProcessExited = "provider.process_exited"
    public static let providerProtocolError = "provider.protocol_error"
    public static let providerRateLimited = "provider.rate_limited"
    public static let providerTurnFailed = "provider.turn_failed"
    public static let providerSessionLost = "provider.session_lost"
    public static let providerModelUnavailable = "provider.model_unavailable"
    public static let providerInvalidEffort = "provider.invalid_effort"

    public static let setupNothingToDo = "setup.nothing_to_do"
    public static let setupAlreadyRunning = "setup.already_running"
    public static let setupManualOnly = "setup.manual_only"
    public static let setupExecutableMissing = "setup.executable_missing"
    public static let setupStepFailed = "setup.step_failed"
    public static let setupNotReady = "setup.not_ready"

    public static let workspaceGitFailed = "workspace.git_failed"
    public static let workspaceFolderDenied = "workspace.folder_denied"
    public static let workspaceFolderTimeout = "workspace.folder_timeout"
    public static let workspaceFolderUnavailable = "workspace.folder_unavailable"
    public static let workspaceNotGitRepo = "workspace.not_git_repo"
    public static let workspaceWorktreeFailed = "workspace.worktree_failed"
    public static let workspaceNothingToCommit = "workspace.nothing_to_commit"
    public static let workspaceGHUnavailable = "workspace.gh_unavailable"
    public static let workspaceSharedCannotRestore = "workspace.shared_cannot_restore"
    public static let workspaceFileNotFound = "workspace.file_not_found"
    public static let workspaceFileOutsideRoot = "workspace.file_outside_root"
    public static let workspaceFileIsDirectory = "workspace.file_is_directory"
    public static let workspaceFileNotRegular = "workspace.file_not_regular"
    public static let workspaceFileTooLarge = "workspace.file_too_large"
    public static let workspaceFileConflict = "workspace.file_conflict"

    public static let workNotFound = "work.not_found"
    public static let workAlreadyClaimed = "work.already_claimed"
    public static let workClaimLost = "work.claim_lost"
    public static let workCycle = "work.cycle"

    public static let taskNotFound = "task.not_found"
    public static let taskAssigneeUnavailable = "task.assignee_unavailable"
    public static let taskDeliveryStale = "task.delivery_stale"
    public static let taskNotAwaitingReview = "task.not_awaiting_review"
    public static let taskAlreadyReviewed = "task.already_reviewed"
    public static let taskClosed = "task.closed"
    public static let taskThreadAlreadyBound = "task.thread_already_bound"
    public static let taskInvalidTransition = "task.invalid_transition"
    public static let taskCommentRequired = "task.comment_required"
    public static let taskVerifyUntrusted = "task.verify_untrusted"
    public static let taskVerifyNotConfigured = "task.verify_not_configured"
    public static let shareNotFound = "share.not_found"
    public static let secretNotFound = "secret.not_found"

    public static let terminalNotFound = "terminal.not_found"
    public static let terminalSpawnFailed = "terminal.spawn_failed"
    public static let terminalLimitReached = "terminal.limit_reached"

    public static let scheduleNotFound = "schedule.not_found"
    public static let scheduleInvalidRule = "schedule.invalid_rule"
    public static let scheduleLimitReached = "schedule.limit_reached"

    public static let teamMemberNotFound = "team.member_not_found"
    public static let teamChatNotFound = "team.chat_not_found"
    public static let teamLimitReached = "team.limit_reached"
    public static let teamRuleNotFound = "team.rule_not_found"
}

extension VPVeilError {
    public init(code: String, args: [String: String] = [:], recovery: [VPRecoveryAction] = []) {
        self.init()
        self.code = code
        self.args = args
        self.recovery = recovery
    }
}

extension VPRecoveryAction {
    public static let retry = VPRecoveryAction.with { $0.retry = VPRetry() }

    public static func runSetup(instanceID: String, driver: String) -> VPRecoveryAction {
        .with { $0.runSetup = .with { $0.instanceID = instanceID; $0.driver = driver } }
    }

    public static func doctorFix(_ checkID: String) -> VPRecoveryAction {
        .with { $0.doctorFix = .with { $0.checkID = checkID } }
    }
}

/// A thrown VP error, carrying the wire representation.
public struct VPRemoteError: Error, Sendable, Equatable, CustomStringConvertible {
    public let error: VPVeilError

    public init(_ error: VPVeilError) { self.error = error }
    public init(code: String, args: [String: String] = [:]) { self.error = VPVeilError(code: code, args: args) }

    public var code: String { error.code }
    public var description: String {
        error.args.isEmpty ? error.code : "\(error.code) \(error.args.sorted { $0.key < $1.key })"
    }
}
