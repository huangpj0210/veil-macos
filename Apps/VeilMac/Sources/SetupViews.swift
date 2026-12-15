import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// One agent's setup progress, from `provider.setup.subscribe`. The Agents
/// page, the first-run guide and thread banners all read the same store.
@MainActor @Observable
final class SetupStore {
    let instanceID: String
    private(set) var flow: VPSetupFlow?
    private(set) var screen = TerminalScreen()
    @ObservationIgnored private var task: Task<Void, Never>?

    init(instanceID: String) { self.instanceID = instanceID }

    private(set) var progress = AgentSetupProgress()
    private var requestedAction: VPSetupAction?
    private(set) var loginTarget = ""
    private(set) var startFailed = false
    var startingSetup: Bool { requestedAction != nil && !startFailed }
    var isInstall: Bool { (requestedAction ?? flow?.action) == .install }
    var detailsTitle: LocalizedStringKey { isInstall ? "install.details" : "update.details" }
    var cancelling = false

    func beginSetup(_ provider: VPProviderInstance?, action: VPSetupAction, target: String) {
        progress = AgentSetupProgress(provider: action == .update ? provider : nil)
        challenge = .init()
        disconnected = false
        cancelling = false
        screen.reset()
        requestedAction = action
        loginTarget = target
        startFailed = false
    }

    func setupStartFailed() {
        guard startingSetup else { return }
        startFailed = true
    }

    var setupStage: AgentSetupProgress.Stage? {
        if loginProgress != nil { return nil }
        if startingSetup { return .starting }
        if startFailed { return .failed }
        return flow.flatMap { progress.stage(for: $0) }
    }

    var activePrompt: VPSetupFlow? {
        guard loginProgress == nil, !startingSetup, !startFailed, let flow, flow.showsTerminalInput,
              !flow.promptID.isEmpty, flow.interaction != .none,
              setupStage == nil || setupStage == .input else { return nil }
        return flow
    }

    var isRunning: Bool { startingSetup || flow?.phase == .running || flow?.phase == .verifying }
    var hasOutput: Bool { !screen.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// The newest line the step printed, for a one-line preview on the card.
    var lastLine: String? {
        screen.lines.lazy.reversed().map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }
    private(set) var challenge = VPLoginChallenge()
    private var disconnected = false
    var loginProgress: LoginProgress? {
        if let requestedAction {
            guard requestedAction == .login else { return nil }
            if startFailed { return .startFailed }
            return disconnected ? .disconnected : .preparing
        }
        guard let flow, flow.action == .login || flow.stepAction == .login else { return nil }
        if disconnected && isRunning { return .disconnected }
        if cancelling && isRunning { return .cancelling }
        return LoginProgress(flow: flow, challenge: challenge)
    }

    var link: URL? { LoginDestination.url(challenge.authorizationURL, driver: flow?.driver ?? "") }

    func openLogin() {
        guard isRunning, !cancelling, let link else { return }
        SafeExternalOpen.open(link)
    }

    private func lostConnection() {
        challenge = .init()
        disconnected = true
    }

    func attach(_ client: VPClient) {
        detach()
        task = Task { [instanceID] in
            let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = instanceID })
            do {
                for try await item in stream.items {
                    let update = try VPProviderSetupUpdate(serializedBytes: item.payload)
                    guard !Task.isCancelled else { return }
                    receive(update)
                }
            } catch {}
            if !Task.isCancelled { lostConnection() }
        }
    }

    func receive(_ update: VPProviderSetupUpdate) {
        let next = update.flow
        guard next.instanceID == instanceID else { return }
        let reconnected = disconnected
        disconnected = false
        // An old subscription snapshot can race the start request.
        if let requestedAction, !reconnected, update.reset,
           next.phase == .idle || next.action != requestedAction ||
           next.startedAtMs == flow?.startedAtMs || (startingSetup && next.phase != .running && next.phase != .verifying) {
            return
        }
        // A delayed result from another target must not replace the requested login.
        if !loginTarget.isEmpty, next.stepAction == .login || next.action == .login,
           requestedAction != nil || next.startedAtMs == flow?.startedAtMs,
           next.loginTarget != loginTarget { return }
        if reconnected && next.phase == .idle && loginProgress != nil {
            requestedAction = .login
            startFailed = true
        }
        challenge = next.phase == .running && next.stepAction == .login ? update.login : .init()
        if next.startedAtMs != flow?.startedAtMs || next.action != flow?.action {
            if requestedAction == nil {
                progress = AgentSetupProgress()
                loginTarget = ""
            }
            if next.phase != .idle {
                requestedAction = nil
                startFailed = false
            }
            cancelling = false
        }
        if next.action == .login || next.stepAction == .login {
            screen.reset()
            loginTarget = next.loginTarget
        } else if next.action == .update || next.action == .install {
            progress.receive(update, screen: &screen)
        } else {
            if update.reset { screen.reset() }
            screen.feed(update.output)
        }
        flow = next
        if !isRunning { cancelling = false }
    }

    func detach() {
        if isRunning { lostConnection() }
        task?.cancel()
        task = nil
    }
}

/// The single next step for an agent card (requirements §5.4). None while
/// the agent is being checked, and none for an agent this host cannot run.
enum SetupNextStep: Equatable {
    case setUp, logIn, configureProviders, update, copyCommand, cancel, manage, retry

    static func of(_ provider: VPProviderInstance, running: Bool) -> SetupNextStep? {
        if running { return .cancel }
        switch provider.state {
        case .notInstalled: return .setUp
        case .notLoggedIn: return provider.usesModelProviders ? .configureProviders : .logIn
        case .versionTooLow, .updateAvailable: return .update
        case .cannotAutoUpdate: return .copyCommand
        case .installing, .loggingIn: return .cancel
        case .ready: return .manage
        case .error: return .retry
        default: return nil
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .setUp: "setup.confirm.run.install"
        case .logIn: "setup.action.log_in"
        case .configureProviders: "setup.action.configure_providers"
        case .update: "setup.action.update"
        case .copyCommand: "setup.action.copy_command"
        case .cancel: "setup.action.cancel"
        case .manage: "agents.manage"
        case .retry: "agents.retry"
        }
    }

    /// Steps that move the agent forward are prominent; the rest are quiet.
    var isProminent: Bool { [.setUp, .logIn, .configureProviders, .update].contains(self) }
}

/// Use the existing local setup flow even for an account added from the
/// floating picker. The host owns and validates the complete command.
enum ProviderSetupSheet: Identifiable {
    case login(VPProviderInstance, String, VPSetupPlan)
    case environment(VPProviderInstance)
    case modelProviders(VPProviderInstance)

    var id: String {
        switch self {
        case let .login(provider, target, _): "login/" + provider.id + "/" + target
        case let .environment(provider): "environment/" + provider.id
        case let .modelProviders(provider): "providers/" + provider.id
        }
    }
}

struct AccountLoginSheet: View {
    @Environment(HostStore.self) private var host
    @State private var started = false
    let provider: VPProviderInstance
    let target: String
    let plan: VPSetupPlan

    var body: some View {
        if started {
            SetupOutputSheet(provider: host.shell.providers[provider.id] ?? provider,
                             setup: host.setupStore(for: provider.id), isLoginAttempt: true)
        } else {
            SetupConfirmSheet(provider: provider, plan: plan, loginTarget: target, dismissOnRun: false) {
                host.requestSetup(instance: provider.id, action: plan.action, loginTarget: target)
                started = true
            }
        }
    }
}

extension VPProviderInstance {
    var usesModelProviders: Bool { capabilities.loginTargetKind == .modelProvider }

    var connectedModelProviders: [String: Int] {
        var counts: [String: Int] = [:]
        for model in models where !model.providerID.isEmpty {
            counts[model.providerID, default: 0] += 1
        }
        return counts
    }

    var loginRegions: [(id: String, name: String)] {
        guard capabilities.loginTargetKind == .region else { return [] }
        let targets = capabilities.accountLoginTargets
        var regions: [(String, String)] = []
        if let site = targets["mainland-cn"] {
            regions.append(("mainland-cn", String(localized: "picker.account.region.mainland \(site)")))
        }
        if let site = targets["global"] {
            regions.append(("global", String(localized: "picker.account.region.global \(site)")))
        }
        for key in targets.keys.sorted() where key != "mainland-cn" && key != "global" {
            if let site = targets[key] { regions.append((key, site)) }
        }
        return regions
    }

    var accountLoginTitle: LocalizedStringKey {
        loginRegions.isEmpty ? "picker.account.title" : "picker.account.region"
    }
}

struct AccountLoginButtons: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let provider: VPProviderInstance
    var beforePresent: () -> Void = {}

    var body: some View {
        let targets = provider.capabilities.accountLoginTargets
        let regions = provider.loginRegions
        let choices = regions.isEmpty ? targets.keys.sorted() : regions.map(\.id)
        ForEach(choices, id: \.self) { target in
            Button {
                Task {
                    guard let plan = await host.setupPlan(instance: provider.id, loginTarget: target),
                          plan.action == (provider.state == .notInstalled ? .install : .login) else { return }
                    beforePresent()
                    window.providerSetup = .login(provider, target, plan)
                }
            } label: {
                if let region = regions.first(where: { $0.id == target }) {
                    Text(verbatim: region.name)
                } else if provider.models.contains(where: { $0.promptLoginTarget == target }) {
                    Text("picker.account.relogin \(targets[target] ?? target)")
                } else {
                    Text("picker.account.login \(targets[target] ?? target)")
                }
            }
            .accessibilityIdentifier("picker.account.login." + target)
        }
    }
}

/// Shows exactly what will run and where downloads come from, before
/// anything runs (ONB-03, requirements §7.3 C8). Login never asks for a
/// password here: accounts only go into the agent's official flow (ONB-04).
struct SetupConfirmSheet: View {
    let provider: VPProviderInstance
    let plan: VPSetupPlan
    var loginTarget: String?
    var dismissOnRun = true
    let run: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.weight(.semibold))
            if plan.action == .update {
                UpdateVersions(current: provider.updateFromVersion, checked: provider.checkedUpdateVersion, manual: plan.manual)
                if let source = provider.installSourceLabel {
                    LabeledContent("agents.detail.source") { Text(verbatim: source) }
                }
                if provider.state == .versionTooLow {
                    Text(verbatim: provider.updateRequirement).foregroundStyle(VeilTheme.warning)
                }
            }
            if plan.action == .install {
                Label("install.versionHint", systemImage: "shippingbox").font(.callout)
            }
            Text(explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let loginTarget, let region = provider.loginRegions.first(where: { $0.id == loginTarget }) {
                LabeledContent("picker.account.region") { Text(verbatim: region.name) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(plan.manual ? "setup.confirm.manual_commands" : "setup.confirm.commands").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(plan.commands.enumerated()), id: \.offset) { _, command in
                    Text(verbatim: command)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            if !plan.domains.isEmpty {
                Label { Text("setup.confirm.domains \(plan.domains.joined(separator: ", "))") } icon: { Image(systemName: "network") }
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if plan.manual && plan.action == .update {
                Text(provider.installSource == .versionManager ? "update.pinned" : "update.manualHelp")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if plan.includesLogin {
                Label("setup.confirm.no_credentials", systemImage: "lock.shield").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if plan.manual {
                    Button("setup.action.copy_command") {
                        copy(plan.commands.joined(separator: "\n"))
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(runTitle) {
                        run()
                        if dismissOnRun { dismiss() }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    private var name: String {
        plan.action == .login ? VeilLabels.instance(provider) : VeilLabels.driver(provider.driver)
    }

    private var title: String {
        switch plan.action {
        case .login: String(localized: "setup.confirm.title.login \(name)")
        case .update: String(localized: "setup.confirm.title.update \(name)")
        default: String(localized: "install.title \(name)")
        }
    }

    private var explanation: String {
        if plan.manual { return String(localized: "update.manual") }
        switch plan.action {
        case .login: return String(localized: "setup.confirm.explain.login \(name)")
        case .update: return String(localized: "setup.confirm.explain.update \(name)")
        default:
            if plan.includesLogin { return String(localized: "install.withLogin") }
            if plan.skipsLaunchAfterInstall { return String(localized: "install.piOnly") }
            return String(localized: "install.only")
        }
    }

    private var runTitle: LocalizedStringKey {
        switch plan.action {
        case .login: "setup.confirm.run.login"
        case .update: "setup.confirm.run.update"
        default: "setup.confirm.run.install"
        }
    }
}

func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// The visible terminal of a setup step: live output with clickable links,
/// and a line to type into when the installer or login asks for input.
struct SetupTerminal: View {
    @Environment(HostStore.self) private var host
    let store: SetupStore
    var height: CGFloat = 180
    @State private var input = ""
    @State private var manualInput = false
    @FocusState private var terminalFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(Self.linked(store.screen.text))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.primaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(height: height)
                .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onChange(of: store.screen) { proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
            if store.loginProgress == nil, let flow = store.flow, flow.showsTerminalInput {
                let guided = store.setupStage != nil
                if guided && store.activePrompt == nil {
                    Toggle("update.manualInput", isOn: $manualInput).toggleStyle(.checkbox)
                }
                if !guided || store.activePrompt?.interaction == .terminal || (manualInput && store.activePrompt == nil) {
                    if guided {
                        Text("setup.inputHelp").font(.callout).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        TextField(String(localized: "setup.terminal.input"), text: $input)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .focused($terminalFocused)
                            .onAppear { if guided && manualInput { terminalFocused = true } }
                            .onSubmit(send)
                        Button("setup.terminal.send", action: send).buttonStyle(SecondaryCapsuleStyle())
                        control("arrow.up", "\u{1B}[A", "library.up")
                        control("arrow.down", "\u{1B}[B", "library.down")
                        control("return", "\r", "library.enter")
                        control("escape", "\u{1B}", "library.escape")
                    }
                }
            }
        }
    }

    private func control(_ symbol: String, _ input: String, _ label: LocalizedStringKey) -> some View {
        Button { Task { await host.sendSetupInput(instance: store.instanceID, text: input) } }
            label: { Image(systemName: symbol) }
            .help(Text(label)).accessibilityLabel(Text(label))
    }

    /// Return alone answers "press Enter" prompts.
    private func send() {
        let text = input
        input = ""
        Task { await host.sendSetupInput(instance: store.instanceID, text: text + "\r") }
    }

    /// Web links in the output become clickable (official login pages).
    static func linked(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return attributed }
        let string = text as NSString
        for match in detector.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            guard let url = match.url, url.scheme == "https" || url.scheme == "http",
                  let range = Range(match.range, in: text), let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower..<upper].link = url
            attributed[lower..<upper].foregroundColor = VeilTheme.link
            attributed[lower..<upper].underlineStyle = .single
        }
        return attributed
    }
}

extension VPSetupFlow {
    /// A short line for the card while or after a flow runs.
    var phaseText: String? {
        switch phase {
        case .running:
            steps > 1 ? String(localized: "setup.phase.running.step \(Int(step)) \(Int(steps)) \(command)") : String(localized: "setup.phase.running \(command)")
        case .verifying: String(localized: "setup.phase.verifying")
        case .succeeded: String(localized: "setup.phase.succeeded")
        case .cancelled: String(localized: "setup.phase.cancelled")
        case .failed: hasError ? ErrorText.describe(error) : String(localized: "setup.phase.failed")
        default: nil
        }
    }
}

/// "Set up all" in Onboarding step 2 (ONB-01 §5.3, C8): previews every official
/// install/login command and download domain before starting each agent's own
/// visible terminal flow on its card.
struct SetupAllSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let providers: [VPProviderInstance]
    @State private var automaticRows: [(provider: VPProviderInstance, plan: VPSetupPlan)]?
    @State private var manualRows: [(provider: VPProviderInstance, plan: VPSetupPlan)] = []

    private var domains: [String] {
        guard let automaticRows else { return [] }
        return Array(Set(automaticRows.flatMap(\.plan.domains))).sorted()
    }

    @State private var started = false

    var body: some View {
        if started, let batch = automaticRows {
            SetupBatchProgress(providers: batch.map(\.provider))
        } else {
            confirmation
        }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("onboarding.agents.setup_all.title").font(.title3.weight(.semibold))
            Text("onboarding.agents.setup_all.explain").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let automaticRows {
                if automaticRows.isEmpty && manualRows.isEmpty {
                    Text("onboarding.agents.setup_all.none").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(automaticRows, id: \.provider.id) { row in
                                planRow(row.provider, plan: row.plan, manual: false)
                            }
                            if !manualRows.isEmpty {
                                Text("onboarding.agents.setup_all.manual_note")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, automaticRows.isEmpty ? 0 : 4)
                                ForEach(manualRows, id: \.provider.id) { row in
                                    planRow(row.provider, plan: row.plan, manual: true)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                    if !domains.isEmpty {
                        Label { Text("setup.confirm.domains \(domains.joined(separator: ", "))") } icon: { Image(systemName: "network") }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if automaticRows.contains(where: { $0.plan.includesLogin }) {
                        Label("setup.confirm.no_credentials", systemImage: "lock.shield")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            HStack {
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("onboarding.agents.setup_all.run") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(automaticRows?.isEmpty != false)
            }
        }
        .padding(22)
        .frame(width: 560)
        .task { await load() }
    }

    private func planRow(_ provider: VPProviderInstance, plan: VPSetupPlan, manual: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                AgentTile(provider.driver, size: 26)
                Text(verbatim: VeilLabels.instance(provider)).font(.system(size: 13, weight: .medium))
                Text(actionTitle(plan.action))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                if manual, !plan.commands.isEmpty {
                    Button("setup.action.copy_command") {
                        copy(plan.commands.joined(separator: "\n"))
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            }
            if plan.action == .install {
                Text(plan.includesLogin ? "install.withLogin" : "install.only").font(.callout).foregroundStyle(.secondary)
            } else if plan.action == .update {
                UpdateVersions(current: provider.updateFromVersion, checked: provider.checkedUpdateVersion, manual: manual)
            }
            ForEach(Array(plan.commands.enumerated()), id: \.offset) { _, command in
                Text(verbatim: command)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    private func actionTitle(_ action: VPSetupAction) -> LocalizedStringKey {
        switch action {
        case .login: "setup.action.log_in"
        case .update: "setup.action.update"
        default: "setup.action.set_up"
        }
    }

    private func load() async {
        var auto: [(VPProviderInstance, VPSetupPlan)] = []
        var manual: [(VPProviderInstance, VPSetupPlan)] = []
        for provider in providers {
            guard let plan = await host.setupPlan(instance: provider.id),
                  [.install, .login, .update].contains(plan.action) else { continue }
            if plan.manual {
                manual.append((provider, plan))
            } else {
                auto.append((provider, plan))
            }
        }
        automaticRows = auto
        manualRows = manual
    }

    private func start() {
        guard let automaticRows else { return }
        started = true
        Task {
            for row in automaticRows {
                await host.startSetup(instance: row.provider.id, action: row.plan.action)
            }
        }
    }
}
