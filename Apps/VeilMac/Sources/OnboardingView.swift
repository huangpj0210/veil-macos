import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Keep the four persisted step indices. The last step prepares work in the
/// shared editor. Only the user can dispatch it from there.
enum OnboardingStep: Int, CaseIterable {
    case welcome, agents, permissions, project
}

enum Onboarding {
    static let stepKey = "onboarding.step"
    static let doneKey = "onboarding.done"

    static var isDone: Bool { UserDefaults.standard.bool(forKey: doneKey) }
}

struct OnboardingView: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let dismiss: () -> Void
    @AppStorage(Onboarding.stepKey) private var stepRaw = 0
    @AppStorage(Onboarding.doneKey) private var done = false
    @State private var starting = false
    @State private var loginItemError = false
    @State private var registeringLoginItem = false
    @State private var showingSetupAll = false
    @State private var showingHistoryImport = false
    @State private var selectedMemberID: String?
    @State private var selectedProjectID: String?
    @State private var choosingProject = false
    @AppStorage("guide.checklist") private var showGuide = true
    @AppStorage(MemberGuideProgress.acceptedKey) private var acceptedTask = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var step: OnboardingStep { OnboardingStep(rawValue: stepRaw) ?? .welcome }
    private var agents: [VPProviderInstance] {
        AgentOrder.sorted(host.shell.providers.values.filter { !$0.isSynthetic })
    }
    private var setupAllCandidates: [VPProviderInstance] {
        let running = Set(agents.filter { host.setupStore(for: $0.id).isRunning }.map(\.id))
        return AgentsDirectory.setupAllCandidates(from: agents, runningIDs: running)
    }

    private var projectID: String { selectedProjectID ?? window.launchDraft.projectID }
    private var sample: FirstTaskExample { FirstTaskExample(hasProject: host.shell.projects[projectID] != nil) }
    private var selectedMember: VPTeamMember? {
        guard let id = selectedMemberID ?? window.launchDraft.assignee?.memberID,
              let member = host.team.member(id: id),
              TeamPlan.isMemberAvailable(member, providers: host.shell.providers) else { return nil }
        return member
    }
    private var hasAgent: Bool { agents.contains(where: \.isReady) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                GuideSteps(titles: ["onboarding.step.welcome", "onboarding.step.agents",
                                    "onboarding.step.permissions", "onboarding.step.task"], current: step.rawValue, markCompleted: false)
                Spacer(minLength: 0)
                Button { close() } label: {
                    Label("onboarding.close", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .foregroundStyle(VeilTheme.secondaryText)
                .help(Text("onboarding.close"))
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            Divider()
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 22)
            }
            .id(step)
            Divider()
            footer
                .padding(.horizontal, 26)
                .padding(.vertical, 16)
        }
        .frame(width: 688, height: 526)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(VeilTheme.background)
                .shadow(color: .black.opacity(0.20), radius: 24, y: 10)
        }
        .onAppear {
            window.nsWindow?.makeFirstResponder(nil)
            host.notifier.refreshAuthorization()
        }
        .onExitCommand(perform: close)
        .sheet(isPresented: $showingSetupAll) {
            SetupAllSheet(providers: setupAllCandidates)
        }
        .sheet(isPresented: $showingHistoryImport) {
            HistoryImportSheet { window.go(.thread($0)); close() }
                .environment(host)
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            welcome
        case .agents:
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    title("onboarding.agents.title", done: hasAgent)
                    Spacer()
                    if setupAllCandidates.count >= 2 {
                        Button("onboarding.agents.setup_all") { showingSetupAll = true }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(host.connection != .connected)
                    }
                }
                Text("onboarding.agents.body").font(.system(size: 13)).foregroundStyle(VeilTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                ForEach(agents.filter(\.isReady) + agents.filter { !$0.isReady }, id: \.id) { provider in
                    AgentCard(provider: provider, setup: host.setupStore(for: provider.id)) { Task { await host.refreshProviders(instance: provider.id) } }
                }
            }
        case .permissions:
            VStack(alignment: .leading, spacing: 16) {
                title("onboarding.permissions.title", done: host.notificationStatus == .authorized)
                permission(icon: "bell.badge", title: "onboarding.permissions.notifications", body: "onboarding.permissions.notifications.body") {
                    switch host.notificationStatus {
                    case .authorized, .provisional, .ephemeral: Label("onboarding.permissions.on", systemImage: "checkmark.circle.fill").foregroundStyle(VeilTheme.added)
                    case .denied: Button("settings.notifications.open_system") { NotificationSettings.openSystemSettings() }
                    default: Button("onboarding.permissions.allow") { Task { await host.notifier.requestAuthorization() } }.buttonStyle(PrimaryCapsuleStyle())
                    }
                }
                permission(icon: "folder", title: "onboarding.permissions.folders", body: "onboarding.permissions.folders.body") {
                    Button("workspace.permissions.open_settings") { WorkspacePrivacy.openSettings() }
                        .buttonStyle(SecondaryCapsuleStyle())
                }
                if HostLauncher.isBundled {
                    permission(icon: "power", title: "onboarding.permissions.login_item", body: "onboarding.permissions.login_item.body") {
                        if HostLauncher.status == .enabled {
                            Label("onboarding.permissions.on", systemImage: "checkmark.circle.fill").foregroundStyle(VeilTheme.added)
                        } else {
                            Button("host.start_at_login") {
                                guard !registeringLoginItem else { return }
                                registeringLoginItem = true
                                loginItemError = false
                                Task { @MainActor in
                                    defer { registeringLoginItem = false }
                                    do {
                                        try await HostLauncher.register()
                                        if HostLauncher.status == .requiresApproval { HostLauncher.openLoginItemsSettings() }
                                        host.retryNow()
                                    } catch {
                                        loginItemError = true
                                    }
                                }
                            }
                            .buttonStyle(PrimaryCapsuleStyle())
                            .disabled(registeringLoginItem)
                        }
                    }
                    if loginItemError { Text("host.start_failed").font(.callout).foregroundStyle(VeilTheme.danger) }
                }
            }
        case .project:
            firstAssignment
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 68, height: 68)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("onboarding.welcome.title")
                        .font(.system(size: 26, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("onboarding.welcome.body")
                        .font(.system(size: 14))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    if let tester = TeamPresets.all.first(where: { $0.id == "tester" }) {
                        MemberAvatarView(MessageAuthor(name: "", glyph: tester.glyph, color: tester.color), size: 34)
                    }
                    Text("onboarding.welcome.example")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                }
                Divider()
                ExampleRequirements(example: FirstTaskExample(hasProject: false))
            }
            .padding(18)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
            Label {
                Text("onboarding.welcome.review")
                    .font(.system(size: 13.5))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "checkmark.seal").foregroundStyle(VeilTheme.link)
            }
        }
    }

    private var firstAssignment: some View {
        VStack(alignment: .leading, spacing: 16) {
            title("onboarding.assign.title", done: selectedMember != nil)
            GuideMemberPicker(selectedID: selectedMember?.id, setUpAgent: { go(.agents) }) { member in
                selectedMemberID = member.id
            }
            Divider()
            HStack(spacing: 12) {
                projectPicker
                Button { showingHistoryImport = true } label: {
                    Label { Text("onboarding.project.import_history") } icon: { SessionImportIcon(size: 19) }
                }
                .buttonStyle(.link)
                .disabled(!host.isConnected)
            }
            if let member = selectedMember {
                HStack(spacing: 8) {
                    Text("onboarding.assign.owner \(member.name)")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if ([member.selection] + member.fallbacks).compactMap({ host.shell.providers[$0.instanceID] })
                        .first(where: \.isReady)?.isSynthetic == true {
                        Text("guide.replay").foregroundStyle(VeilTheme.secondaryText)
                    }
                }
                if window.launchDraft.hasContent {
                    Text("onboarding.assign.keep").font(.callout).foregroundStyle(VeilTheme.secondaryText)
                } else {
                    ExampleRequirements(example: sample)
                }
            } else {
                Text("onboarding.project.body")
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var projectPicker: some View {
        let projects = host.shell.projects
        let ordered = projects.values.sorted {
            let cmp = $0.displayName(in: projects).localizedStandardCompare($1.displayName(in: projects))
            return cmp == .orderedSame ? $0.rootPath < $1.rootPath : cmp == .orderedAscending
        }
        return HStack(spacing: 8) {
            Menu {
                Picker("new.project", selection: Binding(get: { projectID }, set: { selectedProjectID = $0 })) {
                    Text("new.project.scratch").tag("")
                    ForEach(ordered, id: \.id) { project in
                        Text(verbatim: project.displayName(in: projects)).tag(project.id)
                            .help(Text(verbatim: project.rootPath))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label {
                    Text(verbatim: projects[projectID]?.displayName(in: projects)
                         ?? (projectID.isEmpty ? String(localized: "new.project.scratch") : String(localized: "launch.project.unavailable")))
                        .lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName: projectID.isEmpty ? "tray" : "folder")
                }
            }
            .disabled(ordered.isEmpty && projectID.isEmpty)
            .help(Text(verbatim: projects[projectID]?.rootPath ?? String(localized: "guide.project.help")))
            Button("onboarding.project.choose") {
                choosingProject = true
                Task {
                    defer { choosingProject = false }
                    if let id = await ProjectPicker.choose(host: host) { selectedProjectID = id }
                }
            }
            .disabled(choosingProject || !host.isConnected)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if step != .welcome {
                Button("onboarding.back") { if let previous = OnboardingStep(rawValue: step.rawValue - 1) { go(previous) } }
            }
            if step == .project, selectedMember == nil,
               let replay = host.shell.providers.values.first(where: { $0.isSynthetic && $0.isReady }) {
                Button { openExample(replay) } label: { Label("onboarding.project.example", systemImage: "play.circle") }
                    .buttonStyle(.link)
                    .help(Text("onboarding.project.example.note"))
            }
            Spacer(minLength: 4)
            switch step {
            case .welcome:
                if hasAgent {
                    Button("onboarding.agents.title") { go(.agents) }
                    Button("guide.choose") { go(.project) }.buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
                } else {
                    Button("onboarding.skip") { go(.project) }
                    Button("onboarding.start") { go(.agents) }.buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
                }
            case .agents:
                Button("onboarding.skip") { go(.project) }
                Button("onboarding.continue") { go(.permissions) }.buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
            case .permissions:
                Button("guide.choose") { go(.project) }.buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
            case .project:
                if selectedMember != nil {
                    if !window.launchDraft.hasContent {
                        Button("onboarding.assign.blank") { prepareAssignment(useSample: false) }
                    }
                    Button(window.launchDraft.hasContent ? "onboarding.assign.resume" : "onboarding.assign.sample") {
                        prepareAssignment(useSample: true)
                    }
                    .buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
                } else {
                    Button("onboarding.finish") { prepareAssignment(useSample: false) }.buttonStyle(PrimaryCapsuleStyle()).keyboardShortcut(.defaultAction)
                }
            }
        }
        .controlSize(.large)
        .disabled(starting || choosingProject)
    }

    private func go(_ next: OnboardingStep) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { stepRaw = next.rawValue }
    }

    private func title(_ key: LocalizedStringKey, done: Bool) -> some View {
        HStack(spacing: 8) {
            Text(key).font(.system(size: 21, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if done { Image(systemName: "checkmark.circle.fill").foregroundStyle(VeilTheme.added) }
        }
    }

    private func permission<Action: View>(icon: String, title: LocalizedStringKey, body: LocalizedStringKey,
                                          @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 18)).frame(width: 28).foregroundStyle(VeilTheme.secondaryText)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(body).font(.system(size: 12.5)).foregroundStyle(VeilTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            action()
        }
        .padding(14)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// The built-in example: the replay agent, no subscription used (ONB-12).
    private func openExample(_ replay: VPProviderInstance) {
        starting = true
        Task {
            defer { starting = false }
            guard case var .success(request) = LaunchPlan.buildThreadRequest(
                text: String(localized: "onboarding.example.message"),
                projectID: "",
                provider: replay,
                mode: .supervised,
                workspaceMode: .scratch,
                projects: host.shell.projects,
                selection: .with { $0.instanceID = replay.id }
            ) else { return }
            request.title = String(localized: "onboarding.example.title")
            request.initialMessage.clientMessageID = UUID().uuidString
            guard let id = await host.createThread(request) else { return }
            finish()
            window.go(.thread(id))
        }
    }

    private func prepareAssignment(useSample: Bool) {
        var draft = window.launchDraft
        if let selectedProjectID { draft.selectProject(selectedProjectID) }
        if let selectedMember {
            draft.assignMember(selectedMember.id)
            if useSample { sample.fill(&draft) }
            showGuide = true
            acceptedTask = ""
        }
        window.launchDraft = draft
        finish()
        window.go(.home)
        if selectedMember != nil { window.openLaunchDraft() }
    }

    private func finish() {
        done = true
        dismiss()
    }

    /// Closing at any step stops the automatic showing (requirements §5.3);
    /// the Help menu reopens the guide at the step it was left on.
    private func close() {
        done = true
        dismiss()
    }
}

enum WorkspacePrivacy {
    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") else { return }
        NSWorkspace.shared.open(url)
    }
}
