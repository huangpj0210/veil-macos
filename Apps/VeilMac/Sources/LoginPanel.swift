import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension LoginProgress {
    var title: LocalizedStringKey {
        switch self {
        case .preparing: "login.preparing"
        case .browser: "login.browser"
        case .choice: "login.choice"
        case .secret: "login.secret"
        case .submitted: "login.submitted"
        case .confirm: "login.confirm"
        case .enter: "login.enter"
        case .verifying: "setup.phase.verifying"
        case .verified: "login.verified"
        case .failed: "login.failed"
        case .timedOut: "login.timeout"
        case .cancelled: "setup.phase.cancelled"
        case .cancelling: "login.cancelling"
        case .disconnected: "login.disconnected"
        case .startFailed: "login.startFailed"
        }
    }
}

struct ProviderLoginStatus {
    let name: String
    let phase: LoginProgress

    var message: String? {
        switch phase {
        case .verifying: String(localized: "login.targetVerifying \(name)")
        case .verified: String(localized: "login.targetVerified \(name)")
        case .failed: String(localized: "login.targetFailed \(name)")
        default: nil
        }
    }

    var title: Text {
        if let message { return Text(verbatim: message) }
        return Text(verbatim: name + " · ") + Text(phase.title)
    }
}

extension SetupStore {
    // A completed attempt is historical. Only pin success in the live panel
    // while this route is still connected.
    func providerBanner(for provider: VPProviderInstance) -> ProviderLoginStatus? {
        guard let status = providerStatus(for: provider) else { return nil }
        let connected = provider.isReady && provider.connectedModelProviders[loginTarget] != nil
        if status.phase == .verified && !connected { return nil }
        return status
    }

    func providerStatus(for provider: VPProviderInstance) -> ProviderLoginStatus? {
        guard provider.usesModelProviders, !loginTarget.isEmpty, let loginProgress else { return nil }
        return ProviderLoginStatus(name: provider.loginTargetName(loginTarget), phase: loginProgress)
    }
}

/// No client, credentials store, terminal, pasteboard or browser dependency.
/// The isolated preview injects inert actions into the same controls.
struct LoginPanel: View {
    let driver: String
    let phase: LoginProgress
    let challenge: VPLoginChallenge
    let canInput: Bool
    var providerName: String? = nil
    let open: () -> Void
    let send: (String) -> Void
    @State private var response = ""
    @State private var reveal = false
    @State private var manual = false
    @State private var sent = false
    @FocusState private var focused: Bool

    private var interaction: LoginDestination.Interaction { LoginDestination.interaction(for: driver) }

    private var pasteBack: Bool {
        phase == .secret || ([.pasteCode, .optionalPaste].contains(interaction) && [.preparing, .browser].contains(phase))
    }

    private var confirmedChoice: Bool {
        challenge.choices.contains(challenge.selection)
    }

    private var placeholder: LocalizedStringKey {
        switch challenge.selection {
        case "token": "login.tokenField"
        case "domain": "login.domainField"
        default: "login.placeholder"
        }
    }

    private var help: LocalizedStringKey {
        if providerName != nil {
            switch phase {
            case .verified: return "login.targetReady"
            case .verifying, .submitted: return "login.targetWait"
            case .failed: return "login.targetRecovery"
            default: break
            }
        }
        switch phase {
        case .failed, .startFailed, .cancelled, .timedOut: return "login.recover"
        case .verifying, .submitted: return "login.verifyHelp"
        case .verified: return "login.readyHelp"
        case .disconnected: return "login.reconnect"
        case .cancelling: return "login.stopping"
        case .choice:
            if interaction == .synchronizedMenu { return confirmedChoice ? "login.devinMethod" : "login.unsynced" }
            return "login.chooseHelp"
        case .secret where challenge.selection == "token": return "login.token"
        case .secret where challenge.selection == "domain": return "login.domain"
        case .confirm: return "login.confirmHelp"
        case .enter: return "login.enterHelp"
        default:
            if pasteBack { return interaction == .pasteCode ? "login.antigravity" : "login.pasteHelp" }
            if !challenge.deviceCode.isEmpty { return "login.deviceHelp" }
            return phase == .preparing ? "login.prepareHelp" : "login.browserHelp"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if phase.active && ![.choice, .secret, .enter, .confirm, .disconnected].contains(phase) {
                    ProgressView().controlSize(.small)
                } else if phase == .failed || phase == .startFailed || phase == .timedOut {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VeilTheme.danger)
                } else {
                    Image(systemName: phase == .verified ? "checkmark.circle.fill" : "person.crop.circle")
                        .foregroundStyle(phase == .verified ? VeilTheme.added : VeilTheme.link)
                }
                (providerName.map { ProviderLoginStatus(name: $0, phase: phase).title } ?? Text(phase.title))
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            Text(help).fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            if [.preparing, .browser, .choice, .secret, .confirm, .enter, .submitted].contains(phase) {
                if let destination = LoginDestination.url(challenge.authorizationURL, driver: driver)?.host() {
                    HStack {
                        Button("agents.continue_in_browser", action: open)
                        Text(verbatim: destination).font(.callout).textSelection(.disabled)
                    }
                }
                if !challenge.deviceCode.isEmpty {
                    HStack {
                        Button(reveal ? "login.hide" : "login.reveal") { reveal.toggle() }
                        if reveal {
                            Text(verbatim: challenge.deviceCode).monospaced().privacySensitive().textSelection(.disabled)
                        }
                    }
                    .task(id: reveal) {
                        guard reveal else { return }
                        do { try await Task.sleep(for: .seconds(20)) } catch { return }
                        reveal = false
                    }
                }
                if canInput {
                    if phase == .choice && interaction == .synchronizedMenu {
                        devinMenu
                    } else if phase == .choice || manual {
                        if !challenge.selection.isEmpty {
                            LabeledContent("login.selection") { Text(verbatim: challenge.selection) }
                        }
                        HStack {
                            key("library.up", "\u{1b}[A")
                            key("library.down", "\u{1b}[B")
                            key("library.enter", "\r")
                            key("library.escape", "\u{1b}")
                        }
                    } else if phase == .enter {
                        key("library.enter", "\r")
                    } else if phase == .confirm {
                        key("setup.answer.no", "n\r")
                        key("setup.answer.yes", "y\r")
                    }
                    if pasteBack || manual {
                        HStack {
                            SecureField(placeholder, text: $response)
                                .textFieldStyle(.roundedBorder)
                                .privacySensitive()
                                .focused($focused)
                                .onSubmit(submit)
                                .accessibilityIdentifier("login.response")
                            Button("setup.terminal.send", action: submit)
                                .disabled(sent || !LoginProgress.validResponse(response))
                        }
                        Text("login.private").font(.callout).foregroundStyle(.secondary)
                    }
                    if interaction != .synchronizedMenu && !pasteBack && ![.choice, .enter, .confirm, .submitted].contains(phase) {
                        Toggle("login.manual", isOn: $manual).toggleStyle(.checkbox)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if phase == .secret { focused = true } }
        .onChange(of: manual) { if !manual { response = "" } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in reveal = false }
        .onDisappear { response = ""; reveal = false }
    }

    private var devinMenu: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(challenge.choices.enumerated()), id: \.offset) { index, option in
                let selected = option == challenge.selection
                HStack(spacing: 10) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? VeilTheme.link : VeilTheme.secondaryText)
                    Text(verbatim: String(index + 1)).monospacedDigit().foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: option).fontWeight(selected ? .semibold : .regular)
                        if challenge.choices.count == 3 {
                            Text(optionHelp(index)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selected ? VeilTheme.accent.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            HStack(spacing: 8) {
                key("library.up", "\u{1b}[A")
                key("library.down", "\u{1b}[B")
                Button("library.enter") { dispatch("\r") }
                    .buttonStyle(.borderedProminent)
            }
            .disabled(!confirmedChoice || sent)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.upArrow, phases: .down) { _ in dispatch("\u{1b}[A"); return .handled }
        .onKeyPress(.downArrow, phases: .down) { _ in dispatch("\u{1b}[B"); return .handled }
        .onKeyPress(.return, phases: .down) { _ in dispatch("\r"); return .handled }
    }

    private func optionHelp(_ index: Int) -> LocalizedStringKey {
        switch index {
        case 0: "login.browserOption"
        case 1: "login.tokenOption"
        default: "login.enterpriseOption"
        }
    }

    private func dispatch(_ value: String) {
        guard !sent, phase != .choice || interaction != .synchronizedMenu || confirmedChoice else { return }
        sent = true
        send(value)
    }

    private func key(_ title: LocalizedStringKey, _ value: String) -> some View {
        Button(title) { dispatch(value) }.disabled(sent)
    }

    private func submit() {
        guard !sent, LoginProgress.validResponse(response) else { return }
        let value = response
        response = ""
        sent = true
        send(value + "\r")
    }
}

struct LoginTaskDetails: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    let setup: SetupStore
    let phase: LoginProgress
    @State private var retry: VPSetupPlan?
    @State private var checking = false
    @State private var noPlan = false

    var body: some View {
        let prompt = setup.flow?.promptID ?? ""
        let target = setup.loginTarget
        VStack(alignment: .leading, spacing: 12) {
            if !target.isEmpty && !provider.usesModelProviders {
                Text(verbatim: provider.capabilities.accountLoginTargets[target] ?? target)
                    .font(.callout).foregroundStyle(.secondary)
            }
            LoginPanel(driver: provider.driver, phase: phase, challenge: setup.challenge,
                       canInput: !setup.startingSetup && !prompt.isEmpty && setup.flow?.showsTerminalInput == true,
                       providerName: setup.providerStatus(for: provider)?.name, open: setup.openLogin) { value in
                Task {
                    guard setup.flow?.promptID == prompt, !setup.cancelling else { return }
                    await host.sendSetupInput(instance: provider.id, text: value, promptID: prompt)
                }
            }
            .id(prompt)
            if phase.active {
                Button("setup.action.cancel", role: .destructive) {
                    Task { await host.cancelSetup(instance: provider.id) }
                }
                .disabled(setup.startingSetup || setup.cancelling || host.connection != .connected)
            } else if phase != .verified {
                if phase == .failed && setup.flow?.error.code == VPErrorCode.setupStepFailed {
                    Text("login.cliFailed").foregroundStyle(.secondary)
                }
                if noPlan { Text("login.noPlan").foregroundStyle(.secondary) }
                HStack {
                    Button("agents.refresh") {
                        Task { await host.refreshProviders(instance: provider.id) }
                    }
                    Button("agents.retry") {
                        checking = true
                        Task {
                            defer { checking = false }
                            guard let plan = await host.setupPlan(instance: provider.id, loginTarget: target),
                                  plan.action == .login, !setup.isRunning else { noPlan = true; return }
                            noPlan = false
                            retry = plan
                        }
                    }
                }
                .disabled(checking || host.connection != .connected)
            }
        }
        .sheet(isPresented: Binding(get: { retry != nil }, set: { if !$0 { retry = nil } })) {
            if let retry {
                SetupConfirmSheet(provider: provider, plan: retry, loginTarget: target) {
                    host.requestSetup(instance: provider.id, action: .login, loginTarget: target)
                }
            }
        }
    }
}
