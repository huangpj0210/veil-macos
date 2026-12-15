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

    var isRunning: Bool { flow.map { $0.phase == .running || $0.phase == .verifying } ?? false }
    var hasOutput: Bool { !screen.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// The newest line the step printed, for a one-line preview on the card.
    var lastLine: String? {
        screen.lines.lazy.reversed().map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }
    private(set) var link: URL?
    @ObservationIgnored private var login = TerminalScreen(maxLines: 32)
    @ObservationIgnored private var launch: Task<Void, Never>?
    @ObservationIgnored private var browser = SetupAuthorization()

    private func authorization(_ update: VPProviderSetupUpdate) {
        let state = update.flow
        launch?.cancel()
        if update.reset || state.step != flow?.step || state.startedAtMs != flow?.startedAtMs {
            login.reset()
            link = nil
            browser = SetupAuthorization()
        }
        guard state.phase == .running, state.stepAction == .login else { link = nil; return }
        // A subscription snapshot can include installer output. Never act on it.
        let candidate = browser.receive(driver: state.driver, bytes: update.output, snapshot: update.reset)
        guard !update.reset || state.action == .login else { return }
        login.feed(update.output)
        let text = login.text
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            link = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap(\.url).last { $0.scheme == "https" || $0.scheme == "http" } ?? link
        }
        guard let url = candidate else { return }
        link = url
        launch = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            self?.openLogin()
        }
    }

    func openLogin() {
        guard let link else { return }
        browser.suppress()
        launch?.cancel()
        SafeExternalOpen.open(link)
    }

    func attach(_ client: VPClient) {
        detach()
        task = Task { [instanceID] in
            let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = instanceID })
            do {
                for try await item in stream.items {
                    let update = try VPProviderSetupUpdate(serializedBytes: item.payload)
                    guard !Task.isCancelled else { return }
                    authorization(update)
                    if update.reset { screen.reset() }
                    screen.feed(update.output)
                    flow = update.flow
                }
            } catch {}
        }
    }

    func detach() {
        launch?.cancel()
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
        case .setUp: "setup.action.set_up"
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
            SetupOutputSheet(provider: host.shell.providers[provider.id] ?? provider, setup: host.setupStore(for: provider.id))
        } else {
            SetupConfirmSheet(provider: provider, plan: plan, loginTarget: target, dismissOnRun: false) {
                started = true
                Task { await host.startSetup(instance: provider.id, action: plan.action, loginTarget: target) }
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
            if plan.action == .install || plan.action == .login {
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
        default: String(localized: "setup.confirm.title.install \(name)")
        }
    }

    private var explanation: String {
        if plan.manual { return String(localized: "setup.confirm.explain.manual \(name)") }
        switch plan.action {
        case .login: return String(localized: "setup.confirm.explain.login \(name)")
        case .update: return String(localized: "setup.confirm.explain.update \(name)")
        default: return String(localized: "setup.confirm.explain.install \(name)")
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
            if let flow = store.flow, flow.showsTerminalInput {
                HStack(spacing: 8) {
                    TextField(String(localized: "setup.terminal.input"), text: $input)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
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
                    if !automaticRows.isEmpty {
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
