import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Result of submitting `LaunchComposerView`.
enum LaunchOutcome: Equatable {
    case thread(threadID: String, background: Bool, assigneeName: String)
    case task(taskID: String, threadID: String, assigneeName: String, started: Bool)
}

/// Shared creation composer used by the launch page, Board and Members (MAC-15 ~ MAC-20).
struct LaunchComposerView: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let source: VPTaskSource
    var initialProject: String? = nil
    var initialMemberID: String? = nil
    var forceTaskIntent: Bool = false
    /// When true (e.g. Board Todo "+" sheet), primary action saves as Todo and secondary button starts immediately (MA-84).
    var defaultSaveAsTodo: Bool = false
    var onDispatched: ((LaunchOutcome) -> Void)? = nil

    @AppStorage("new.last.project") private var lastProject = ""
    @AppStorage("new.last.instance") private var lastInstance = ""
    @AppStorage("new.last.worktree") private var lastWorktree = false
    @AppStorage("new.last.mode") private var lastMode = VPRuntimeMode.autoAcceptEdits.rawValue
    @AppStorage("new.last.selection") private var lastSelection = ""

    @State private var projectBranches: [String] = []
    @State private var orchestration: VPOrchestratorState?
    @State private var route: VPModelSelection?
    @State private var delivery: VPDelivery = .queue
    @State private var showCriteria = false
    @State private var editorFocused = false
    @FocusState private var criteriaFocused: Bool
    private var isLaunchPage: Bool { !forceTaskIntent }
    @State private var working = false
    @State private var pendingModeChange: ModeChangeConfirmation?
    @State private var threadAttempt = FormAttempt<VPThreadCreateRequest>()
    @State private var taskAttempt = FormAttempt<VPTaskCreateRequest>()
    @State private var confirmation: LaunchOutcome?
    @State private var hasInitializedDefaults = false
    @State private var blockedSendNotice = false

    private static let unresolvedPromptProjectID = "__veil_unresolved_prompt_project__"

    private enum SelectionIssue: Hashable {
        case missingAgent
        case agentNotReady(String)
        case missingMember
        case memberAgentNotReady(String)
        case missingProject
    }

    private var projects: [VPProject] {
        host.shell.projects.values.sorted {
            let lhs = $0.displayName(in: host.shell.projects)
            let rhs = $1.displayName(in: host.shell.projects)
            let cmp = lhs.localizedStandardCompare(rhs)
            return cmp == .orderedSame
                ? $0.rootPath.localizedStandardCompare($1.rootPath) == .orderedAscending
                : cmp == .orderedAscending
        }
    }
    private var providers: [VPProviderInstance] {
        ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady))
    }
    private var membersByID: [String: VPTeamMember] {
        Dictionary(uniqueKeysWithValues: host.team.members.map { ($0.id, $0) })
    }
    private var draft: LaunchDraft { window.launchDraft }
    private var resolved: LaunchPlan.Resolved {
        LaunchPlan.resolve(
            draft: draft,
            projects: host.shell.projects,
            providers: host.shell.providers,
            members: membersByID,
            forceTaskIntent: forceTaskIntent,
            requireRunnable: !defaultSaveAsTodo
        )
    }
    private var project: VPProject? { host.shell.projects[draft.projectID] }
    private var currentSelection: VPModelSelection {
        if let sel = draft.assignee?.selection, !sel.instanceID.isEmpty { return sel }
        if let member = resolved.member { return member.selection }
        if let provider = resolved.provider { return AgentsDirectory.defaultSelection(for: provider) }
        return VPModelSelection()
    }
    private var isTaskIntent: Bool { resolved.effectiveIntent == .task }
    private var readyProviderIDs: [String] { providers.map(\.id) }
    private var hasInvalidProject: Bool {
        host.shell.hasSnapshot && !draft.projectID.isEmpty && host.shell.projects[draft.projectID] == nil
    }
    private var selectionIssues: [SelectionIssue] {
        var issues: [SelectionIssue] = []
        if hasInvalidProject {
            issues.append(.missingProject)
        }
        switch draft.assignee {
        case let .agent(instanceID, _, _):
            if host.shell.hasSnapshot {
                if instanceID.isEmpty || host.shell.providers[instanceID] == nil {
                    issues.append(.missingAgent)
                } else if let inst = host.shell.providers[instanceID], !inst.isReady {
                    issues.append(.agentNotReady(VeilLabels.instance(inst)))
                }
            }
        case let .member(memberID):
            if host.team.hasSnapshot {
                if let member = membersByID[memberID] {
                    if host.shell.hasSnapshot {
                        let candidates = [member.selection.instanceID] + member.fallbacks.map(\.instanceID)
                        let hasRunnable = candidates.contains { host.shell.providers[$0]?.isReady == true }
                        if !hasRunnable {
                            issues.append(.memberAgentNotReady(member.name))
                        }
                    }
                } else {
                    issues.append(.missingMember)
                }
            }
        case nil:
            break
        }
        return issues
    }
    private var displayedSelectionIssues: [SelectionIssue] {
        selectionIssues.filter { issue in
            switch issue {
            case .missingProject, .missingMember:
                return true
            case .missingAgent, .agentNotReady, .memberAgentNotReady:
                return !providers.isEmpty || draft.hasContent
            }
        }
    }
    private func isTargetReady(startNow: Bool) -> Bool {
        guard host.shell.hasSnapshot else { return false }
        if !draft.projectID.isEmpty, host.shell.projects[draft.projectID] == nil {
            return false
        }
        switch draft.assignee {
        case let .member(memberID):
            guard host.team.hasSnapshot, let member = membersByID[memberID] else { return false }
            if startNow {
                let candidates = [member.selection.instanceID] + member.fallbacks.map(\.instanceID)
                return candidates.contains { host.shell.providers[$0]?.isReady == true }
            }
            return true
        case let .agent(instanceID, _, _):
            guard !instanceID.isEmpty, let provider = host.shell.providers[instanceID] else { return false }
            return startNow ? provider.isReady : true
        case nil:
            return !startNow
        }
    }
    private var canSubmitPrimary: Bool {
        isTargetReady(startNow: !(defaultSaveAsTodo && isTaskIntent))
    }
    private var canStartNow: Bool {
        guard !working, host.connection == .connected, host.shell.hasSnapshot else { return false }
        if case .member = draft.assignee, !host.team.hasSnapshot { return false }
        let plan = LaunchPlan.resolve(
            draft: draft,
            projects: host.shell.projects,
            providers: host.shell.providers,
            members: membersByID,
            forceTaskIntent: forceTaskIntent,
            requireRunnable: true
        )
        return plan.canSubmit
    }
    private var canEditComposer: Bool {
        guard !working, host.connection == .connected else { return false }
        return canSubmitPrimary || draft.hasContent || !displayedSelectionIssues.isEmpty
    }

    var body: some View {
        @Bindable var window = window
        let textBinding = Binding(
            get: { window.launchDraft.text },
            set: { window.launchDraft.text = $0 }
        )
        let attachmentsBinding = Binding(
            get: { window.launchDraft.attachments },
            set: { window.launchDraft.attachments = $0 }
        )
        let refsBinding = Binding(
            get: { window.launchDraft.threadRefs },
            set: { window.launchDraft.threadRefs = $0 }
        )
        let roleBinding = Binding(
            get: { window.launchDraft.roleID },
            set: { window.launchDraft.roleID = $0 }
        )
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: isLaunchPage ? 0 : 8) {
                ComposerCard(
                    draft: textBinding,
                    attachments: attachmentsBinding,
                    threadRefs: refsBinding,
                    roleID: roleBinding,
                    roles: resolved.member == nil ? OrchestrationRecommendations.selectable(orchestration) : [],
                    route: $route,
                    reviewComments: .constant([]),
                    browserPageRefs: .constant([]),
                    browserAnnotations: .constant([]),
                    workspace: project?.rootPath,
                    fileThreadID: nil,
                    projectID: draft.projectID.isEmpty ? nil : draft.projectID,
                    placeholder: placeholder,
                    provider: resolved.provider,
                    mode: resolved.effectiveRuntimeMode,
                    selection: currentSelection,
                    inThread: false,
                    running: false,
                    enabled: canEditComposer,
                    submissionEnabled: canSubmitPrimary,
                    delivery: $delivery,
                    focusRequest: window.focusRequest,
                    changeMode: { window.launchDraft.runtimeMode = $0 },
                    changeSelection: chooseAgentSelection,
                    send: { submit(background: false, startNow: !defaultSaveAsTodo) },
                    sendBackground: (isTaskIntent || !canSubmitPrimary) ? nil : { submit(background: true, startNow: true) },
                    stop: {},
                    selectedMember: resolved.member,
                    assignMember: assignMember,
                    sendLabel: isTaskIntent ? String(localized: defaultSaveAsTodo ? "launch.save_todo" : "launch.dispatch") : nil,
                    embeddedFocus: isLaunchPage ? $editorFocused : nil
                ) {
                    if defaultSaveAsTodo && isTaskIntent {
                        Button("launch.start_now") {
                            submit(background: false, startNow: true)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(!canStartNow)
                    }
                }

                if isTaskIntent && (showCriteria || !draft.acceptanceCriteria.isEmpty) {
                    ComposerCriteriaField(text: $window.launchDraft.acceptanceCriteria, expanded: $showCriteria,
                                          focus: $criteriaFocused, embedded: isLaunchPage)
                }

                if isLaunchPage { Divider().padding(.horizontal, 2) }
                parameterRow
                    .padding(.vertical, isLaunchPage ? 9 : 0)
                    .padding(.horizontal, isLaunchPage ? 6 : 0)
            }
            .background {
                if isLaunchPage { LaunchComposerSurface(focused: editorFocused || criteriaFocused) }
            }

            if isLaunchPage {
                taskTracking
            }

            if let member = resolved.member {
                memberRuntimeHint(member)
            }

            if let confirmation {
                LaunchConfirmationBar(outcome: confirmation) { self.confirmation = nil }
            }

            ForEach(displayedSelectionIssues, id: \.self) { issue in
                selectionIssueBanner(issue)
            }

            if providers.isEmpty, host.shell.hasSnapshot {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(VeilTheme.warning)
                    Text("new.no_agent").font(.system(size: 12.5)).foregroundStyle(VeilTheme.secondaryText)
                    Button("banner.open_agents") { window.go(.agents) }.buttonStyle(SecondaryCapsuleStyle())
                }
                .padding(.horizontal, 6)
            }
        }
        .confirmModeChange($pendingModeChange)
        .task(id: "\(draft.projectID)|\(host.shell.hasSnapshot)|\(project != nil)|\(host.isConnected)|\(host.orchestrationRevision)") {
            orchestration = nil
            guard host.shell.hasSnapshot, draft.projectID.isEmpty || project != nil else {
                return
            }
            let config = await host.orchestration(project: draft.projectID)
            guard !Task.isCancelled else { return }
            orchestration = config
        }
        .task(id: "\(draft.projectID)|\(resolved.workspaceMode == .worktree)|\(project?.isGitRepo == true)|\(host.connection == .connected)") {
            guard !draft.projectID.isEmpty, resolved.workspaceMode == .worktree, project?.isGitRepo == true, host.connection == .connected else {
                projectBranches = []
                return
            }
            projectBranches = []
            if let response: VPGitBranchesResponse = try? await host.request(.gitBranches, VPGitBranchesRequest.with {
                $0.projectID = draft.projectID
            }), !Task.isCancelled {
                projectBranches = response.branches
                if !draft.baseBranch.isEmpty, !response.branches.contains(draft.baseBranch) {
                    window.launchDraft.baseBranch = ""
                }
            }
        }
        .onAppear {
            reconcileDraftWithSnapshot()
            applyPendingPromptLink()
        }
        .onChange(of: host.shell.hasSnapshot) { _, hasSnapshot in
            guard hasSnapshot else { return }
            reconcileDraftWithSnapshot()
            applyPendingPromptLink()
        }
        .onChange(of: host.team.hasSnapshot) { _, hasSnapshot in
            guard hasSnapshot else { return }
            reconcileDraftWithSnapshot()
        }
        .onChange(of: host.shell.providers.keys.sorted()) {
            reconcileDraftWithSnapshot()
        }
        .onChange(of: readyProviderIDs) {
            reconcileDraftWithSnapshot()
        }
        .onChange(of: draft.assignee == nil) { _, needsAgent in
            if needsAgent { applyDefaultAgentIfAvailable() }
        }
        .onChange(of: host.shell.projects.keys.sorted()) {
            reconcileDraftWithSnapshot()
        }
        .onChange(of: host.team.members.map(\.id)) {
            reconcileDraftWithSnapshot()
        }
        .onChange(of: selectionIssues) {
            blockedSendNotice = false
        }
        .onChange(of: window.pendingPromptLink) {
            applyPendingPromptLink()
        }
    }

    // MARK: Parameter Row

    private var parameterRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                primaryParameterControls
                if isLaunchPage { Spacer(minLength: 4) }
                secondaryParameterControls
                if !isLaunchPage { Spacer(minLength: 0) }
            }
            .fixedSize(horizontal: !isLaunchPage, vertical: false)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    primaryParameterControls
                    Spacer(minLength: 0)
                }
                if hasSecondaryParameterControls {
                    HStack(spacing: 6) {
                        secondaryParameterControls
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private var primaryParameterControls: some View {
        if isLaunchPage && host.shell.projects.isEmpty && !hasInvalidProject {
            LaunchAddProjectButton()
        } else {
            projectMenu.frame(maxWidth: 180, alignment: .leading)
        }
        if !isLaunchPage && showsOrchestration {
            workModePicker
        }
    }

    private var showsOrchestration: Bool { resolved.member == nil && host.isConnected }

    private var hasSecondaryParameterControls: Bool {
        project?.isGitRepo == true || showsAddCriteriaButton || (isLaunchPage && showsOrchestration)
    }

    private var showsAddCriteriaButton: Bool {
        isTaskIntent && !showCriteria && draft.acceptanceCriteria.isEmpty
    }

    @ViewBuilder
    private var secondaryParameterControls: some View {
        if project?.isGitRepo == true {
            workspaceMenu
                .fixedSize(horizontal: true, vertical: false)
            if resolved.workspaceMode == .worktree {
                baseBranchMenu
                    .frame(maxWidth: 180, alignment: .leading)
            }
        }
        if isLaunchPage && showsOrchestration { workModePicker }
        if showsAddCriteriaButton {
            Button { showCriteria = true } label: {
                Label("launch.criteria.add", systemImage: "plus")
                    .font(.system(size: 12.5))
                    .foregroundStyle(isLaunchPage ? VeilTheme.link : VeilTheme.secondaryText)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .fixedSize()
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
        }
    }

    private var taskTracking: some View {
        let locked = resolved.intentLockedToTask
        let hint: LocalizedStringKey = locked ? "launch.member.intent_help" : "launch.intent.help"
        let tracking = Binding(
            get: { isTaskIntent },
            set: { enabled in
                guard !locked else { return }
                window.launchDraft.prepareForLaunch(enabled ? .task : .thread)
            }
        )
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Toggle("thread.action.convert_to_task", isOn: tracking)
                .toggleStyle(.checkbox)
                .fixedSize()
                .disabled(locked || working)
                .accessibilityHint(Text(hint))
                .accessibilityIdentifier("launch.intent")
            Text(hint)
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .padding(.top, 3)
    }

    private var projectMenu: some View {
        let projectBinding = Binding<String>(
            get: { window.launchDraft.projectID },
            set: { next in
                window.launchDraft.selectProject(next)
                if !next.isEmpty { lastProject = next }
            }
        )
        let projectIcon = hasInvalidProject ? "exclamationmark.triangle" : (draft.projectID.isEmpty ? "tray" : "folder")
        let projectLabel: String
        if let project {
            projectLabel = project.displayName(in: host.shell.projects)
        } else if hasInvalidProject {
            projectLabel = String(localized: "launch.project.unavailable", defaultValue: "Unavailable Project")
        } else {
            projectLabel = String(localized: "new.project.scratch")
        }
        let projectAccessibility = project.map {
            $0.rootPath.isEmpty ? projectLabel : "\(projectLabel), \($0.rootPath)"
        } ?? projectLabel
        return Menu {
            Picker(selection: projectBinding) {
                Text("new.project.scratch").tag("")
                ForEach(projects, id: \.id) { item in
                    let itemLabel = item.displayName(in: host.shell.projects)
                    Text(verbatim: itemLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(Text(verbatim: item.rootPath.isEmpty ? itemLabel : "\(itemLabel), \(item.rootPath)"))
                        .tag(item.id)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
            Divider()
            Button("sidebar.add_project") {
                Task { if let id = await ProjectPicker.choose(host: host) { projectBinding.wrappedValue = id } }
            }
        } label: {
            Chip(icon: projectIcon, text: projectLabel)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help(project.map { Text(verbatim: $0.rootPath.isEmpty ? projectLabel : $0.rootPath) } ?? Text("new.project"))
        .accessibilityLabel(Text(verbatim: projectAccessibility))
    }

    private var workModePicker: some View {
        WorkModePicker(mode: draft.orchestrated ? .orchestrated : .direct,
                       selection: currentSelection, config: orchestration,
                       select: changeWorkMode) { _ in EmptyView() }
            .disabled(working)
    }

    private var workspaceMenu: some View {
        let wsBinding = Binding<Bool>(
            get: { resolved.workspaceMode == .worktree },
            set: { isWT in
                window.launchDraft.explicitWorkspaceMode = isWT ? .worktree : .main
                lastWorktree = isWT
            }
        )
        return Menu {
            Picker(selection: wsBinding) {
                Label("new.workspace.main", systemImage: "laptopcomputer").tag(false)
                Label("new.workspace.worktree", systemImage: "arrow.triangle.branch").tag(true)
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: resolved.workspaceMode == .worktree ? "arrow.triangle.branch" : "laptopcomputer",
                 text: String(localized: resolved.workspaceMode == .worktree ? "new.workspace.worktree" : "new.workspace.main"))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("new.workspace"))
    }

    private var baseBranchMenu: some View {
        let branchBinding = Binding<String>(
            get: { window.launchDraft.baseBranch },
            set: { window.launchDraft.baseBranch = $0 }
        )
        let label = draft.baseBranch.isEmpty ? String(localized: "new.base_branch.head") : draft.baseBranch
        return Menu {
            Picker(selection: branchBinding) {
                Text("new.base_branch.head").tag("")
                ForEach(projectBranches, id: \.self) { branch in
                    Text(verbatim: branch).tag(branch)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: "point.topleft.down.curvedto.point.bottomright.up", text: label)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help(draft.baseBranch.isEmpty ? Text("new.base_branch.help") : Text(verbatim: label))
    }

    private func memberRuntimeHint(_ member: VPTeamMember) -> some View {
        let inst = resolved.provider
        let agentName = inst.map(VeilLabels.instance) ?? member.selection.instanceID
        let modelName = ([member.selection] + member.fallbacks).first { $0.instanceID == inst?.id }?.model
        let ceiling = VeilLabels.mode(resolved.effectiveRuntimeMode)
        let parts = [agentName, modelName, ceiling].compactMap { $0 }.filter { !$0.isEmpty }
        return HStack(spacing: 6) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.secondaryText)
            Text(verbatim: parts.joined(separator: " · "))
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Text(verbatim: "·")
                .foregroundStyle(VeilTheme.tertiaryText)
            if isLaunchPage {
                if inst?.isSynthetic == true {
                    Text("guide.replay")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                } else {
                    Button("team.action.open_chat") {
                        Task { await window.openChat(with: member, host: host) }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                    .disabled(!host.isConnected)
                }
            } else {
                Text("launch.member.chat_hint")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
    }

    private func selectionIssueBanner(_ issue: SelectionIssue) -> some View {
        let emphasized = blockedSendNotice
        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(emphasized ? VeilTheme.danger : VeilTheme.warning)
            Text(verbatim: issueMessage(for: issue))
                .font(.system(size: 12.5))
                .foregroundStyle(emphasized ? VeilTheme.primaryText : VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            switch issue {
            case .missingAgent, .agentNotReady:
                if !providers.isEmpty {
                    Button {
                        if case .missingAgent = issue {
                            window.launchDraft.orchestrated = false
                        }
                        applyDefaultAgentIfAvailable()
                    } label: {
                        Text(verbatim: String(localized: "launch.issue.use_default_agent", defaultValue: "Use Default"))
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            case .missingMember:
                EmptyView()
            case .memberAgentNotReady:
                if !providers.isEmpty {
                    Button("banner.open_agents") { window.go(.agents) }
                        .buttonStyle(SecondaryCapsuleStyle())
                }
            case .missingProject:
                Button("new.project.scratch") {
                    window.launchDraft.projectID = ""
                    window.launchDraft.baseBranch = ""
                    window.launchDraft.explicitWorkspaceMode = nil
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            (emphasized ? VeilTheme.danger : VeilTheme.warning).opacity(emphasized ? 0.1 : 0.07),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder((emphasized ? VeilTheme.danger : VeilTheme.warning).opacity(emphasized ? 0.45 : 0.25))
        )
    }

    private func issueMessage(for issue: SelectionIssue) -> String {
        switch issue {
        case .missingAgent:
            return String(
                localized: "launch.issue.missing_agent",
                defaultValue: "The saved agent is no longer available. Choose another agent before sending."
            )
        case let .agentNotReady(name):
            if defaultSaveAsTodo && isTaskIntent {
                return "\(name) — " + String(
                    localized: "launch.issue.agent_not_ready_todo",
                    defaultValue: "Agent is not ready. You can save as Todo, or choose a ready agent to start now."
                )
            }
            return "\(name) — " + String(
                localized: "launch.issue.agent_not_ready",
                defaultValue: "Agent is not ready. Choose another agent before sending."
            )
        case .missingMember:
            return String(
                localized: "launch.issue.missing_member",
                defaultValue: "The assigned member is no longer available. Choose another assignee before sending."
            )
        case let .memberAgentNotReady(memberName):
            if defaultSaveAsTodo && isTaskIntent {
                return "\(memberName) — " + String(
                    localized: "launch.issue.member_agent_not_ready_todo",
                    defaultValue: "Assigned member's agent is not ready. You can save as Todo, or choose another assignee to start now."
                )
            }
            return "\(memberName) — " + String(
                localized: "launch.issue.member_agent_not_ready",
                defaultValue: "Assigned member's agent is not ready. Choose another assignee or check Agents before sending."
            )
        case .missingProject:
            return String(
                localized: "launch.issue.missing_project",
                defaultValue: "The saved project is no longer available. Choose another project or Scratch before sending."
            )
        }
    }

    private var placeholder: String {
        if let member = resolved.member {
            return String(localized: "launch.placeholder.member \(member.name)")
        }
        if isLaunchPage {
            if !isTaskIntent { return String(localized: "home.placeholder.thread") }
            return host.team.members.isEmpty ? String(localized: "home.placeholder.result")
                : String(localized: "home.placeholder.task")
        }
        if !host.team.members.isEmpty {
            return String(localized: "launch.placeholder.at_member")
        }
        return resolved.provider.map { String(localized: "composer.placeholder.agent \(VeilLabels.instance($0))") }
            ?? String(localized: "composer.placeholder")
    }

    // MARK: Actions

    private func assignMember(_ member: VPTeamMember) {
        window.launchDraft.assignMember(member.id)
    }

    private func chooseAgentSelection(_ next: VPModelSelection) {
        guard let target = host.shell.providers[next.instanceID], target.isReady else { return }
        let proposed = AgentsDirectory.supportedRuntimeMode(draft.runtimeMode, for: target)
        let apply = {
            window.launchDraft.assignee = .agent(next)
            window.launchDraft.runtimeMode = proposed
            lastInstance = next.instanceID
            if let encoded = try? next.jsonString() { lastSelection = encoded }
        }
        if proposed != draft.runtimeMode {
            pendingModeChange = ModeChangeConfirmation(from: draft.runtimeMode, to: proposed, target: target, selection: next, apply: apply)
        } else {
            apply()
        }
    }

    private func changeWorkMode(_ mode: VPWorkMode) {
        if mode == .orchestrated {
            guard let profile = orchestration?.effective, profile.hasPrimary,
                  host.shell.providers[profile.primary.instanceID]?.isReady == true else { return }
            window.launchDraft.assignee = .agent(profile.primary)
        }
        window.launchDraft.orchestrated = mode == .orchestrated
    }

    private func applyDefaultAgentIfAvailable() {
        guard !providers.isEmpty else { return }
        let savedSel = try? VPModelSelection(jsonString: lastSelection)
        let savedMode = VPRuntimeMode(rawValue: lastMode) ?? .autoAcceptEdits
        let currentProject = host.shell.projects[window.launchDraft.projectID]
        let defaults = NewThreadDefaultsResolver.resolve(
            project: currentProject,
            providers: providers,
            lastInstanceID: lastInstance,
            lastSelection: savedSel,
            lastWorktree: lastWorktree,
            lastMode: savedMode
        )
        if !defaults.instanceID.isEmpty {
            let nextAssignee = LaunchAssignee.agent(defaults.selection)
            if window.launchDraft.assignee != nextAssignee {
                window.launchDraft.assignee = nextAssignee
            }
            if window.launchDraft.runtimeMode != defaults.runtimeMode {
                window.launchDraft.runtimeMode = defaults.runtimeMode
            }
        }
    }

    private func reconcileDraftWithSnapshot() {
        if let initialMemberID, !initialMemberID.isEmpty, membersByID[initialMemberID] != nil {
            if window.launchDraft.assignee != .member(id: initialMemberID) {
                window.launchDraft.assignee = .member(id: initialMemberID)
                window.launchDraft.intent = .task
            }
        }

        if host.shell.hasSnapshot {
            let currentProjectID = window.launchDraft.projectID
            let projectMissing = !currentProjectID.isEmpty && host.shell.projects[currentProjectID] == nil
            let preserveProject = currentProjectID == Self.unresolvedPromptProjectID || draft.hasContent
            if !preserveProject, let initialProject, !initialProject.isEmpty, host.shell.projects[initialProject] != nil, !hasInitializedDefaults {
                if currentProjectID != initialProject {
                    window.launchDraft.projectID = initialProject
                    window.launchDraft.baseBranch = ""
                    window.launchDraft.explicitWorkspaceMode = nil
                }
            } else if projectMissing {
                if !draft.hasContent, currentProjectID != Self.unresolvedPromptProjectID {
                    let fallback: String
                    if let initialProject, !initialProject.isEmpty, host.shell.projects[initialProject] != nil {
                        fallback = initialProject
                    } else if !lastProject.isEmpty, host.shell.projects[lastProject] != nil {
                        fallback = lastProject
                    } else {
                        fallback = projects.first?.id ?? ""
                    }
                    window.launchDraft.projectID = fallback
                    window.launchDraft.baseBranch = ""
                    window.launchDraft.explicitWorkspaceMode = nil
                }
            } else if currentProjectID.isEmpty, !hasInitializedDefaults, !draft.hasContent,
                      !(source.kind == .home && draft.assignee?.isMember == true) {
                // A guided blank task can explicitly target Scratch even with saved projects.
                if !lastProject.isEmpty, host.shell.projects[lastProject] != nil {
                    window.launchDraft.projectID = lastProject
                } else if let first = projects.first?.id {
                    window.launchDraft.projectID = first
                }
            }
        }

        switch window.launchDraft.assignee {
        case nil:
            if host.shell.hasSnapshot {
                applyDefaultAgentIfAvailable()
            }
        case let .agent(instanceID, _, _):
            if host.shell.hasSnapshot {
                let provider = instanceID.isEmpty ? nil : host.shell.providers[instanceID]
                let invalid = provider == nil || provider?.isReady != true
                if invalid, !draft.hasContent {
                    if !providers.isEmpty {
                        if provider == nil { window.launchDraft.orchestrated = false }
                        applyDefaultAgentIfAvailable()
                    } else if provider == nil {
                        window.launchDraft.assignee = nil
                        window.launchDraft.orchestrated = false
                    }
                }
            }
        case let .member(memberID):
            if host.team.hasSnapshot, membersByID[memberID] == nil, initialMemberID != memberID {
                if !draft.hasContent, host.shell.hasSnapshot {
                    if !providers.isEmpty {
                        applyDefaultAgentIfAvailable()
                    } else {
                        window.launchDraft.assignee = nil
                    }
                }
            }
        }

        if host.shell.hasSnapshot && (!providers.isEmpty || !host.team.members.isEmpty) {
            hasInitializedDefaults = true
        }
    }

    private func applyPendingPromptLink() {
        guard host.shell.hasSnapshot, pendingModeChange == nil,
              case let .newThread(projectQuery, prompt, driver, model, requestedMode, requestedWorktree) = window.pendingPromptLink else {
            return
        }
        window.pendingPromptLink = nil
        if let query = projectQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            let nextProjectID = VPProject.resolvePromptProject(query, in: host.shell.projects)?.id
                ?? Self.unresolvedPromptProjectID
            if window.launchDraft.projectID != nextProjectID {
                window.launchDraft.projectID = nextProjectID
                window.launchDraft.baseBranch = ""
                window.launchDraft.explicitWorkspaceMode = nil
            }
        }
        if let driver, let match = providers.first(where: {
            $0.driver.caseInsensitiveCompare(driver) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(driver) == .orderedSame
                || $0.id == driver
        }) {
            var sel = AgentsDirectory.defaultSelection(for: match)
            if let model, let found = match.models.first(where: {
                $0.id.caseInsensitiveCompare(model) == .orderedSame || $0.displayName.caseInsensitiveCompare(model) == .orderedSame
            }) {
                sel.model = found.id
            }
            window.launchDraft.assignee = .agent(sel)
        }
        if let requestedMode { window.launchDraft.runtimeMode = requestedMode }
        if let requestedWorktree { window.launchDraft.explicitWorkspaceMode = requestedWorktree ? .worktree : .main }
        if let prompt, !prompt.isEmpty { window.launchDraft.text = prompt }
    }

    private func submit(background: Bool, startNow: Bool) {
        guard !working else { return }
        guard isTargetReady(startNow: startNow) else {
            blockedSendNotice = true
            return
        }
        let built = LaunchPlan.build(
            draft: draft,
            source: source,
            projects: host.shell.projects,
            providers: host.shell.providers,
            members: membersByID,
            forceTaskIntent: forceTaskIntent,
            startNow: startNow
        )
        guard case let .success(output) = built else {
            if case let .failure(error) = built, error != .emptyPrompt, error != .attachmentsPending {
                blockedSendNotice = true
            }
            return
        }
        blockedSendNotice = false

        working = true
        Task {
            defer { working = false }
            switch output {
            case var .thread(req):
                req.initialMessage.clientMessageID = UUID().uuidString
                let cmdID = threadAttempt.command(for: req)
                guard let id = await host.createThread(req, commandID: cmdID) else { return }
                threadAttempt.clear()
                if !draft.projectID.isEmpty { lastProject = draft.projectID }
                if let sel = draft.assignee?.selection {
                    lastInstance = sel.instanceID
                    if let encoded = try? sel.jsonString() { lastSelection = encoded }
                }
                lastMode = resolved.effectiveRuntimeMode.rawValue
                window.launchDraft.clearBodyAfterSend()
                let outcome = LaunchOutcome.thread(threadID: id, background: background,
                                                   assigneeName: resolved.provider.map(VeilLabels.instance) ?? "")
                onDispatched?(outcome)
                if background {
                    confirmation = outcome
                } else {
                    window.go(.thread(id))
                }

            case let .task(req):
                let cmdID = taskAttempt.command(for: req)
                guard let detail = await host.createTask(req, commandID: cmdID) else { return }
                taskAttempt.clear()
                if !draft.projectID.isEmpty { lastProject = draft.projectID }
                lastMode = resolved.effectiveRuntimeMode.rawValue
                let name = resolved.member?.name ?? resolved.provider.map(VeilLabels.instance) ?? ""
                window.launchDraft.clearBodyAfterSend()
                showCriteria = false
                let outcome = LaunchOutcome.task(taskID: detail.summary.id, threadID: detail.summary.threadID,
                                                 assigneeName: name, started: startNow)
                confirmation = outcome
                onDispatched?(outcome)
            }
        }
    }
}

struct LaunchConfirmationBar: View {
    @Environment(WindowModel.self) private var window
    let outcome: LaunchOutcome
    let dismiss: () -> Void

    var body: some View {
        switch outcome {
        case let .thread(threadID, _, name):
            banner(taskID: nil, threadID: threadID, assigneeName: name, started: true)
        case let .task(taskID, threadID, name, started):
            banner(taskID: taskID, threadID: threadID, assigneeName: name, started: started)
        }
    }

    private func banner(taskID: String?, threadID: String, assigneeName: String, started: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(VeilTheme.added)
            if started {
                Text("launch.dispatched \(assigneeName)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
            } else {
                Text("launch.saved_todo")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
            }
            Spacer(minLength: 4)
            if !threadID.isEmpty {
                Button("launch.open_thread") {
                    dismiss()
                    window.go(.thread(threadID))
                }
                .buttonStyle(SecondaryCapsuleStyle())
            } else if let taskID {
                Button("task.action.details") {
                    dismiss()
                    window.presentedTaskID = taskID
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("action.close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }
}
