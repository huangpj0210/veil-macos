import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// THR-01 as a page, not a sheet: the prompt box in the middle of the window
/// with project and workspace below it; the agent, model and options come
/// from the composer's model picker. Only modes the agent natively supports
/// are offered (PRV-07, APR-01). Choices default to the last ones.
struct NewThreadPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let initialProject: String?

    @AppStorage("new.last.project") private var lastProject = ""
    @AppStorage("new.last.instance") private var lastInstance = ""
    @AppStorage("new.last.worktree") private var lastWorktree = false
    @AppStorage("new.last.mode") private var lastMode = VPRuntimeMode.autoAcceptEdits.rawValue
    /// Model and options last used with `lastInstance`, as VP JSON.
    @AppStorage("new.last.selection") private var lastSelection = ""

    @State private var projectID = ""
    @State private var instanceID = ""
    @State private var worktree = false
    @State private var baseBranch = ""
    @State private var projectBranches: [String] = []
    @State private var mode: VPRuntimeMode = .autoAcceptEdits
    @State private var selection = VPModelSelection()
    @State private var draft = ""
    @State private var attachments: [ComposerAttachment] = []
    @State private var threadRefs: [ComposerThreadRef] = []
    @State private var roleID = ""
    @State private var orchestration: VPOrchestratorState?
    @State private var orchestrated = false
    @State private var showPresets = false
    @State private var route: VPModelSelection?
    @State private var delivery: VPDelivery = .queue
    @State private var attempt = FormAttempt<VPThreadCreateRequest>()
    @State private var working = false
    @State private var pendingModeChange: ModeChangeConfirmation?
    @State private var hasInitializedDefaults = false
    @State private var skipNextProjectOverride = false

    private var projects: [VPProject] { host.shell.projects.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private var providers: [VPProviderInstance] { ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady)) }
    private var provider: VPProviderInstance? { host.shell.providers[instanceID] }
    private var project: VPProject? { host.shell.projects[projectID] }

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                HStack(spacing: 7) {
                    Image(systemName: "square.and.pencil").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                    Text("sidebar.new_thread").font(.system(size: 13, weight: .medium)).foregroundStyle(VeilTheme.primaryText)
                }
            } trailing: { EmptyView() }

            VStack(spacing: 0) {
                Spacer(minLength: 16)
                VStack(alignment: .leading, spacing: 8) {
                    Text("new.title")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 16)
                        .accessibilityAddTraits(.isHeader)
                    ComposerCard(draft: $draft, attachments: $attachments, threadRefs: $threadRefs, roleID: $roleID, roles: OrchestrationRecommendations.selectable(orchestration), route: $route, reviewComments: .constant([]), browserPageRefs: .constant([]), browserAnnotations: .constant([]),
                                 workspace: project?.rootPath, fileThreadID: nil, projectID: projectID.isEmpty ? nil : projectID, placeholder: placeholder, provider: provider, mode: mode,
                                 selection: selection, inThread: false, running: false,
                                 enabled: !working && provider != nil && host.connection == .connected,
                                 delivery: $delivery, focusRequest: window.focusRequest,
                                 changeMode: { mode = $0 }, changeSelection: choose, send: { start(background: false) }, sendBackground: { start(background: true) }, stop: {}) { EmptyView() }
                    HStack(spacing: 4) {
                        projectMenu
                        if host.isConnected {
                            Menu {
                                Button("orchestration.direct") { orchestrated = false }
                                Button("orchestration.mode") { enableOrchestration() }
                                    .disabled(orchestration?.effective.hasPrimary != true)
                                Divider()
                                Button("orchestration.configure") { showPresets = true }
                            } label: {
                                Chip(icon: orchestrated ? "person.3" : "person",
                                     text: orchestrated ? String(localized: "orchestration.mode") : String(localized: "orchestration.direct"))
                            }
                            .menuStyle(.borderlessButton).fixedSize()
                        }
                        if project?.isGitRepo == true {
                            Rectangle().fill(VeilTheme.separator).frame(width: 1, height: 14)
                            workspaceMenu.guide(worktree ? .worktree : nil)
                            if worktree {
                                baseBranchMenu
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    if providers.isEmpty, host.shell.hasSnapshot {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(VeilTheme.warning)
                            Text("new.no_agent").font(.system(size: 12.5)).foregroundStyle(VeilTheme.secondaryText)
                            Button("banner.open_agents") { window.go(.agents) }.buttonStyle(SecondaryCapsuleStyle())
                        }
                        .padding(.horizontal, 6)
                    }
                }
                .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
                Spacer(minLength: 16)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 72)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $showPresets) { OrchestrationEditor() }
        .confirmModeChange($pendingModeChange)
        .task(id: "\(projectID)|\(host.isConnected)|\(host.orchestrationRevision)") {
            let config = await host.orchestration(project: projectID)
            guard !Task.isCancelled else { return }
            orchestration = config
            if config?.settings.defaultMode == .orchestrated { enableOrchestration() }
            else { orchestrated = false }
        }
        .task(id: "\(projectID)|\(worktree)|\(project?.isGitRepo == true)|\(host.connection == .connected)") {
            guard !projectID.isEmpty, worktree, project?.isGitRepo == true, host.connection == .connected else {
                projectBranches = []
                return
            }
            if let response: VPGitBranchesResponse = try? await host.request(.gitBranches, VPGitBranchesRequest.with {
                $0.projectID = projectID
            }), !Task.isCancelled {
                projectBranches = response.branches
                if !baseBranch.isEmpty, !response.branches.contains(baseBranch) {
                    baseBranch = ""
                }
            }
        }
        .onAppear {
            chooseDefaults(preserveExisting: hasInitializedDefaults)
            applyPendingPromptLink()
        }
        .onChange(of: projectID) {
            roleID = ""
            baseBranch = ""
            projectBranches = []
            orchestration = nil
            orchestrated = false
            if skipNextProjectOverride {
                skipNextProjectOverride = false
                return
            }
            applyProjectOverrides()
        }
        .onChange(of: host.shell.hasSnapshot) { _, hasSnapshot in
            guard hasSnapshot else { return }
            chooseDefaults(preserveExisting: hasInitializedDefaults)
            applyPendingPromptLink()
        }
        .onChange(of: host.shell.providers.keys.sorted()) {
            chooseDefaults(preserveExisting: hasInitializedDefaults)
            applyPendingPromptLink()
        }
        .onChange(of: host.shell.projects.keys.sorted()) {
            clearStaleProject()
        }
        .onChange(of: window.pendingPromptLink) {
            applyPendingPromptLink()
        }
        .onChange(of: pendingModeChange != nil) { _, pending in
            if !pending { applyPendingPromptLink() }
        }
    }

    private var placeholder: String {
        provider.map { String(localized: "composer.placeholder.agent \(VeilLabels.instance($0))") } ?? String(localized: "composer.placeholder")
    }

    // MARK: Pickers

    private var projectMenu: some View {
        Menu {
            Picker(selection: $projectID) {
                Text("new.project.scratch").tag("")
                ForEach(projects, id: \.id) { project in Text(verbatim: project.name).tag(project.id) }
            } label: { EmptyView() }
            .pickerStyle(.inline)
            Divider()
            Button("sidebar.add_project") {
                Task { if let id = await ProjectPicker.choose(host: host) { projectID = id } }
            }
        } label: {
            Chip(icon: projectID.isEmpty ? "tray" : "folder", text: project?.name ?? String(localized: "new.project.scratch"))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help(project.map { Text(verbatim: $0.name) } ?? Text("new.project"))
    }

    private var workspaceMenu: some View {
        Menu {
            Picker(selection: $worktree) {
                Label("new.workspace.main", systemImage: "laptopcomputer").tag(false)
                Label("new.workspace.worktree", systemImage: "arrow.triangle.branch").tag(true)
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: worktree ? "arrow.triangle.branch" : "laptopcomputer",
                 text: String(localized: worktree ? "new.workspace.worktree" : "new.workspace.main"))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("new.workspace"))
    }

    private var baseBranchMenu: some View {
        let label = baseBranch.isEmpty ? String(localized: "new.base_branch.head") : baseBranch
        return Menu {
            Picker(selection: $baseBranch) {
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
        .fixedSize()
        .help(Text("new.base_branch.help"))
    }

    // MARK: Actions

    private func chooseDefaults(preserveExisting: Bool = false) {
        guard pendingModeChange == nil else { return }
        if !projectID.isEmpty, host.shell.hasSnapshot, host.shell.projects[projectID] == nil {
            projectID = ""
        }
        if !preserveExisting {
            let nextProjectID: String
            if let initialProject, host.shell.projects[initialProject] != nil {
                nextProjectID = initialProject
            } else if projectID.isEmpty {
                nextProjectID = host.shell.projects[lastProject] != nil ? lastProject : (projects.first?.id ?? "")
            } else {
                nextProjectID = projectID
            }
            if nextProjectID != projectID {
                skipNextProjectOverride = true
                projectID = nextProjectID
            }
        }
        let savedMode = VPRuntimeMode(rawValue: lastMode) ?? .autoAcceptEdits
        let savedSelection = try? VPModelSelection(jsonString: lastSelection)
        let resolved = NewThreadDefaultsResolver.resolve(
            project: project,
            providers: providers,
            lastInstanceID: lastInstance,
            lastSelection: savedSelection,
            lastWorktree: lastWorktree,
            lastMode: savedMode
        )
        let existingValidProvider = providers.first(where: { $0.id == instanceID })
        if preserveExisting, let existing = existingValidProvider {
            let needsSelection = selection.instanceID != instanceID || (selection.model.isEmpty && !existing.models.isEmpty)
            propose(needsSelection ? AgentsDirectory.defaultSelection(for: existing) : selection,
                    mode: AgentsDirectory.supportedRuntimeMode(mode, for: existing))
        } else if preserveExisting, !instanceID.isEmpty {
            guard !resolved.instanceID.isEmpty else { return }
            propose(resolved.selection, mode: resolved.runtimeMode) { worktree = resolved.worktree }
        } else {
            instanceID = resolved.instanceID
            selection = resolved.selection
            worktree = resolved.worktree
            mode = resolved.runtimeMode
        }
        if host.shell.hasSnapshot && !providers.isEmpty {
            hasInitializedDefaults = true
        }
    }

    private func clearStaleProject() {
        guard host.shell.hasSnapshot else { return }
        if !lastProject.isEmpty, host.shell.projects[lastProject] == nil {
            lastProject = ""
        }
        if !projectID.isEmpty, host.shell.projects[projectID] == nil {
            projectID = host.shell.projects[lastProject] != nil ? lastProject : (projects.first?.id ?? "")
        }
    }

    private func applyProjectOverrides() {
        guard window.pendingPromptLink == nil else { return }
        let currentSelection = selection.instanceID.isEmpty ? (try? VPModelSelection(jsonString: lastSelection)) : selection
        let resolved = NewThreadDefaultsResolver.resolve(
            project: project,
            providers: providers,
            lastInstanceID: instanceID.isEmpty ? lastInstance : instanceID,
            lastSelection: currentSelection,
            lastWorktree: lastWorktree,
            lastMode: mode
        )
        let keepMode = resolved.instanceID == instanceID && (project?.defaults.runtimeMode ?? .unspecified) == .unspecified
        propose(resolved.selection, mode: keepMode ? mode : resolved.runtimeMode) { worktree = resolved.worktree }
    }

    /// Pre-fills a draft from a `veil://new?...` Prompt Link without ever auto-sending.
    private func applyPendingPromptLink() {
        guard host.shell.hasSnapshot, pendingModeChange == nil,
              case let .newThread(projectQuery, prompt, driver, model, requestedMode, requestedWorktree) = window.pendingPromptLink else {
            return
        }
        window.pendingPromptLink = nil
        let linkedProject = projectQuery.flatMap { query in
            projects.first {
                $0.id == query || $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame
                    || $0.rootPath == query || ($0.rootPath as NSString).lastPathComponent.localizedCaseInsensitiveCompare(query) == .orderedSame
            }?.id
        }
        var next = selection
        if let driver, let match = providers.first(where: {
            $0.driver.caseInsensitiveCompare(driver) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(driver) == .orderedSame
                || $0.id == driver
        }) {
            if let model, let found = match.models.first(where: {
                $0.id.caseInsensitiveCompare(model) == .orderedSame
                    || $0.displayName.caseInsensitiveCompare(model) == .orderedSame
            }) {
                next = .with {
                    $0.instanceID = match.id
                    $0.model = found.id
                }
            } else {
                next = AgentsDirectory.defaultSelection(for: match)
            }
        }
        let proposed = host.shell.providers[next.instanceID].map {
            PromptLink.proposedMode(requestedMode, from: instanceID, current: mode, to: $0)
        } ?? mode
        propose(next, mode: proposed) {
            if let linkedProject, linkedProject != projectID {
                skipNextProjectOverride = true
                projectID = linkedProject
            }
            if let requestedWorktree { worktree = requestedWorktree }
            if !providers.isEmpty { hasInitializedDefaults = true }
            if let prompt, !prompt.isEmpty { draft = prompt }
        }
    }

    private func enableOrchestration() {
        guard let config = orchestration, config.effective.hasPrimary,
              let target = host.shell.providers[config.effective.primary.instanceID], target.isReady else { return }
        let proposed = ModelPickerSwitchDiff.modeChange(from: instanceID, to: target, mode: mode, inThread: false) ?? mode
        propose(config.effective.primary, mode: proposed) { orchestrated = true }
    }

    /// Non-picker sources can change several draft fields at once. Keep the
    /// whole proposal pending so cancellation also preserves the original text.
    private func propose(_ next: VPModelSelection, mode nextMode: VPRuntimeMode, then completion: @escaping () -> Void = {}) {
        guard pendingModeChange == nil else { return }
        let apply = {
            if next != orchestration?.effective.primary { orchestrated = false }
            selection = next
            instanceID = next.instanceID
            mode = nextMode
            completion()
        }
        guard nextMode != mode else { return apply() }
        guard let target = host.shell.providers[next.instanceID] else { return }
        let previousMode = mode
        pendingModeChange = ModeChangeConfirmation(from: mode, to: nextMode, target: target, selection: next) {
            guard mode == previousMode, let live = host.shell.providers[next.instanceID], live.isReady,
                  AgentsDirectory.supportedRuntimeMode(nextMode, for: live) == nextMode else { return }
            apply()
        }
    }

    /// Apply the same mode the picker previewed in the same update as the model.
    private func choose(_ next: VPModelSelection) {
        if next != orchestration?.effective.primary { orchestrated = false }
        if let target = host.shell.providers[next.instanceID],
           let nextMode = ModelPickerSwitchDiff.modeChange(from: instanceID, to: target, mode: mode, inThread: false) {
            mode = nextMode
        }
        selection = next
        instanceID = next.instanceID
    }

    private func start(background: Bool = false) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments.compactMap(\.attachment)
        guard !text.isEmpty || !files.isEmpty, !instanceID.isEmpty, !working,
              attachments.allSatisfy(\.isReady) else { return }
        let isBackground = background || NSEvent.modifierFlags.contains(.command)
        var chosen = selection
        chosen.instanceID = chosen.instanceID.isEmpty ? instanceID : chosen.instanceID
        guard let target = host.shell.providers[chosen.instanceID], target.isReady else { return }
        let effectiveMode = AgentsDirectory.supportedRuntimeMode(mode, for: target)
        guard effectiveMode == mode else {
            propose(chosen, mode: effectiveMode) { start(background: isBackground) }
            return
        }
        working = true
        var request = VPThreadCreateRequest.with {
            $0.projectID = projectID
            $0.workspaceMode = projectID.isEmpty ? .scratch : (worktree && project?.isGitRepo == true ? .worktree : .main)
            if $0.workspaceMode == .worktree, !baseBranch.isEmpty {
                $0.baseBranch = baseBranch
            }
            $0.workMode = orchestrated ? .orchestrated : .direct
            if let route { $0.initialRoute = route }
            $0.roleID = roleID
            $0.runtimeMode = effectiveMode
            $0.selection = chosen
            $0.initialMessage = .with {
                $0.text = text
                $0.attachments = files
                $0.threadRefs = threadRefs.map(\.id)
            }
        }
        let commandID = attempt.command(for: request)
        request.initialMessage.clientMessageID = commandID
        Task {
            defer { working = false }
            guard let id = await host.createThread(request, commandID: commandID) else { return }
            attempt.clear()
            lastProject = projectID
            lastInstance = chosen.instanceID
            lastWorktree = worktree
            lastMode = effectiveMode.rawValue
            lastSelection = (try? chosen.jsonString()) ?? ""
            draft = ""
            attachments = []
            threadRefs = []
            route = nil
            roleID = ""
            if isBackground { window.focusComposer() }
            else { window.go(.thread(id)) }
        }
    }
}

/// A compact selector under the prompt box.
struct Chip: View {
    let icon: String
    let text: String
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11))
            Text(verbatim: text).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(VeilTheme.tertiaryText)
        }
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(hovering ? VeilTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
