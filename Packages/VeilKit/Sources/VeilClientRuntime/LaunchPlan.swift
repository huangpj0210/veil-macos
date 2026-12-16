import Foundation
import VeilProtocol

/// Who executes a newly launched thread or task (MAC-16, RT-03).
public enum LaunchAssignee: Codable, Equatable, Hashable, Sendable {
    case agent(instanceID: String, model: String = "", options: [String: String] = [:])
    case member(id: String)

    public var isMember: Bool {
        if case .member = self { true } else { false }
    }

    public var memberID: String? {
        if case let .member(id) = self { id } else { nil }
    }

    public var selection: VPModelSelection? {
        guard case let .agent(instanceID, model, options) = self, !instanceID.isEmpty else { return nil }
        return VPModelSelection.with {
            $0.instanceID = instanceID
            $0.model = model
            $0.options = options
        }
    }

    public static func agent(_ selection: VPModelSelection) -> LaunchAssignee {
        .agent(instanceID: selection.instanceID, model: selection.model, options: selection.options)
    }
}

/// Whether the shared creation composer launches a freeform thread or a tracked task (MAC-17).
public enum LaunchIntent: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case thread
    case task
}

/// Persisted snapshot of a window's creation draft (MAC-20).
/// Attachments and thread references are intentionally excluded from disk persistence.
public struct LaunchDraftSnapshot: Codable, Equatable, Sendable {
    public var text: String
    public var acceptanceCriteria: String
    public var projectID: String
    public var assignee: LaunchAssignee?
    public var intent: LaunchIntent
    /// Explicit user override of worktree choice (`nil` means follow intent/project default).
    public var explicitWorkspaceMode: String?
    public var baseBranch: String
    public var runtimeModeRaw: Int
    public var orchestrated: Bool
    public var roleID: String

    public init(
        text: String = "",
        acceptanceCriteria: String = "",
        projectID: String = "",
        assignee: LaunchAssignee? = nil,
        intent: LaunchIntent = .thread,
        explicitWorkspaceMode: String? = nil,
        baseBranch: String = "",
        runtimeModeRaw: Int = VPRuntimeMode.autoAcceptEdits.rawValue,
        orchestrated: Bool = false,
        roleID: String = ""
    ) {
        self.text = text
        self.acceptanceCriteria = acceptanceCriteria
        self.projectID = projectID
        self.assignee = assignee
        self.intent = intent
        self.explicitWorkspaceMode = explicitWorkspaceMode
        self.baseBranch = baseBranch
        self.runtimeModeRaw = runtimeModeRaw
        self.orchestrated = orchestrated
        self.roleID = roleID
    }
}

/// Shared per-window creation draft for the launch page, Board and Members (MAC-15, MAC-20).
public struct LaunchDraft: Equatable, Sendable {
    public var text: String
    public var acceptanceCriteria: String
    public var projectID: String
    public var assignee: LaunchAssignee?
    public var intent: LaunchIntent
    /// Nil lets `LaunchPlan` choose the default (worktree for Git tasks, main for Git threads, scratch without project).
    public var explicitWorkspaceMode: VPWorkspaceMode?
    public var baseBranch: String
    public var runtimeMode: VPRuntimeMode
    public var orchestrated: Bool
    public var roleID: String
    public var attachments: [DraftAttachment]
    public var threadRefs: [DraftThreadRef]

    public init(
        text: String = "",
        acceptanceCriteria: String = "",
        projectID: String = "",
        assignee: LaunchAssignee? = nil,
        intent: LaunchIntent = .thread,
        explicitWorkspaceMode: VPWorkspaceMode? = nil,
        baseBranch: String = "",
        runtimeMode: VPRuntimeMode = .autoAcceptEdits,
        orchestrated: Bool = false,
        roleID: String = "",
        attachments: [DraftAttachment] = [],
        threadRefs: [DraftThreadRef] = []
    ) {
        self.text = text
        self.acceptanceCriteria = acceptanceCriteria
        self.projectID = projectID
        self.assignee = assignee
        self.intent = intent
        self.explicitWorkspaceMode = explicitWorkspaceMode
        self.baseBranch = baseBranch
        self.runtimeMode = runtimeMode
        self.orchestrated = orchestrated
        self.roleID = roleID
        self.attachments = attachments
        self.threadRefs = threadRefs
    }

    public init(snapshot: LaunchDraftSnapshot) {
        let mode = VPRuntimeMode(rawValue: snapshot.runtimeModeRaw) ?? .autoAcceptEdits
        let ws: VPWorkspaceMode? = switch snapshot.explicitWorkspaceMode {
        case "main": .main
        case "worktree": .worktree
        case "scratch": .scratch
        default: nil
        }
        self.init(
            text: snapshot.text,
            acceptanceCriteria: snapshot.acceptanceCriteria,
            projectID: snapshot.projectID,
            assignee: snapshot.assignee,
            intent: snapshot.intent,
            explicitWorkspaceMode: ws,
            baseBranch: snapshot.baseBranch,
            runtimeMode: mode == .unspecified ? .autoAcceptEdits : mode,
            orchestrated: snapshot.orchestrated,
            roleID: snapshot.roleID
        )
    }

    public var snapshot: LaunchDraftSnapshot {
        let ws: String? = switch explicitWorkspaceMode {
        case .main: "main"
        case .worktree: "worktree"
        case .scratch: "scratch"
        default: nil
        }
        return LaunchDraftSnapshot(
            text: text,
            acceptanceCriteria: acceptanceCriteria,
            projectID: projectID,
            assignee: assignee,
            intent: intent,
            explicitWorkspaceMode: ws,
            baseBranch: baseBranch,
            runtimeModeRaw: runtimeMode.rawValue,
            orchestrated: orchestrated,
            roleID: roleID
        )
    }

    public var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !acceptanceCriteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty || !threadRefs.isEmpty
    }

    public var effectiveIntent: LaunchIntent {
        assignee?.isMember == true ? .task : intent
    }

    /// An explicit creation choice keeps the window's draft. A member cannot run
    /// a plain thread, so let the editor resolve the default agent in that case.
    public mutating func prepareForLaunch(_ next: LaunchIntent) {
        if next != effectiveIntent || !hasContent {
            explicitWorkspaceMode = nil
            baseBranch = ""
        }
        if next == .thread, assignee?.isMember == true {
            assignee = nil
        }
        intent = next
    }

    public mutating func selectProject(_ id: String) {
        guard id != projectID else { return }
        projectID = id
        baseBranch = ""
        explicitWorkspaceMode = nil
    }

    /// The member picker, @ completion and guide all use the same intent and workspace rules.
    public mutating func assignMember(_ id: String) {
        assignee = .member(id: id)
        intent = .task
        orchestrated = false
        explicitWorkspaceMode = nil
    }

    /// A starter is always editable. Never replace existing work, even a criteria-only draft.
    public mutating func fillExample(requirements: String, criteria: String) {
        guard !hasContent, assignee?.isMember == true else { return }
        text = requirements
        acceptanceCriteria = criteria
    }

    /// Clears transient message body and attachments after a successful launch, keeping parameter choices.
    public mutating func clearBodyAfterSend() {
        text = ""
        acceptanceCriteria = ""
        attachments = []
        threadRefs = []
    }
}

/// Device-local persistence for the window's creation draft (MAC-20).
public enum LaunchDraftStorage {
    public static let defaultKey = "launch.draft.v1"

    public static func load(from defaults: UserDefaults = .standard, key: String = defaultKey) -> LaunchDraft {
        guard let data = defaults.data(forKey: key),
              let snapshot = try? JSONDecoder().decode(LaunchDraftSnapshot.self, from: data) else {
            return LaunchDraft()
        }
        return LaunchDraft(snapshot: snapshot)
    }

    public static func save(_ draft: LaunchDraft, to defaults: UserDefaults = .standard, key: String = defaultKey) {
        guard let data = try? JSONEncoder().encode(draft.snapshot) else { return }
        defaults.set(data, forKey: key)
    }

    public static func clear(from defaults: UserDefaults = .standard, key: String = defaultKey) {
        defaults.removeObject(forKey: key)
    }
}

/// Pure request builder and default resolver shared by Home, New Thread, Board New Task,
/// Members Assign Task, Quick Entry, and Onboarding (RT-03, MAC-15..21).
public enum LaunchPlan {
    public enum ValidationError: Error, Equatable, Sendable {
        case emptyPrompt
        case missingAssignee
        case memberNotFound
        case agentNotReady
        case projectNotFound
        case attachmentsPending
    }

    public enum Output: Equatable, Sendable {
        case thread(VPThreadCreateRequest)
        case task(VPTaskCreateRequest)
    }

    public struct Resolved: Equatable, Sendable {
        public var effectiveIntent: LaunchIntent
        public var intentLockedToTask: Bool
        public var workspaceMode: VPWorkspaceMode
        public var effectiveRuntimeMode: VPRuntimeMode
        public var isGitProject: Bool
        public var member: VPTeamMember?
        public var provider: VPProviderInstance?
        public var validationError: ValidationError?

        public var canSubmit: Bool { validationError == nil }
    }

    /// Resolves effective intent, workspace, permission mode, and validation state for UI rendering & submission.
    public static func resolve(
        draft: LaunchDraft,
        projects: [String: VPProject],
        providers: [String: VPProviderInstance],
        members: [String: VPTeamMember],
        forceTaskIntent: Bool = false,
        requireRunnable: Bool = true
    ) -> Resolved {
        let project = draft.projectID.isEmpty ? nil : projects[draft.projectID]
        let isGit = project?.isGitRepo == true
        let intentLocked = forceTaskIntent || (draft.assignee?.isMember == true)
        let effectiveIntent: LaunchIntent = forceTaskIntent ? .task : draft.effectiveIntent

        let workspaceMode: VPWorkspaceMode
        if project == nil {
            workspaceMode = .scratch
        } else if !isGit {
            workspaceMode = .main
        } else if let explicit = draft.explicitWorkspaceMode, explicit == .main || explicit == .worktree {
            workspaceMode = explicit
        } else {
            // MAC-18 & HS-05: Git task defaults to worktree; Git thread defaults to main.
            workspaceMode = effectiveIntent == .task ? .worktree : .main
        }

        var member: VPTeamMember?
        var provider: VPProviderInstance?
        var effectiveMode = draft.runtimeMode == .unspecified ? .autoAcceptEdits : draft.runtimeMode
        var validationError: ValidationError?

        if !draft.projectID.isEmpty, project == nil {
            validationError = .projectNotFound
        } else if draft.attachments.contains(where: { !$0.isReady }) {
            validationError = .attachmentsPending
        } else if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.attachments.isEmpty {
            validationError = .emptyPrompt
        }

        switch draft.assignee {
        case let .member(id):
            member = members[id]
            if let m = member {
                let candidates = [m.selection.instanceID] + m.fallbacks.map(\.instanceID)
                let runnable = candidates.compactMap { providers[$0] }.first(where: \.isReady)
                provider = runnable ?? providers[m.selection.instanceID]
                if m.ceiling != .unspecified {
                    effectiveMode = clamp(effectiveMode, ceiling: m.ceiling)
                }
                if requireRunnable, runnable == nil, validationError == nil {
                    validationError = .agentNotReady
                }
            } else if validationError == nil {
                validationError = .memberNotFound
            }
        case let .agent(instanceID, _, _):
            provider = providers[instanceID]
            if requireRunnable {
                if provider == nil || provider?.isReady != true {
                    if validationError == nil { validationError = .agentNotReady }
                }
            } else if provider == nil, validationError == nil {
                validationError = .missingAssignee
            }
        case nil:
            if requireRunnable, validationError == nil {
                validationError = .missingAssignee
            }
        }

        return Resolved(
            effectiveIntent: effectiveIntent,
            intentLockedToTask: intentLocked,
            workspaceMode: workspaceMode,
            effectiveRuntimeMode: effectiveMode,
            isGitProject: isGit,
            member: member,
            provider: provider,
            validationError: validationError
        )
    }

    /// Builds either a `VPThreadCreateRequest` or a `VPTaskCreateRequest` from the draft.
    public static func build(
        draft: LaunchDraft,
        source: VPTaskSource,
        projects: [String: VPProject],
        providers: [String: VPProviderInstance],
        members: [String: VPTeamMember],
        forceTaskIntent: Bool = false,
        startNow: Bool = true,
        explicitTitle: String? = nil,
        defaultSelection: (VPProviderInstance) -> VPModelSelection = { AgentsDirectory.defaultSelection(for: $0) }
    ) -> Result<Output, ValidationError> {
        let resolved = resolve(
            draft: draft,
            projects: projects,
            providers: providers,
            members: members,
            forceTaskIntent: forceTaskIntent,
            requireRunnable: startNow
        )
        if let error = resolved.validationError {
            return .failure(error)
        }

        let trimmedText = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let uploadedAttachments = draft.attachments.compactMap(\.attachment)
        let refIDs = draft.threadRefs.map(\.id)

        switch resolved.effectiveIntent {
        case .thread:
            guard let provider = resolved.provider else { return .failure(.agentNotReady) }
            let selection = draft.assignee?.selection ?? defaultSelection(provider)
            let req = VPThreadCreateRequest.with {
                $0.projectID = draft.projectID
                $0.workspaceMode = resolved.workspaceMode
                if resolved.workspaceMode == .worktree, !draft.baseBranch.isEmpty {
                    $0.baseBranch = draft.baseBranch
                }
                $0.workMode = draft.orchestrated ? .orchestrated : .direct
                $0.runtimeMode = resolved.effectiveRuntimeMode
                $0.selection = selection
                $0.initialMessage = .with {
                    $0.text = trimmedText
                    $0.attachments = uploadedAttachments
                    $0.threadRefs = refIDs
                }
            }
            return .success(.thread(req))

        case .task:
            let req = VPTaskCreateRequest.with {
                $0.projectID = draft.projectID
                if let explicitTitle, !explicitTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    $0.title = explicitTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                $0.requirements = trimmedText
                $0.acceptanceCriteria = draft.acceptanceCriteria.trimmingCharacters(in: .whitespacesAndNewlines)
                $0.attachments = uploadedAttachments
                $0.threadRefs = refIDs
                switch draft.assignee {
                case let .member(id):
                    $0.assigneeMemberID = id
                case let .agent(instanceID, model, options):
                    if !instanceID.isEmpty {
                        $0.assigneeSelection = .with {
                            $0.instanceID = instanceID
                            $0.model = model
                            $0.options = options
                        }
                    }
                case nil:
                    break
                }
                $0.source = source
                $0.launch = .with {
                    $0.workspaceMode = resolved.workspaceMode
                    if resolved.workspaceMode == .worktree, !draft.baseBranch.isEmpty {
                        $0.baseBranch = draft.baseBranch
                    }
                    $0.runtimeMode = resolved.effectiveRuntimeMode
                    $0.workMode = draft.assignee?.isMember == true ? .direct : (draft.orchestrated ? .orchestrated : .direct)
                }
                $0.startNow = startNow
            }
            return .success(.task(req))
        }
    }

    /// Convenience helper for surfaces that always create an ordinary thread (QuickEntry, Onboarding) (MAC-21).
    public static func buildThreadRequest(
        text: String,
        projectID: String,
        provider: VPProviderInstance,
        mode: VPRuntimeMode = .supervised,
        workspaceMode: VPWorkspaceMode? = nil,
        projects: [String: VPProject],
        selection: VPModelSelection? = nil
    ) -> Result<VPThreadCreateRequest, ValidationError> {
        let sel = selection ?? AgentsDirectory.defaultSelection(for: provider)
        let draft = LaunchDraft(
            text: text,
            projectID: projectID,
            assignee: .agent(sel),
            intent: .thread,
            explicitWorkspaceMode: workspaceMode,
            runtimeMode: mode
        )
        switch build(draft: draft, source: VPTaskSource(), projects: projects,
                     providers: [provider.id: provider], members: [:]) {
        case let .success(.thread(req)): return .success(req)
        case .success(.task): return .failure(.missingAssignee)
        case let .failure(err): return .failure(err)
        }
    }

    /// Strips a leading or inline `@member` mention token after the user picks a member via `@` completion (MAC-16).
    public static func removingAtToken(in text: String, range: Range<String.Index>) -> String {
        var copy = text
        copy.replaceSubrange(range, with: "")
        // Collapse double spaces introduced at the removal site without disturbing newlines.
        while copy.contains("  ") {
            copy = copy.replacingOccurrences(of: "  ", with: " ")
        }
        return copy.trimmingCharacters(in: CharacterSet(charactersIn: " "))
    }

    private static func clamp(_ requested: VPRuntimeMode, ceiling: VPRuntimeMode) -> VPRuntimeMode {
        let rank: (VPRuntimeMode) -> Int = { mode in
            switch mode {
            case .supervised: 0
            case .autoAcceptEdits: 1
            case .fullAccess: 2
            default: 1
            }
        }
        return rank(requested) <= rank(ceiling) ? requested : ceiling
    }
}
