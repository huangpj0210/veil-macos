import Foundation
import VeilProtocol

extension WorkspaceState {
    public var branch: String? {
        if case let .ready(_, branch, _) = self { return branch }
        return nil
    }

    public var isGit: Bool {
        if case let .ready(_, _, isGit) = self { return isGit }
        return false
    }
}

public enum TaskStage: String, Codable, Sendable, CaseIterable {
    case todo
    case inProgress
    case needsYou
    case awaitingReview
    case done
    case cancelled

    public var isTerminal: Bool { self == .done || self == .cancelled }
}

public enum TaskSubstate: String, Codable, Sendable, CaseIterable {
    case none
    case unassigned
    case assigneeUnavailable
    case running
    case queued
    case preparing
    case paused
    case waitingChildren
    case childNeedsYou
    case needsApproval
    case needsAnswer
    case needsGate
    case needsHandback
    case failed
    case limited
    case cannotRun
    case interrupted
    case accepted
    case returned
}

public enum TaskIntegrationState: String, Codable, Sendable, CaseIterable {
    case unmerged
    case applied
    case merged
    case prOpened
}

public enum TaskEvidenceLevel: String, Codable, Sendable, CaseIterable {
    case none
    case selfReport
    case turnCommands
    case hostVerified
    case hostVerifyFailed
}

public enum TaskRoundTrigger: String, Codable, Sendable {
    case initial
    case changesRequested
    case resumed
    case continued
}

public enum TaskRoundOutcome: String, Codable, Sendable {
    case running
    case delivered
    case changesRequested
    case paused
    case failed
    case cancelled
}

public enum TaskReviewVerdict: String, Codable, Sendable {
    case accepted
    case changesRequested
}

public struct TaskMemberAssignee: Codable, Sendable, Equatable {
    public var memberID: String
    public var memberName: String
    public var memberRevision: Int
    public var selection: ModelSelection?
    public var ceiling: RuntimeMode
    public var canDelegate: Bool
    public var usedFallback: Bool
    public var fallbackFrom: String?
    public var driver: String?
    public var model: String?

    public init(memberID: String, memberName: String, memberRevision: Int = 0, selection: ModelSelection? = nil,
                ceiling: RuntimeMode = .auto, canDelegate: Bool = true, usedFallback: Bool = false,
                fallbackFrom: String? = nil, driver: String? = nil, model: String? = nil) {
        self.memberID = memberID
        self.memberName = memberName
        self.memberRevision = memberRevision
        self.selection = selection
        self.ceiling = ceiling
        self.canDelegate = canDelegate
        self.usedFallback = usedFallback
        self.fallbackFrom = fallbackFrom
        self.driver = driver
        self.model = model
    }

    public func asRoleAssignment(fallbackSelection: ModelSelection? = nil) -> RoleAssignment? {
        guard let sel = selection ?? fallbackSelection else { return nil }
        var role = RoleAssignment(id: "member:\(memberID)", selection: sel, ceiling: ceiling,
                                  readOnly: false, isolated: false, instructions: "", concurrent: 1, fallback: usedFallback)
        role.member = MemberRef(id: memberID, name: memberName, revision: memberRevision, canDelegate: canDelegate)
        return role
    }
}

public enum TaskAssignee: Codable, Sendable, Equatable {
    case member(TaskMemberAssignee)
    case agent(selection: ModelSelection, driver: String?, model: String?)

    public var memberID: String? {
        if case let .member(m) = self { return m.memberID }
        return nil
    }

    public var selection: ModelSelection? {
        switch self {
        case let .member(m): m.selection
        case let .agent(selection, _, _): selection
        }
    }

    public var driver: String? {
        switch self {
        case let .member(m): m.driver
        case let .agent(_, driver, _): driver
        }
    }

    public var model: String? {
        switch self {
        case let .member(m): m.model
        case let .agent(_, _, model): model
        }
    }
}

public enum TaskSource: Codable, Sendable, Equatable {
    case home
    case thread(ThreadID)
    case chatMessage(chatID: ThreadID, messageItemID: ItemID)
    case chatComposer(chatID: ThreadID)
    case member(memberID: String)
    case board
    case delegation(parentThreadID: ThreadID, sourceTurnID: TurnID)

    public var chatID: ThreadID? {
        switch self {
        case let .chatMessage(chatID, _), let .chatComposer(chatID): chatID
        default: nil
        }
    }
}

public struct TaskLaunchOptions: Codable, Sendable, Equatable {
    public var workspaceMode: WorkspaceMode
    public var baseBranch: String?
    public var runtimeMode: RuntimeMode
    public var workMode: WorkMode

    public init(workspaceMode: WorkspaceMode = .worktree, baseBranch: String? = nil,
                runtimeMode: RuntimeMode = .autoAcceptEdits, workMode: WorkMode = .direct) {
        self.workspaceMode = workspaceMode
        self.baseBranch = baseBranch
        self.runtimeMode = runtimeMode
        self.workMode = workMode
    }
}

public struct TaskHostVerification: Codable, Sendable, Equatable {
    public var actionID: String
    public var commandName: String
    public var commandDigest: String
    public var exitCode: Int32
    public var durationMs: Int64
    public var checkpoint: String?
    public var ranAt: Date
    public var invalidated: Bool

    public init(actionID: String = "verify", commandName: String, commandDigest: String, exitCode: Int32,
                durationMs: Int64, checkpoint: String?, ranAt: Date, invalidated: Bool = false) {
        self.actionID = actionID
        self.commandName = commandName
        self.commandDigest = commandDigest
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.checkpoint = checkpoint
        self.ranAt = ranAt
        self.invalidated = invalidated
    }
}

public struct TaskCommandEvidence: Codable, Sendable, Equatable {
    public var itemID: ItemID
    public var command: String
    public var exitCode: Int32
    public var durationMs: Int64
    public var afterLastFileChange: Bool

    public init(itemID: ItemID, command: String, exitCode: Int32, durationMs: Int64, afterLastFileChange: Bool) {
        self.itemID = itemID
        self.command = command
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.afterLastFileChange = afterLastFileChange
    }
}

public struct TaskRoundRecord: Codable, Sendable, Equatable {
    public var id: TaskRoundID
    public var taskID: TaskID
    public var number: Int
    public var trigger: TaskRoundTrigger
    public var startTurnID: TurnID?
    public var startItemID: ItemID?
    public var endTurnID: TurnID?
    public var driver: String
    public var selection: ModelSelection
    public var memberID: String?
    public var memberName: String?
    public var usedFallback: Bool
    public var fallbackFrom: String?
    public var startedAt: Date
    public var completedAt: Date?
    public var outcome: TaskRoundOutcome
    public var reviewComment: String?
}

public struct TaskDeliveryRecord: Codable, Sendable, Equatable {
    public var id: TaskDeliveryID
    public var taskID: TaskID
    public var roundNumber: Int
    public var turnID: TurnID?
    public var checkpoint: String?
    public var baseCheckpoint: String?
    public var workspaceMode: WorkspaceMode
    public var isGit: Bool
    public var attributedPaths: [String]?
    public var changeStats: ChangeStats?
    public var summary: String?
    public var finalReplyItemID: ItemID?
    public var finalReplyText: String?
    public var hostVerification: TaskHostVerification?
    public var commandEvidence: [TaskCommandEvidence]
    public var hasChanges: Bool
    public var superseded: Bool
    public var createdAt: Date

    public var evidenceLevel: TaskEvidenceLevel {
        if let verify = hostVerification, !verify.invalidated {
            return verify.exitCode == 0 ? .hostVerified : .hostVerifyFailed
        }
        if !commandEvidence.isEmpty {
            return .turnCommands
        }
        if let summary, !summary.isEmpty {
            return .selfReport
        }
        if let finalReplyText, !finalReplyText.isEmpty {
            return .selfReport
        }
        return .none
    }
}

public struct TaskReviewRecord: Codable, Sendable, Equatable {
    public var id: TaskReviewID
    public var taskID: TaskID
    public var deliveryID: TaskDeliveryID
    public var verdict: TaskReviewVerdict
    public var comment: String?
    public var createdAt: Date
    public var reverted: Bool
}

public struct TaskRecord: Codable, Sendable, Equatable {
    public var id: TaskID
    public var projectID: ProjectID?
    public var title: String
    public var userRenamed: Bool
    public var requirements: String
    public var acceptanceCriteria: String
    public var attachments: [AttachmentRef]
    public var threadRefs: [ThreadID]
    public var assignee: TaskAssignee?
    public var source: TaskSource
    public var parentTaskID: TaskID?
    public var launch: TaskLaunchOptions
    public var threadID: ThreadID?
    public var stage: TaskStage
    public var substate: TaskSubstate
    public var statusError: DomainError?
    public var blockingRequestID: RequestID?
    public var roundCount: Int
    public var currentRound: TaskRoundRecord?
    public var currentDelivery: TaskDeliveryRecord?
    public var latestReview: TaskReviewRecord?
    public var integration: TaskIntegrationState
    public var integrationPRURL: String?
    public var integrationPRNumber: UInt32?
    public var isDelegatedSubtask: Bool
    public var hasChanges: Bool
    public var archived: Bool
    public var cancelled: Bool
    public var settledTurnID: TurnID?
    public var branch: String?
    public var workspacePath: String?
    public var workspaceMode: WorkspaceMode
    public var isGit: Bool
    public var createdAt: Date
    public var startedAt: Date?
    public var deliveredAt: Date?
    public var completedAt: Date?
    public var archivedAt: Date?
    public var updatedAt: Date
    public var blockedSince: Date?

    public var isActiveInShell: Bool { !archived && !stage.isTerminal }
}

public struct NewTask: Sendable, Equatable {
    public var projectID: ProjectID?
    public var title: String?
    public var requirements: String
    public var acceptanceCriteria: String
    public var attachments: [AttachmentRef]
    public var threadRefs: [ThreadID]
    public var assignee: TaskAssignee?
    public var source: TaskSource
    public var parentTaskID: TaskID?
    public var launch: TaskLaunchOptions
    public var trackThreadID: ThreadID?
    public var isDelegatedSubtask: Bool

    public init(projectID: ProjectID?, title: String? = nil, requirements: String, acceptanceCriteria: String = "",
                attachments: [AttachmentRef] = [], threadRefs: [ThreadID] = [], assignee: TaskAssignee? = nil,
                source: TaskSource = .home, parentTaskID: TaskID? = nil, launch: TaskLaunchOptions = TaskLaunchOptions(),
                trackThreadID: ThreadID? = nil, isDelegatedSubtask: Bool = false) {
        self.projectID = projectID
        self.title = title
        self.requirements = requirements
        self.acceptanceCriteria = acceptanceCriteria
        self.attachments = attachments
        self.threadRefs = threadRefs
        self.assignee = assignee
        self.source = source
        self.parentTaskID = parentTaskID
        self.launch = launch
        self.trackThreadID = trackThreadID
        self.isDelegatedSubtask = isDelegatedSubtask
    }
}

public enum TaskCommand: Sendable, Equatable {
    case create(NewTask, start: NewThread?)
    case start(taskID: TaskID, spec: NewThread, assignee: TaskAssignee)
    case update(taskID: TaskID, title: String?, requirements: String?, acceptanceCriteria: String?,
                setAssignee: Bool, assignee: TaskAssignee?, setProject: Bool, projectID: ProjectID?,
                launch: TaskLaunchOptions?)
    case deliver(taskID: TaskID, checkpoint: String?, stats: ChangeStats?, attributedPaths: [String]?,
                 summary: String?, finalReplyItemID: ItemID?, finalReplyText: String?,
                 commandEvidence: [TaskCommandEvidence])
    case enrichDelivery(taskID: TaskID, deliveryID: TaskDeliveryID, summary: String?,
                        finalReplyItemID: ItemID?, finalReplyText: String?, commandEvidence: [TaskCommandEvidence])
    case review(taskID: TaskID, deliveryID: TaskDeliveryID, verdict: TaskReviewVerdict,
                comment: String?, followUp: MessageInput?)
    case cancel(taskID: TaskID)
    case reopen(taskID: TaskID)
    case untrack(taskID: TaskID)
    case archive(taskID: TaskID)
    case recordVerification(taskID: TaskID, deliveryID: TaskDeliveryID, result: TaskHostVerification)
    case recordIntegration(taskID: TaskID, integration: TaskIntegrationState, prURL: String?, prNumber: UInt32?)
    case clearDeletedMember(memberID: String)
}

/// Rule-based short title formatter used immediately at thread/task creation
/// and as deterministic fallback when model-based generation is unavailable (HS-09, THR-17).
public enum ShortTitleFormatter {
    private static let cjkPrefixes = [
        "请帮我", "麻烦帮我", "帮忙", "请帮忙", "请你", "帮我", "请", "麻烦", "能否帮我", "能不能帮我",
        "可以帮我", "我想让你", "我想要", "我想", "需要你", "需要",
    ]
    private static let latinPrefixes = [
        "please help me ", "can you help me ", "could you help me ", "would you please ",
        "please ", "can you ", "could you ", "help me ", "i want you to ", "i need you to ",
        "i want to ", "i need to ", "let's ", "lets ",
    ]

    public static func make(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmed
        var text = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        // Take first sentence.
        if let boundary = text.firstIndex(where: { "。！？!?;\n".contains($0) }) {
            let prefix = String(text[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { text = prefix }
        } else if let dotRange = text.range(of: ". ") {
            let prefix = String(text[..<dotRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { text = prefix }
        }
        // Strip leading markdown bullets / headings.
        while text.hasPrefix("#") || text.hasPrefix("-") || text.hasPrefix("*") || text.hasPrefix(">") {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        // Strip leading polite / imperative prefixes (up to 2 passes).
        for _ in 0..<2 {
            var stripped = false
            for prefix in cjkPrefixes where text.hasPrefix(prefix) && text.count > prefix.count {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                stripped = true
                break
            }
            if stripped { continue }
            let lower = text.lowercased()
            for prefix in latinPrefixes where lower.hasPrefix(prefix) && text.count > prefix.count {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                stripped = true
                break
            }
            if !stripped { break }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Budget: 24 CJK units (= 48 Latin half-width units).
        var units = 0
        var out = ""
        for ch in text {
            let weight = ch.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) ? 2 : 1
            if units + weight > 48 {
                return out.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            }
            out.append(ch)
            units += weight
        }
        return out
    }
}

/// Pure stage derivation function implementing doc 06 §5.2 top-to-bottom.
public enum TaskDerivation {
    public struct Result: Sendable, Equatable {
        public var stage: TaskStage
        public var substate: TaskSubstate
        public var statusError: DomainError?
        public var blockingRequestID: RequestID?
    }

    public static func derive(task: TaskRecord, state: EngineState) -> Result {
        // 1. Cancelled
        if task.cancelled {
            return Result(stage: .cancelled, substate: .none, statusError: nil, blockingRequestID: nil)
        }
        // 2. Accepted review, or delegated subtask auto-completed with no changes
        if let review = task.latestReview, !review.reverted, review.verdict == .accepted {
            return Result(stage: .done, substate: .accepted, statusError: nil, blockingRequestID: nil)
        }
        if task.isDelegatedSubtask, let threadID = task.threadID,
           let thread = state.threads[threadID], thread.delegation?.returned == true,
           thread.delegation?.cancelled != true, !task.hasChanges,
           let lastTurnID = thread.lastTurnID, state.turns[lastTurnID]?.status == .completed {
            return Result(stage: .done, substate: .returned, statusError: nil, blockingRequestID: nil)
        }
        // 3. No main thread -> Todo
        guard let threadID = task.threadID, let thread = state.threads[threadID] else {
            let sub: TaskSubstate
            if task.assignee == nil {
                sub = .unassigned
            } else if case let .agent(selection, _, _) = task.assignee,
                      let inst = state.instances[selection.instance], !inst.state.isRunnable {
                sub = .assigneeUnavailable
            } else if case let .member(member) = task.assignee,
                      let sel = member.selection,
                      let inst = state.instances[sel.instance], !inst.state.isRunnable {
                sub = .assigneeUnavailable
            } else {
                sub = .none
            }
            return Result(stage: .todo, substate: sub, statusError: task.statusError, blockingRequestID: nil)
        }

        // Open requests: separate requests owned by this thread vs forwarded from children (ENG-12).
        let ownOpen = state.requests.values
            .filter { $0.status == .open && $0.threadID == thread.id }
            .sorted { $0.id < $1.id }
        let childOpen = state.requests.values
            .filter { $0.status == .open && $0.presentThreadID == thread.id && $0.threadID != thread.id }
            .sorted { $0.id < $1.id }

        // 4. Waiting on own request -> Needs You
        if let req = ownOpen.first {
            let sub: TaskSubstate = switch req.kind {
            case .gate: .needsGate
            case .question, .mcpElicitation: .needsAnswer
            case .browserHandoff: .needsHandback
            default: .needsApproval
            }
            return Result(stage: .needsYou, substate: sub, statusError: nil, blockingRequestID: req.id)
        }
        if thread.status == .waitingHandback && ownOpen.isEmpty && childOpen.isEmpty {
            return Result(stage: .needsYou, substate: .needsHandback, statusError: nil, blockingRequestID: nil)
        }

        // 5. Waiting ONLY on forwarded child request -> In Progress (childNeedsYou)
        if !childOpen.isEmpty {
            return Result(stage: .inProgress, substate: .childNeedsYou, statusError: nil, blockingRequestID: nil)
        }

        // 6. Failure / cannotRun / limited / interrupted by restart -> Needs You
        switch thread.status {
        case .failed:
            return Result(stage: .needsYou, substate: .failed, statusError: thread.statusError, blockingRequestID: nil)
        case .cannotRun:
            return Result(stage: .needsYou, substate: .cannotRun, statusError: thread.statusError, blockingRequestID: nil)
        case .limited:
            return Result(stage: .needsYou, substate: .limited, statusError: thread.statusError, blockingRequestID: nil)
        case .interrupted:
            return Result(stage: .needsYou, substate: .interrupted, statusError: thread.statusError, blockingRequestID: nil)
        default:
            break
        }

        // 7. Queued / preparing / starting / running -> In Progress
        switch thread.status {
        case .queued:
            return Result(stage: .inProgress, substate: .queued, statusError: nil, blockingRequestID: nil)
        case .preparing:
            return Result(stage: .inProgress, substate: .preparing, statusError: nil, blockingRequestID: nil)
        case .starting, .running:
            return Result(stage: .inProgress, substate: .running, statusError: nil, blockingRequestID: nil)
        default:
            break
        }

        // 8. Thread idle, still has unreturned delegated children -> In Progress (waitingChildren)
        let hasPendingChildren = state.threads.values.contains { $0.parentThreadID == thread.id && $0.delegation?.returned == false }
        if hasPendingChildren {
            return Result(stage: .inProgress, substate: .waitingChildren, statusError: nil, blockingRequestID: nil)
        }

        // 9. Thread idle, current round has an unsuperseded delivery -> Awaiting Review
        //    (Covers both automatic turn settlement and manual "deliver current" from a paused state.)
        if let delivery = task.currentDelivery, !delivery.superseded {
            return Result(stage: .awaitingReview, substate: .none, statusError: nil, blockingRequestID: nil)
        }

        // 10. Thread idle, last turn stopped by user -> In Progress (paused)
        if let lastTurnID = thread.lastTurnID, let lastTurn = state.turns[lastTurnID],
           lastTurn.status == .interrupted, lastTurn.error?.code != VPErrorCode.turnInterruptedByRestart {
            return Result(stage: .inProgress, substate: .paused, statusError: nil, blockingRequestID: nil)
        }

        // 11. Otherwise (bound, no completed turn/delivery yet) -> In Progress (preparing)
        return Result(stage: .inProgress, substate: .preparing, statusError: nil, blockingRequestID: nil)
    }
}
