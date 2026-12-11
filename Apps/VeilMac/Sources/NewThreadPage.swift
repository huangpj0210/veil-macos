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
    @State private var mode: VPRuntimeMode = .autoAcceptEdits
    @State private var selection = VPModelSelection()
    @State private var draft = ""
    @State private var attachments: [ComposerAttachment] = []
    @State private var threadRefs: [ComposerThreadRef] = []
    @State private var route: VPModelSelection?
    @State private var delivery: VPDelivery = .queue
    @State private var working = false
    @State private var hasInitializedDefaults = false
    @State private var skipNextProjectOverride = false
    @State private var skipNextInstanceModeSync = false

    private var projects: [VPProject] { host.shell.projects.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private var providers: [VPProviderInstance] { ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady)) }
    private var provider: VPProviderInstance? { host.shell.providers[instanceID] }
    private var project: VPProject? { host.shell.projects[projectID] }
    private var modes: [VPRuntimeMode] { provider?.capabilities.permissionModes ?? [.supervised] }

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
                    ComposerCard(draft: $draft, attachments: $attachments, threadRefs: $threadRefs, route: $route, reviewComments: .constant([]), browserPageRefs: .constant([]), browserAnnotations: .constant([]),
                                 workspace: project?.rootPath, fileThreadID: nil, projectID: projectID.isEmpty ? nil : projectID, placeholder: placeholder, provider: provider, mode: mode,
                                 selection: selection, inThread: false, running: false,
                                 enabled: !working && provider != nil && host.connection == .connected,
                                 delivery: $delivery, focusRequest: window.focusRequest,
                                 changeMode: { mode = $0 }, changeSelection: choose, send: start, stop: {}) { EmptyView() }
                    HStack(spacing: 4) {
                        projectMenu
                        if project?.isGitRepo == true {
                            Rectangle().fill(VeilTheme.separator).frame(width: 1, height: 14)
                            workspaceMenu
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
        .onAppear {
            chooseDefaults(preserveExisting: hasInitializedDefaults)
            applyPendingPromptLink()
        }
        .onChange(of: projectID) {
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
        .onChange(of: instanceID) {
            if skipNextInstanceModeSync {
                skipNextInstanceModeSync = false
                return
            }
            if selection.instanceID != instanceID {
                selection = provider.map(AgentsDirectory.defaultSelection) ?? .with { $0.instanceID = instanceID }
            }
            if let provider, provider.preferences.defaultRuntimeMode != .unspecified,
               modes.contains(provider.preferences.defaultRuntimeMode) {
                mode = provider.preferences.defaultRuntimeMode
            } else if !modes.contains(mode) {
                let fallback = provider?.capabilities.modeSupport.fallbackMode(for: mode)
                if let fallback, modes.contains(fallback) {
                    mode = fallback
                } else {
                    mode = modes.contains(.autoAcceptEdits) ? .autoAcceptEdits : .supervised
                }
            }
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

    // MARK: Actions

    private func chooseDefaults(preserveExisting: Bool = false) {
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
            if selection.instanceID != instanceID || (selection.model.isEmpty && !existing.models.isEmpty) {
                selection = AgentsDirectory.defaultSelection(for: existing)
            }
            let supported = existing.capabilities.permissionModes
            if !supported.isEmpty, !supported.contains(mode) {
                mode = resolved.runtimeMode
            }
        } else {
            if resolved.instanceID != instanceID {
                skipNextInstanceModeSync = true
                instanceID = resolved.instanceID
            }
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
        let savedMode = VPRuntimeMode(rawValue: lastMode) ?? .autoAcceptEdits
        let currentSelection = selection.instanceID.isEmpty ? (try? VPModelSelection(jsonString: lastSelection)) : selection
        let resolved = NewThreadDefaultsResolver.resolve(
            project: project,
            providers: providers,
            lastInstanceID: instanceID.isEmpty ? lastInstance : instanceID,
            lastSelection: currentSelection,
            lastWorktree: lastWorktree,
            lastMode: savedMode
        )
        if resolved.instanceID != instanceID {
            skipNextInstanceModeSync = true
            instanceID = resolved.instanceID
        }
        selection = resolved.selection
        worktree = resolved.worktree
        mode = resolved.runtimeMode
    }

    /// Pre-fills a draft from a `veil://new?...` Prompt Link without ever auto-sending.
    private func applyPendingPromptLink() {
        guard host.shell.hasSnapshot,
              case let .newThread(projectQuery, prompt, driver, model, requestedMode, requestedWorktree) = window.pendingPromptLink else {
            return
        }
        window.pendingPromptLink = nil
        if let projectQuery, let match = projects.first(where: {
            $0.id == projectQuery
                || $0.name.localizedCaseInsensitiveCompare(projectQuery) == .orderedSame
                || $0.rootPath == projectQuery
                || ($0.rootPath as NSString).lastPathComponent.localizedCaseInsensitiveCompare(projectQuery) == .orderedSame
        }), match.id != projectID {
            skipNextProjectOverride = true
            projectID = match.id
        }
        if let driver, let match = providers.first(where: {
            $0.driver.caseInsensitiveCompare(driver) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(driver) == .orderedSame
                || $0.id == driver
        }) {
            if match.id != instanceID {
                skipNextInstanceModeSync = true
                instanceID = match.id
            }
            if let model, let found = match.models.first(where: {
                $0.id.caseInsensitiveCompare(model) == .orderedSame
                    || $0.displayName.caseInsensitiveCompare(model) == .orderedSame
            }) {
                selection = .with {
                    $0.instanceID = match.id
                    $0.model = found.id
                }
            } else {
                selection = AgentsDirectory.defaultSelection(for: match)
            }
        }
        if let requestedWorktree {
            worktree = requestedWorktree
        }
        if let requestedMode {
            let target = providers.first { $0.id == instanceID } ?? provider
            let allowed = target?.capabilities.permissionModes ?? [.supervised]
            let clamped: VPRuntimeMode = if requestedMode == .fullAccess {
                allowed.contains(.autoAcceptEdits) ? .autoAcceptEdits : (allowed.contains(.supervised) ? .supervised : (allowed.first ?? .supervised))
            } else {
                requestedMode
            }
            if allowed.contains(clamped) { mode = clamped }
        }
        if !providers.isEmpty {
            hasInitializedDefaults = true
        }
        if let prompt, !prompt.isEmpty {
            draft = prompt
        }
    }

    /// The picker chose a model, possibly of another agent.
    private func choose(_ next: VPModelSelection) {
        selection = next
        instanceID = next.instanceID
    }

    private func start() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments.compactMap(\.attachment)
        guard !text.isEmpty || !files.isEmpty, !instanceID.isEmpty, !working else { return }
        working = true
        var chosen = route ?? selection
        chosen.instanceID = chosen.instanceID.isEmpty ? instanceID : chosen.instanceID
        let target = host.shell.providers[chosen.instanceID]
        let available = target?.capabilities.permissionModes ?? [.supervised]
        let fallback = target?.capabilities.modeSupport.fallbackMode(for: mode) ?? .supervised
        let effectiveMode = available.contains(mode) ? mode : (available.contains(fallback) ? fallback : .supervised)
        let request = VPThreadCreateRequest.with {
            $0.projectID = projectID
            $0.workspaceMode = projectID.isEmpty ? .scratch : (worktree && project?.isGitRepo == true ? .worktree : .main)
            $0.workMode = .direct
            $0.runtimeMode = effectiveMode
            $0.selection = chosen
            $0.initialMessage = .with {
                $0.text = text
                $0.clientMessageID = UUID().uuidString
                $0.attachments = files
                $0.threadRefs = threadRefs.map(\.id)
            }
        }
        Task {
            defer { working = false }
            guard let id = await host.createThread(request) else { return }
            lastProject = projectID
            lastInstance = chosen.instanceID
            lastWorktree = worktree
            lastMode = effectiveMode.rawValue
            lastSelection = (try? chosen.jsonString()) ?? ""
            draft = ""
            attachments = []
            threadRefs = []
            route = nil
            window.go(.thread(id))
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
