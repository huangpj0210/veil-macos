import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

/// Domain records ⇄ VP DTOs. Only codes, enums and user/agent-authored text
/// cross the wire; nothing here is localized (§19.1).
enum VPMap {
    static func error(_ error: DomainError) -> VPVeilError {
        VPVeilError(code: error.code, args: error.args, recovery: error.recovery.map { recovery in
            switch recovery {
            case let .runSetup(instance, driver): .runSetup(instanceID: instance.rawValue, driver: driver)
            case .retry: .retry
            case let .openSettings(section): .with { $0.openSettings = .with { $0.section = section } }
            case let .doctorFix(check): .doctorFix(check)
            }
        })
    }

    static func millis(_ date: Date?) -> Int64 { date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0 }

    static func mode(_ mode: RuntimeMode) -> VPRuntimeMode {
        switch mode {
        case .supervised: .supervised
        case .autoAcceptEdits: .autoAcceptEdits
        case .auto: .auto
        case .fullAccess: .fullAccess
        }
    }

    static func mode(_ mode: VPRuntimeMode) -> RuntimeMode? {
        switch mode {
        case .supervised: .supervised
        case .autoAcceptEdits: .autoAcceptEdits
        case .auto: .auto
        case .fullAccess: .fullAccess
        default: nil
        }
    }

    static func selection(_ selection: ModelSelection) -> VPModelSelection {
        .with {
            $0.instanceID = selection.instance.rawValue
            $0.model = selection.model ?? ""
            $0.options = selection.options
        }
    }

    static func selection(_ selection: VPModelSelection) throws -> ModelSelection {
        guard let instance = InstanceID(validating: selection.instanceID) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "selection.instance_id"])
        }
        return ModelSelection(instance: instance, model: selection.model.isEmpty ? nil : selection.model, options: selection.options)
    }

    static func project(_ record: ProjectRecord) -> VPProject {
        .with {
            $0.id = record.id.rawValue
            $0.name = record.name
            $0.rootPath = record.rootPath
            $0.status = switch record.status {
            case .inspecting: .inspecting
            case .ready: .ready
            case .unavailable: .unavailable
            }
            $0.isGitRepo = record.git?.isRepository ?? false
            $0.defaultBranch = record.git?.defaultBranch ?? ""
            $0.remoteURL = record.git?.remoteURL ?? ""
            $0.createdAtMs = millis(record.createdAt)
            if let error = record.error { $0.error = self.error(error) }
            if let defaults = record.defaults,
               defaults.driver != nil || defaults.model != nil || defaults.runtimeMode != nil || defaults.workspaceMode != nil {
                $0.defaults = .with {
                    $0.driver = defaults.driver ?? ""
                    $0.model = defaults.model ?? ""
                    if let runtimeMode = defaults.runtimeMode { $0.runtimeMode = mode(runtimeMode) }
                    if let workspaceMode = defaults.workspaceMode {
                        $0.workspaceMode = switch workspaceMode {
                        case .main: .main
                        case .worktree: .worktree
                        case .scratch: .scratch
                        }
                    }
                }
            }
        }
    }

    static func projectDefaults(_ config: ProjectConfig.Defaults?) -> ProjectDefaults? {
        guard let config else { return nil }
        func nonEmpty(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        let runtimeMode = nonEmpty(config.runtimeMode).flatMap { raw -> RuntimeMode? in
            switch raw.lowercased() {
            case "supervised": .supervised
            case "auto_accept_edits", "autoacceptedits": .autoAcceptEdits
            case "auto": .auto
            case "full_access", "fullaccess": .fullAccess
            default: nil
            }
        }
        let workspaceMode = nonEmpty(config.workspaceMode).flatMap { raw -> WorkspaceMode? in
            switch raw.lowercased() {
            case "main": .main
            case "worktree": .worktree
            default: nil
            }
        }
        let driver = nonEmpty(config.driver)
        let model = nonEmpty(config.model)
        guard driver != nil || model != nil || runtimeMode != nil || workspaceMode != nil else { return nil }
        return ProjectDefaults(driver: driver, model: model, runtimeMode: runtimeMode, workspaceMode: workspaceMode)
    }

    static func status(_ status: ThreadStatus) -> VPThreadStatus {
        switch status {
        case .idle: .idle
        case .queued: .queued
        case .preparing: .preparing
        case .starting: .starting
        case .running: .running
        case .waitingApproval: .waitingApproval
        case .waitingAnswer: .waitingAnswer
        case .waitingGate: .waitingGate
        case .failed: .failed
        case .limited: .limited
        case .cannotRun: .cannotRun
        case .waitingHandback: .waitingHandback
        case .interrupted: .interrupted
        }
    }

    static func group(_ group: ThreadGroup) -> VPThreadGroup {
        switch group {
        case .pinned: .pinned
        case .needsYou: .needsYou
        case .inProgress: .inProgress
        case .done: .done
        case .later: .later
        case .archived: .archived
        }
    }

    static func group(_ group: VPThreadGroup) -> ThreadGroup? {
        switch group {
        case .pinned: .pinned
        case .needsYou: .needsYou
        case .inProgress: .inProgress
        case .done: .done
        case .later: .later
        case .archived: .archived
        default: nil
        }
    }

    static func lifecycle(_ lifecycle: ThreadLifecycle) -> VPThreadLifecycle {
        switch lifecycle {
        case .active: .active
        case .done: .done
        case .later: .later
        case .archived: .archived
        }
    }

    static func lifecycle(_ lifecycle: VPThreadLifecycle) -> ThreadLifecycle? {
        switch lifecycle {
        case .active: .active
        case .done: .done
        case .later: .later
        case .archived: .archived
        default: nil
        }
    }

    /// `runtime_mode` is the mode the agent actually runs: a saved mode the
    /// agent does not support shows as its fallback (APR-01).
    static func thread(_ record: ThreadRecord, instances: [InstanceID: InstanceRecord]) -> VPThreadSummary {
        let instance = instances[record.selection.instance]
        return VPThreadSummary.with {
            $0.id = record.id.rawValue
            $0.projectID = record.projectID?.rawValue ?? ""
            $0.title = record.title ?? ""
            $0.status = status(record.status)
            $0.group = group(record.group)
            $0.lifecycle = lifecycle(record.lifecycle)
            $0.pinned = record.pinned
            $0.driver = record.lastRunDriver ?? instance?.driver ?? ""
            $0.selection = selection(record.selection)
            $0.runtimeMode = mode(instance.map { $0.state.isRunnable ? $0.capabilities.effectiveMode(record.runtimeMode) : record.runtimeMode }
                ?? record.runtimeMode)
            $0.workMode = record.workMode == .direct ? .direct : .orchestrated
            $0.workspaceMode = switch record.workspaceMode {
            case .main: .main
            case .worktree: .worktree
            case .scratch: .scratch
            }
            $0.pendingRequests = UInt32(record.pendingRequestCount)
            $0.changeStats = stats(record.changeStats)
            $0.completionSummary = record.completionSummary ?? ""
            if record.status == .interrupted, record.statusError?.code == VPErrorCode.turnInterruptedByRestart, record.delegation == nil {
                $0.restartTurnID = record.lastTurnID?.rawValue ?? ""
            }
            if let pipeline = record.pipeline {
                $0.pipelineTemplate = pipeline.template.rawValue
                $0.pipelineStatus = pipeline.status.rawValue
                $0.pipelineStage = pipeline.stage.rawValue
            }
            $0.overlapScanPartial = record.overlapScanPartial == true
            $0.workspaceOverlaps = (record.workspaceOverlaps ?? []).map { conflict in
                .with {
                    $0.peerID = conflict.peer.rawValue
                    $0.paths = UInt32(clamping: conflict.paths)
                    $0.examplePath = conflict.example
                    $0.peerFirst = conflict.peerFirst
                }
            }
            $0.parentThreadID = record.parentThreadID?.rawValue ?? ""
            if let job = record.delegation {
                $0.roleID = job.role.id
                $0.usedFallback = job.role.fallback
                $0.delegationCheckpoint = record.lastCheckpoint ?? ""
            }
            if case let .ready(path, branch, _) = record.workspace {
                $0.workspacePath = path
                $0.branch = branch ?? ""
            }
            if let error = record.statusError { $0.statusError = self.error(error) }
            $0.limitResetAtMs = millis(record.limitResetAt)
            $0.resumeOnReset = record.resumeAfterResetAt != nil
            $0.createdAtMs = millis(record.createdAt)
            $0.updatedAtMs = millis(record.updatedAt)
            $0.weakAttention = record.weakAttention
            $0.turnStartedAtMs = millis(record.turnStartedAt)
            $0.turnCompletedAtMs = millis(record.turnCompletedAt)
            // Team chats (MA-50): which member speaks for the thread, and where "start fresh" cut the timeline.
            if let chat = record.chat {
                $0.chatKind = chat.kind == .group ? .group : .direct
                $0.resetOrdinal = chat.resetOrdinal ?? 0
            }
            // The member who spoke last: in a chat, and in a task or answer a member runs (MA-52).
            $0.memberID = record.lastMemberID ?? ""
            $0.isQuestion = record.delegation?.question == true
            $0.taskID = record.taskID?.rawValue ?? ""
            $0.userRenamed = record.userRenamed
            $0.initialPrompt = record.initialPrompt ?? ""
            if let context = record.context {
                $0.contextUsage = .with {
                    $0.usedTokens = context.usage.usedTokens
                    $0.windowTokens = context.usage.windowTokens ?? 0
                    $0.autoCompactTokens = context.usage.autoCompactTokens ?? 0
                    $0.reportedAtMs = millis(context.reportedAt)
                }
            }
        }
    }

    static func stats(_ stats: ChangeStats) -> VPChangeStats {
        .with {
            $0.files = UInt32(stats.files)
            $0.additions = UInt32(stats.additions)
            $0.deletions = UInt32(stats.deletions)
        }
    }

    static func turn(_ record: TurnRecord, instances: [InstanceID: InstanceRecord]) -> VPTurn {
        .with {
            $0.id = record.id.rawValue
            $0.threadID = record.threadID.rawValue
            $0.ordinal = record.ordinal
            $0.status = switch record.status {
            case .queued: .queued
            case .starting: .starting
            case .running: .running
            case .waitingRequest: .waitingRequest
            case .completed: .completed
            case .interrupted: .interrupted
            case .failed: .failed
            case .limited: .limited
            }
            $0.driver = instances[record.selection.instance]?.driver ?? record.driver ?? ""
            $0.selection = selection(record.selection)
            $0.queuedAtMs = millis(record.queuedAt)
            $0.startedAtMs = millis(record.startedAt)
            $0.completedAtMs = millis(record.completedAt)
            if let error = record.error ?? record.blockedBy { $0.error = self.error(error) }
            $0.limitResetAtMs = millis(record.limitResetAt)
            $0.roleID = record.role?.id ?? ""
            $0.usedFallback = record.role?.fallback ?? false
            if let member = record.role?.member { $0.memberID = member.id }
            if let cause = record.cause {
                $0.cause = .with {
                    $0.kind = switch cause.kind {
                    case .user: .user
                    case .lead: .lead
                    case .mention: .mention
                    case .delegationReturn: .delegationReturn
                    case .rule: .rule
                    case .memberQuestion: .memberQuestion
                    }
                    $0.source = cause.source ?? ""
                }
            }
            if let changes = record.changeStats { $0.changeStats = stats(changes) }
            if let usage = record.usage {
                $0.usage = .with {
                    $0.inputTokens = usage.inputTokens
                    $0.cachedInputTokens = usage.cachedInputTokens
                    $0.outputTokens = usage.outputTokens
                    $0.reasoningTokens = usage.reasoningTokens
                }
            }
        }
    }

    static func item(_ record: ItemRecord, text: String? = nil, truncated: Bool = false) -> VPItem {
        .with {
            $0.id = record.id.rawValue
            $0.threadID = record.threadID.rawValue
            $0.turnID = record.turnID?.rawValue ?? ""
            $0.ordinal = record.ordinal
            $0.kind = switch record.kind {
            case .userMessage: .userMessage
            case .assistantMessage: .assistantMessage
            case .reasoning: .reasoning
            case .command: .command
            case .fileChange: .fileChange
            case .toolCall: .toolCall
            case .plan: .plan
            case .webSearch: .webSearch
            case .notice: .notice
            case .error: .error
            case .agentSwitch: .agentSwitch
            }
            $0.status = switch record.status {
            case .inProgress: .inProgress
            case .completed: .completed
            case .failed: .failed
            case .declined: .declined
            case .interrupted: .interrupted
            }
            $0.text = text ?? ""
            $0.textTruncated = truncated
            if let command = record.command {
                $0.command = .with {
                    $0.command = command.command
                    $0.cwd = command.cwd ?? ""
                    if let exitCode = command.exitCode { $0.exitCode = exitCode }
                    $0.durationMs = command.durationMillis ?? 0
                    $0.outputSummary = command.outputSummary ?? ""
                    $0.outputBytes = command.outputBytes ?? 0
                }
            }
            $0.fileChanges = (record.fileChanges ?? []).map { change in
                .with {
                    $0.path = change.path
                    $0.kind = switch change.kind {
                    case .add: .add
                    case .modify: .modify
                    case .delete: .delete
                    case .move: .move
                    }
                    $0.additions = UInt32(change.additions ?? 0)
                    $0.deletions = UInt32(change.deletions ?? 0)
                    $0.movedFrom = change.movedFrom ?? ""
                }
            }
            if let tool = record.toolCall {
                $0.toolCall = .with {
                    $0.server = tool.server ?? ""
                    $0.tool = tool.tool
                    $0.argumentsSummary = tool.argumentsSummary ?? ""
                    $0.resultSummary = tool.resultSummary ?? ""
                    if let child = tool.subagent {
                        $0.subagent = .with {
                            $0.driver = child.driver
                            $0.name = child.name ?? ""
                            $0.model = child.model ?? ""
                            $0.progress = child.progress ?? ""
                            $0.toolCount = child.toolCount
                            $0.reportedOutcome = child.reportedOutcome
                            $0.stepCount = child.stepCount
                            if let tokens = child.reportedTokens { $0.reportedTokens = tokens }
                        }
                    }
                }
            }
            if let plan = record.plan {
                $0.plan = .with {
                    $0.explanation = plan.explanation ?? ""
                    $0.steps = plan.steps.map { step in
                        .with {
                            $0.text = step.text
                            $0.status = switch step.status {
                            case .pending: .pending
                            case .inProgress: .inProgress
                            case .completed: .completed
                            }
                        }
                    }
                }
            }
            if let notice = record.notice { $0.notice = .with { $0.code = notice.code; $0.args = notice.args } }
            if let error = record.error { $0.error = self.error(error) }
            $0.clientMessageID = record.clientMessageID ?? ""
            $0.createdAtMs = millis(record.createdAt)
            $0.updatedAtMs = millis(record.updatedAt)
            $0.attachments = (record.attachments ?? []).map(attachment)
            $0.threadRefs = (record.threadRefs ?? []).map(\.rawValue)
        }
    }

    /// Host paths stay on the host; clients see names, types and sizes.
    static func attachment(_ record: AttachmentRef) -> VPAttachment {
        .with {
            $0.blobID = record.blobID
            $0.fileName = record.fileName
            $0.mediaType = record.mediaType
            $0.byteSize = record.byteSize
        }
    }

    static func decisionKind(_ kind: DecisionKind) -> VPDecisionKind {
        switch kind {
        case .accept: .accept
        case .acceptForSession: .acceptForSession
        case .decline: .decline
        case .declineForSession: .declineForSession
        case .cancel: .cancel
        case .answer: .answer
        }
    }

    static func requestKind(_ kind: RequestKind) -> VPRequestKind {
        switch kind {
        case .commandApproval: .commandApproval
        case .fileChangeApproval: .fileChangeApproval
        case .permissionApproval: .permissionApproval
        case .mcpElicitation: .mcpElicitation
        case .question: .question
        case .gate: .gate
        case .switchSuggestion: .switchSuggestion
        case .browserHandoff: .browserHandoff
        case .browserSite: .browserSite
        case .browserPermission: .browserPermission
        case .surfaceAccess: .surfaceAccess
        }
    }

    static func receipt(_ record: RequestRecord) -> VPDecisionReceipt? {
        guard let resolution = record.resolution, let delivery = resolution.delivery else { return nil }
        return .with {
            $0.requestID = record.id.rawValue
            $0.turnID = record.turnID?.rawValue ?? ""
            $0.kind = requestKind(record.kind)
            $0.decision = decisionKind(resolution.decision.kind)
            $0.resolvedAtMs = millis(resolution.resolvedAt)
            $0.delivery = switch delivery {
            case .pending: .pending
            case .sent: .sent
            case .confirmed: .confirmed
            case .failed: .failed
            case .uncertain: .uncertain
            }
        }
    }

    static func request(_ record: RequestRecord) -> VPRuntimeRequest {
        .with {
            $0.id = record.id.rawValue
            $0.threadID = record.threadID.rawValue
            $0.presentThreadID = record.presentThreadID.rawValue
            $0.turnID = record.turnID?.rawValue ?? ""
            $0.itemID = record.itemID?.rawValue ?? ""
            $0.kind = requestKind(record.kind)
            $0.risk = switch record.risk {
            case .low: .low
            case .medium: .medium
            case .high: .high
            }
            $0.status = switch record.status {
            case .open: .open
            case .resolved: .resolved
            case .cancelled: .cancelled
            }
            $0.command = record.command ?? ""
            $0.cwd = record.cwd ?? ""
            $0.reason = record.reason ?? ""
            if let scope = record.threadReadScope {
                $0.threadReadScope = .with {
                    $0.targetThreadID = scope.target?.rawValue ?? ""
                    if let value = scope.afterOrdinal { $0.afterOrdinal = value }
                    if let value = scope.beforeOrdinal { $0.beforeOrdinal = value }
                    if let value = scope.limit { $0.limit = value }
                    $0.queryHidden = scope.queryHidden
                    $0.incomplete = scope.incomplete
                }
            }
            $0.paths = record.paths
            $0.options = record.options.map { option in
                .with {
                    $0.id = option.id
                    $0.kind = decisionKind(option.kind)
                    $0.label = option.label ?? ""
                }
            }
            $0.questions = record.questions.map { question in
                .with {
                    $0.id = question.id
                    $0.header = question.header ?? ""
                    $0.text = question.text
                    $0.options = question.options.map { option in
                        .with {
                            $0.label = option.label
                            $0.description_p = option.description ?? ""
                            $0.recommended = option.recommended
                        }
                    }
                    $0.allowOther = question.allowOther
                    $0.secret = question.secret
                    $0.multiSelect = question.multiSelect
                    $0.multiline = question.multiline
                    $0.prefill = question.prefill ?? ""
                    $0.placeholder = question.placeholder ?? ""
                }
            }
            $0.sourceLabel = record.sourceLabel ?? ""
            if let resolution = record.resolution {
                let secretQuestionIDs = Set(record.questions.filter(\.secret).map(\.id))
                $0.resolution = .with {
                    $0.decision = .with {
                        $0.kind = decisionKind(resolution.decision.kind)
                        $0.optionID = resolution.decision.optionID ?? ""
                        $0.feedback = resolution.decision.feedback ?? ""
                        $0.answers = resolution.decision.answers.map { answer in
                            .with {
                                $0.questionID = answer.questionID
                                // Secret answers are never echoed back over the wire.
                                $0.values = secretQuestionIDs.contains(answer.questionID) ? [] : answer.values
                            }
                        }
                    }
                    $0.resolvedAtMs = millis(resolution.resolvedAt)
                    if let receipt = receipt(record) { $0.receipt = receipt }
                }
            }
            $0.createdAtMs = millis(record.createdAt)
        }
    }

    static func decision(_ decision: VPDecision) throws -> RequestDecision {
        let kind: DecisionKind = switch decision.kind {
        case .accept: .accept
        case .acceptForSession: .acceptForSession
        case .decline: .decline
        case .declineForSession: .declineForSession
        case .cancel: .cancel
        case .answer: .answer
        default: throw DomainError(VPErrorCode.invalidArgument, ["field": "decision.kind"])
        }
        return RequestDecision(kind: kind, optionID: decision.optionID.isEmpty ? nil : decision.optionID,
                               feedback: decision.feedback.isEmpty ? nil : decision.feedback,
                               answers: decision.answers.map { .init(questionID: $0.questionID, values: $0.values) })
    }

    static func account(_ info: AccountInfo) -> VPAccountInfo {
        .with {
            $0.kind = info.kind
            $0.plan = info.plan ?? ""
            $0.usage = info.usage.map { window in
                .with {
                    $0.usedPercent = UInt32(exactly: window.usedPercent.rounded(.down)) ?? 0
                    if window.usedPercent != Double($0.usedPercent) { $0.preciseUsedPercent = window.usedPercent }
                    $0.windowMinutes = Int64(window.windowMinutes ?? 0)
                    $0.resetsAtMs = millis(window.resetsAt)
                    $0.scope = window.scope ?? ""
                    $0.kind = switch window.kind {
                    case .monthly: .monthly
                    case .spending: .spending
                    case nil: .regular
                    }
                    $0.usedAmount = window.usedAmount ?? ""
                    $0.limitAmount = window.limitAmount ?? ""
                    $0.remainingAmount = window.remainingAmount ?? ""
                    $0.details = window.details.map { detail in
                        .with {
                            $0.label = detail.label
                            $0.value = detail.value
                        }
                    }
                    $0.subtitle = window.subtitle ?? ""
                    $0.isBonus = window.isBonus
                }
            }
            if let credits = info.credits {
                $0.credits = .with {
                    $0.amount = credits.amount ?? ""
                    $0.unlimited = credits.unlimited
                    $0.available = credits.hasCredits
                }
            }
            $0.accountName = info.accountName ?? ""
            $0.accountNameKind = switch info.accountNameKind {
            case .email: .email
            case .username: .username
            case .id: .id
            case nil: .unspecified
            }
            $0.workspaceName = info.workspaceName ?? ""
            if let resetCredits = info.resetCredits {
                $0.resetCredits = .with {
                    $0.availableCount = UInt32(max(0, resetCredits.availableCount))
                    $0.items = resetCredits.items.map { item in
                        .with {
                            $0.title = item.title
                            $0.expiresAtMs = millis(item.expiresAt)
                        }
                    }
                }
            }
            $0.layout = switch info.layout {
            case .poolMatrix: .poolMatrix
            case .cadenceArcs: .cadenceArcs
            case .creditVault: .creditVault
            case .burnPace: .burnPace
            case .tieredRail: .tieredRail
            case .horizonTracks: .horizonTracks
            case .structuredStack: .structuredStack
            case nil: .unspecified
            }
            $0.accent = switch info.accent {
            case .indigo: .indigo
            case .emerald: .emerald
            case .violet: .violet
            case .amber: .amber
            case .cobalt: .cobalt
            case .cyan: .cyan
            case .terracotta: .terracotta
            case nil: .unspecified
            }
        }
    }

    static func instance(_ record: InstanceRecord) -> VPProviderInstance {
        .with {
            $0.id = record.id.rawValue
            $0.driver = record.driver
            $0.displayName = record.displayName ?? ""
            $0.state = switch record.state {
            case .checking: .checking
            case .notInstalled: .notInstalled
            case .installing: .installing
            case .notLoggedIn: .notLoggedIn
            case .loggingIn: .loggingIn
            case .ready: .ready
            case .updateAvailable: .updateAvailable
            case .versionTooLow: .versionTooLow
            case .cannotAutoUpdate: .cannotAutoUpdate
            case .error: .error
            case .unsupported: .unsupported
            }
            $0.version = record.version ?? ""
            $0.executablePath = record.executablePath ?? ""
            if let source = record.installSource {
                $0.installSource = switch source {
                case .standalone: .standalone
                case .homebrew: .homebrew
                case .packageManager: .packageManager
                case .versionManager: .versionManager
                case .unknown: .unknown
                }
            }
            $0.installedAppVersion = record.installedAppVersion ?? ""
            $0.availableVersion = record.availableVersion ?? ""
            $0.availableVersionChecked = record.availableVersionChecked == true
            if let account = record.account { $0.account = self.account(account) }
            $0.authMode = switch record.authMode {
            case .vendorCLI: .vendorCli
            case .apiKey: .apiKey
            case .cloudProvider: .cloudProvider
            case .partnerOAuth: .partnerOauth
            }
            $0.cloudProvider = record.cloudProvider ?? ""
            $0.models = record.models.map { model in
                .with {
                    $0.id = model.id
                    $0.displayName = model.displayName ?? ""
                    $0.isDefault = model.isDefault
                    $0.efforts = model.efforts
                    $0.defaultEffort = model.defaultEffort ?? ""
                    $0.hidden = model.hidden
                    $0.serviceTiers = model.serviceTiers.map { tier in
                        .with {
                            $0.id = tier.id
                            $0.displayName = tier.displayName ?? ""
                            $0.description_p = tier.description ?? ""
                        }
                    }
                    $0.defaultServiceTier = model.defaultServiceTier ?? ""
                    $0.providerID = model.providerID ?? ""
                    $0.providerName = model.providerName ?? ""
                    $0.promptLoginTarget = model.promptLoginTarget ?? ""
                    $0.sessionBinding = switch model.sessionBinding {
                    case .shared: .shared
                    case .perModel: .perModel
                    case .perModelAndEffort: .perModelAndEffort
                    }
                    $0.nonInteractiveApprovals = !model.supportsInteractiveApproval
                    $0.excludesExternalMcp = !model.supportsExternalMCP
                }
            }
            let capabilities = record.capabilities
            $0.capabilities = .with {
                $0.permissionModes = RuntimeMode.allCases.filter(capabilities.permissionModes.contains).map(mode)
                $0.supervisedReadOnly = capabilities.supervisedReadOnly == true
                $0.nativeCompactWindow = capabilities.nativeCompactWindow == true
                $0.toolFreeGeneration = capabilities.toolFreeGeneration == true
                $0.longRunningGoal = capabilities.longRunningGoal == true
                $0.reportsCacheExpiry = capabilities.reportsCacheExpiry == true
                $0.steer = capabilities.steer
                $0.resume = capabilities.resume
                $0.rollback = capabilities.rollback
                $0.fork = capabilities.fork
                $0.planMode = capabilities.planMode
                $0.modelSwitchInSession = capabilities.modelSwitchInSession
                $0.appAccountModelExamples = capabilities.appAccountModelExamples
                $0.accountLoginTargets = capabilities.accountLoginTargets
                $0.nativeHistoryInjection = capabilities.nativeHistoryInjection
                $0.systemInstructions = capabilities.systemInstructions
                $0.structuredOutput = capabilities.structuredOutput
                $0.imageInput = capabilities.imageInput
                $0.mcp = switch capabilities.mcp {
                case .none: .none
                case .stdio: .stdio
                case .http: .http
                }
                $0.nativeSubagents = capabilities.nativeSubagents
                $0.usageReporting = capabilities.usageReporting
                $0.accountUsage = capabilities.accountUsage
                $0.compaction = capabilities.compaction
                $0.isSynthetic = capabilities.isSynthetic
                $0.loginTargetKind = switch capabilities.loginTargetKind {
                case .accountPlan: .accountPlan
                case .region: .region
                case .modelProvider: .modelProvider
                }
                $0.apiKeyEnvVar = capabilities.apiKeyEnvVar ?? ""
                $0.cloudProviders = capabilities.cloudProviders ?? []
                $0.skillCommandPrefix = capabilities.skillCommandPrefix ?? ""
                $0.declineFeedbackInApproval = capabilities.declineFeedbackInApproval
                $0.modelProviders = capabilities.modelProviders.map { option in
                    VPModelProviderOption.with {
                        $0.id = option.id
                        $0.displayName = option.displayName
                        $0.accountLogin = option.accountLogin
                        $0.apiKeyEnvVar = option.apiKeyEnvVar ?? ""
                    }
                }
                $0.modeSupport = RuntimeMode.allCases.map { runtimeMode in
                    let support = capabilities.support(for: runtimeMode)
                    return VPRuntimeModeSupport.with {
                        $0.mode = mode(runtimeMode)
                        $0.nativeID = support.nativeID ?? ""
                        $0.nativeName = support.nativeName ?? ""
                        if let fallback = support.fallback { $0.fallback = mode(fallback) }
                    }
                }
            }
            if let error = record.error { $0.error = self.error(error) }
            $0.checkedAtMs = millis(record.checkedAt)
            $0.isDefault = record.isDefault
            $0.createdAtMs = millis(record.createdAt)
            $0.preferences = preferences(record.preferences)
            $0.slashCommands = record.slashCommands.map { command in
                .with {
                    $0.name = command.name
                    $0.description_p = command.description ?? ""
                    $0.inputHint = command.inputHint ?? ""
                    $0.kind = switch command.kind {
                    case .command: .command
                    case .skill: .skill
                    }
                }
            }
        }
    }

    static func preferences(_ vp: VPProviderPreferences) -> InstancePreferences {
        var preferences = InstancePreferences(
            defaultModel: vp.defaultModel.isEmpty ? nil : vp.defaultModel,
            defaultEffort: vp.defaultEffort.isEmpty ? nil : vp.defaultEffort,
            defaultServiceTier: vp.defaultServiceTier.isEmpty ? nil : vp.defaultServiceTier,
            defaultRuntimeMode: mode(vp.defaultRuntimeMode),
            showHiddenModels: vp.showHiddenModels
        )
        preferences.compactWindow = vp.compactWindow > 0 ? vp.compactWindow : nil
        preferences.idleCompactionMode = vp.idleCompactionMode.isEmpty ? nil : vp.idleCompactionMode
        preferences.fallbackInstanceID = InstanceID(validating: vp.fallbackInstanceID)
        preferences.autoSwitchOnLimit = vp.autoSwitchOnLimit ? true : nil
        preferences.autoSwitchAfterFailures = vp.autoSwitchAfterFailures > 0 ? Int(vp.autoSwitchAfterFailures) : nil
        return preferences
    }

    static func preferences(_ value: InstancePreferences) -> VPProviderPreferences {
        .with {
            $0.defaultModel = value.defaultModel ?? ""
            $0.defaultEffort = value.defaultEffort ?? ""
            $0.defaultServiceTier = value.defaultServiceTier ?? ""
            if let defaultMode = value.defaultRuntimeMode { $0.defaultRuntimeMode = mode(defaultMode) }
            $0.showHiddenModels = value.showHiddenModels
            if let window = value.compactWindow { $0.compactWindow = window }
            if let idleMode = value.idleCompactionMode { $0.idleCompactionMode = idleMode }
            if let fallback = value.fallbackInstanceID { $0.fallbackInstanceID = fallback.rawValue }
            $0.autoSwitchOnLimit = value.autoSwitchOnLimit == true
            if let failures = value.autoSwitchAfterFailures { $0.autoSwitchAfterFailures = UInt32(failures) }
        }
    }

    static func diff(_ result: DiffResult, source: VPDiffSource, turnID: TurnID?) -> VPDiffReadResponse {
        .with {
            $0.source = source
            $0.files = result.files.map { file in
                .with {
                    $0.path = file.path
                    $0.oldPath = file.oldPath ?? ""
                    $0.kind = switch file.kind {
                    case .added: .add
                    case .modified: .modify
                    case .deleted: .delete
                    case .renamed: .move
                    }
                    $0.binary = file.isBinary
                    $0.additions = UInt32(file.additions)
                    $0.deletions = UInt32(file.deletions)
                    $0.bodyOmitted = file.bodyOmitted
                    $0.hunks = file.hunks.map { hunk in
                        .with {
                            $0.oldStart = UInt32(hunk.oldStart)
                            $0.oldCount = UInt32(hunk.oldCount)
                            $0.newStart = UInt32(hunk.newStart)
                            $0.newCount = UInt32(hunk.newCount)
                            $0.section = hunk.section
                            $0.lines = hunk.lines.map { line in
                                .with {
                                    $0.kind = switch line.kind {
                                    case .context: .context
                                    case .added: .added
                                    case .removed: .removed
                                    }
                                    $0.oldNumber = UInt32(line.oldNumber ?? 0)
                                    $0.newNumber = UInt32(line.newNumber ?? 0)
                                    $0.text = line.text
                                    $0.noNewline = line.noNewline
                                }
                            }
                        }
                    }
                }
            }
            $0.stats = .with {
                $0.files = UInt32(result.files.count)
                $0.additions = UInt32(result.files.reduce(0) { $0 + $1.additions })
                $0.deletions = UInt32(result.files.reduce(0) { $0 + $1.deletions })
            }
            $0.turnID = turnID?.rawValue ?? ""
            $0.commit = result.commit ?? ""
            $0.commits = result.commits.map { commit in
                .with {
                    $0.sha = commit.sha
                    $0.subject = commit.subject
                    $0.author = commit.author
                    $0.committedAtMs = millis(commit.committedAt)
                }
            }
            $0.baseRef = result.baseRef ?? ""
        }
    }

    /// Attachments must already be resolved by `Blobs.resolve` (§9.6).
    static func message(_ input: VPMessageInput, attachments: [AttachmentRef]) -> MessageInput {
        MessageInput(text: input.text, clientMessageID: input.clientMessageID.isEmpty ? nil : input.clientMessageID, attachments: attachments,
                     threadRefs: input.threadRefs.compactMap { ThreadID(validating: $0) })
    }
}
