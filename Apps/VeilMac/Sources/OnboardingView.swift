import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// ONB-01: welcome → agents → permissions → first project (requirements §5.3).
/// Not a fixed script but a view of what is still missing (§18.1): every step
/// reads the host's state, can be skipped, and the guide resumes where it was
/// left. Connecting a phone joins once pairing exists; until then it is hidden.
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

    private var step: OnboardingStep { OnboardingStep(rawValue: stepRaw) ?? .welcome }
    private var agents: [VPProviderInstance] {
        AgentOrder.sorted(host.shell.providers.values.filter { !$0.isSynthetic })
    }
    private var setupAllCandidates: [VPProviderInstance] {
        let running = Set(agents.filter { host.setupStore(for: $0.id).isRunning }.map(\.id))
        return AgentsDirectory.setupAllCandidates(from: agents, runningIDs: running)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ForEach(OnboardingStep.allCases, id: \.rawValue) { item in
                    Capsule().fill(item.rawValue <= stepRaw ? VeilTheme.accent : VeilTheme.tick).frame(width: item == step ? 22 : 8, height: 6)
                }
                Spacer()
                Button("onboarding.close") { close() }.buttonStyle(.plain).foregroundStyle(VeilTheme.secondaryText)
            }
            .padding(.bottom, 20)
            ScrollView {
                content.frame(maxWidth: .infinity, alignment: .leading)
            }
            footer.padding(.top, 16)
        }
        .padding(28)
        .frame(width: 640, height: 560)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(VeilTheme.border))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
        .onAppear { host.notifier.refreshAuthorization() }
        .onExitCommand(perform: close)
        .sheet(isPresented: $showingSetupAll) {
            SetupAllSheet(providers: setupAllCandidates)
        }
        .sheet(isPresented: $showingHistoryImport) {
            HistoryImportSheet()
                .environment(host)
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            VStack(alignment: .leading, spacing: 14) {
                Text("onboarding.welcome.title").font(.system(size: 26, weight: .semibold))
                Text("onboarding.welcome.body").font(.system(size: 14)).foregroundStyle(VeilTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    point("square.stack.3d.up", "onboarding.welcome.point.parallel")
                    point("hand.raised", "onboarding.welcome.point.approvals")
                    point("plus.forwardslash.minus", "onboarding.welcome.point.review")
                }
                .padding(.top, 6)
            }
        case .agents:
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    title("onboarding.agents.title", done: agents.contains { [.ready, .updateAvailable, .cannotAutoUpdate].contains($0.state) })
                    Spacer()
                    if setupAllCandidates.count >= 2 {
                        Button("onboarding.agents.setup_all") { showingSetupAll = true }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(host.connection != .connected)
                    }
                }
                Text("onboarding.agents.body").font(.system(size: 13)).foregroundStyle(VeilTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                ForEach(agents, id: \.id) { provider in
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
            VStack(alignment: .leading, spacing: 16) {
                title("onboarding.project.title", done: host.shell.setup.hasProject_p)
                Text("onboarding.project.body").font(.system(size: 13)).foregroundStyle(VeilTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button {
                        Task {
                            if let id = await ProjectPicker.choose(host: host) {
                                finish()
                                window.go(.newThread(projectID: id))
                            }
                        }
                    } label: { Label("onboarding.project.choose", systemImage: "folder.badge.plus") }
                    .buttonStyle(PrimaryCapsuleStyle())
                    if let replay = host.shell.providers.values.first(where: { $0.isSynthetic && $0.state == .ready }) {
                        Button { openExample(replay) } label: { Label("onboarding.project.example", systemImage: "play.circle") }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(starting)
                    }
                    Button { showingHistoryImport = true } label: {
                        Label("onboarding.project.import_history", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected)
                }
                Text("onboarding.project.example.note").font(.callout).foregroundStyle(VeilTheme.tertiaryText).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            if step != .welcome { Button("onboarding.back") { stepRaw -= 1 } }
            Spacer()
            if step == .project {
                Button("onboarding.finish") { close() }.keyboardShortcut(.defaultAction)
            } else {
                if step != .welcome { Button("onboarding.skip") { stepRaw += 1 } }
                Button(step == .welcome ? "onboarding.start" : "onboarding.continue") { stepRaw += 1 }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func title(_ key: LocalizedStringKey, done: Bool) -> some View {
        HStack(spacing: 8) {
            Text(key).font(.system(size: 20, weight: .semibold))
            if done { Image(systemName: "checkmark.circle.fill").foregroundStyle(VeilTheme.added) }
        }
    }

    private func point(_ icon: String, _ key: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(VeilTheme.accent)
            Text(key).font(.system(size: 13.5)).fixedSize(horizontal: false, vertical: true)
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
            let request = VPThreadCreateRequest.with {
                $0.workspaceMode = .scratch
                $0.workMode = .direct
                $0.runtimeMode = .supervised
                $0.selection = .with { $0.instanceID = replay.id }
                $0.title = String(localized: "onboarding.example.title")
                $0.initialMessage = .with {
                    $0.text = String(localized: "onboarding.example.message")
                    $0.clientMessageID = UUID().uuidString
                }
            }
            guard let id = await host.createThread(request) else { return }
            finish()
            window.go(.thread(id))
        }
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
