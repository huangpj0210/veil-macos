import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private struct PendingProviderLogin: Identifiable {
    let provider: VPProviderInstance
    let target: String
    let plan: VPSetupPlan
    var id: String { "\(provider.id)/\(target)" }
}

private struct KeySheetItem: Identifiable {
    let option: VPModelProviderOption
    var id: String { option.id }
}

/// Graphical configuration of upstream model providers inside one isolated
/// instance (e.g. Pi): subscription sign-in via official CLI or per-provider
/// API keys stored in Veil's Keychain.
struct ModelProvidersPanel: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    var onAddAccount: (() -> Void)? = nil
    var onShowOutput: (() -> Void)? = nil
    let onSignIn: (VPProviderInstance, String, VPSetupPlan) -> Void

    @State private var searchQuery = ""
    @State private var keySheetOption: KeySheetItem?
    @State private var disconnectTarget: VPModelProviderOption?
    @State private var disconnectingID: String?
    @State private var planningTarget: String?
    @State private var actionError: String?
    @State private var showTerminalOutput = false

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var setup: SetupStore { host.setupStore(for: provider.id) }
    private var environment: VPAgentEnvironment? {
        host.agentLibrary.catalog.environments.first { $0.instanceID == provider.id }
    }
    private var connectedCounts: [String: Int] { live.connectedModelProviders }
    private var busy: Bool {
        host.connection != .connected || setup.isRunning || disconnectingID != nil || planningTarget != nil
    }

    private var options: [VPModelProviderOption] { live.capabilities.modelProviders }

    private var connectedOptions: [VPModelProviderOption] {
        options.filter { connectedCounts[$0.id, default: 0] > 0 }
    }

    private var subscriptionOptions: [VPModelProviderOption] {
        options.filter { connectedCounts[$0.id, default: 0] == 0 && $0.accountLogin }
    }

    private var apiKeyOptions: [VPModelProviderOption] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return options.filter { option in
            guard connectedCounts[option.id, default: 0] == 0, !option.apiKeyEnvVar.isEmpty else { return false }
            if trimmed.isEmpty { return true }
            return option.displayName.localizedLowercase.contains(trimmed)
                || option.id.localizedLowercase.contains(trimmed)
                || option.apiKeyEnvVar.localizedLowercase.contains(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            isolationNotice

            if let actionError {
                Text(verbatim: actionError)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let status = setup.providerBanner(for: live) {
                HStack(spacing: 10) {
                    if status.phase.active { ProgressView().controlSize(.small) }
                    status.title.font(.headline).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("login.details") {
                        if let onShowOutput { onShowOutput() } else { showTerminalOutput = true }
                    }
                }
                .padding(12)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            }

            connectedSection

            if !subscriptionOptions.isEmpty {
                subscriptionSection
            }

            apiKeySection

            if environment?.isolated == true, !live.executablePath.isEmpty {
                advancedFooter
            }
        }
        .sheet(item: $keySheetOption) { item in
            ModelProviderKeySheet(provider: live, option: item.option)
                .environment(host)
        }
        .sheet(isPresented: $showTerminalOutput) {
            SetupOutputSheet(provider: live, setup: setup)
                .environment(host)
        }
        .confirmationDialog(
            Text("providers.panel.disconnect.title \(disconnectTarget?.displayName ?? "")"),
            isPresented: Binding(get: { disconnectTarget != nil }, set: { if !$0 { disconnectTarget = nil } }),
            titleVisibility: .visible
        ) {
            if let target = disconnectTarget {
                Button("providers.panel.disconnect", role: .destructive) {
                    disconnect(target)
                }
            }
            Button("setup.confirm.cancel", role: .cancel) { disconnectTarget = nil }
        } message: {
            if let target = disconnectTarget {
                Text("providers.panel.disconnect.message \(target.displayName)")
            }
        }
    }

    private var isolationNotice: some View {
        HStack(alignment: .center, spacing: 12) {
            Label {
                Text("providers.panel.isolation_note \(VeilLabels.driver(live.driver))")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "person.2.badge.key")
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 8)
            if let onAddAccount {
                Button("providers.panel.add_account \(VeilLabels.driver(live.driver))", action: onAddAccount)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected)
            }
        }
        .padding(12)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var connectedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("providers.panel.connected")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            if connectedOptions.isEmpty {
                Text("providers.panel.empty_connected_hint")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(connectedOptions.enumerated()), id: \.element.id) { index, option in
                        if index > 0 { Divider() }
                        connectedRow(option, modelCount: connectedCounts[option.id, default: 0])
                    }
                }
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
    }

    private func connectedRow(_ option: VPModelProviderOption, modelCount: Int) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: option.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(methodTitle(for: option))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.added)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(VeilTheme.added.opacity(0.12), in: Capsule())
                }
                Text("providers.panel.connected_models \(modelCount)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .monospacedDigit()
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if !option.apiKeyEnvVar.isEmpty {
                    Button("providers.panel.change_key") {
                        actionError = nil
                        keySheetOption = KeySheetItem(option: option)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(busy)
                }
                Button("providers.panel.disconnect", role: .destructive) {
                    actionError = nil
                    disconnectTarget = option
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(busy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var subscriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("providers.panel.subscription_section")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            VStack(spacing: 0) {
                ForEach(Array(subscriptionOptions.enumerated()), id: \.element.id) { index, option in
                    if index > 0 { Divider() }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: option.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            if let targetLabel = live.capabilities.accountLoginTargets[option.id],
                               targetLabel != option.displayName {
                                Text(verbatim: targetLabel)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("providers.panel.sign_in") {
                            startSignIn(option.id)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(busy)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }
            }
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("providers.panel.apikey_section")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                    TextField("providers.panel.apikey_search", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(width: 210)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border))
            }

            if apiKeyOptions.isEmpty {
                Text("providers.panel.no_matches")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(apiKeyOptions.enumerated()), id: \.element.id) { index, option in
                        if index > 0 { Divider() }
                        apiKeyRow(option)
                    }
                }
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
    }

    private func apiKeyRow(_ option: VPModelProviderOption) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: option.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(verbatim: option.apiKeyEnvVar)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(VeilTheme.surface, in: Capsule())
                }
                if option.id == "google" {
                    Text("providers.panel.google_key_note \(VeilLabels.driver(live.driver))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            Spacer(minLength: 8)
            Button("providers.panel.add_key") {
                actionError = nil
                keySheetOption = KeySheetItem(option: option)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(busy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var advancedFooter: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("providers.panel.advanced_terminal \(VeilLabels.driver(live.driver))")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("providers.panel.advanced_terminal_hint")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 8)
            Button("library.configure") {
                actionError = nil
                Task {
                    if !setup.isRunning {
                        await host.startSetup(instance: live.id, action: .configure)
                    }
                    if let onShowOutput {
                        onShowOutput()
                    } else {
                        showTerminalOutput = true
                    }
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(busy)
        }
        .padding(12)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func methodTitle(for option: VPModelProviderOption) -> LocalizedStringKey {
        switch (option.accountLogin, !option.apiKeyEnvVar.isEmpty) {
        case (true, false): "providers.panel.method.subscription"
        case (false, true): "providers.panel.method.apikey"
        default: "providers.panel.method.connected"
        }
    }

    private func startSignIn(_ target: String) {
        guard !busy else { return }
        actionError = nil
        planningTarget = target
        Task {
            defer { planningTarget = nil }
            guard let plan = await host.setupPlan(instance: live.id, loginTarget: target),
                  plan.action == .login else {
                actionError = String(localized: "login.targetFailed \(live.loginTargetName(target))") + " · " + String(localized: "login.noPlan")
                return
            }
            onSignIn(live, target, plan)
        }
    }

    private func disconnect(_ option: VPModelProviderOption) {
        guard !busy else { return }
        disconnectTarget = nil
        disconnectingID = option.id
        actionError = nil
        Task {
            defer { disconnectingID = nil }
            do {
                _ = try await host.removeProviderAPIKey(instance: live.id, modelProvider: option.id)
            } catch let error as VPRemoteError {
                actionError = ErrorText.describe(error.error)
            } catch {
                actionError = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}

struct ModelProvidersSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance

    @State private var pendingLogin: PendingProviderLogin?
    @State private var showAddAccount = false
    @State private var activeProviderID: String?

    private var live: VPProviderInstance { host.shell.providers[activeProviderID ?? provider.id] ?? provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(live.driver, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("providers.panel.title")
                        .font(.title3.weight(.semibold))
                    Text(verbatim: VeilLabels.instance(live))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("agents.done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Divider()

            ScrollView {
                ModelProvidersPanel(
                    provider: live,
                    onAddAccount: { showAddAccount = true }
                ) { targetProvider, target, plan in
                    pendingLogin = PendingProviderLogin(provider: targetProvider, target: target, plan: plan)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(22)
        .frame(width: 640, height: 600)
        .sheet(item: $pendingLogin) { item in
            AccountLoginSheet(provider: item.provider, target: item.target, plan: item.plan)
                .environment(host)
        }
        .sheet(isPresented: $showAddAccount) {
            AddAccountSheet(initialDriver: live.driver) { created in
                activeProviderID = created.id
            }
            .environment(host)
        }
        .onExitCommand { dismiss() }
    }
}

struct ModelProviderKeySheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let option: VPModelProviderOption

    @State private var apiKey = ""
    @State private var saving = false
    @State private var result: LoginProgress?

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var trimmed: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(live.driver, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("providers.key_sheet.title \(option.displayName)")
                        .font(.title3.weight(.semibold))
                    Text(verbatim: VeilLabels.instance(live))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if let phase = saving ? LoginProgress.verifying : result {
                ProviderLoginStatus(name: option.displayName, phase: phase).title.font(.headline)
            }
            if result != .verified {
                APIKeyFormFields(
                    envLabel: option.apiKeyEnvVar,
                    apiKey: $apiKey,
                    errorText: result == .failed ? String(localized: "login.keyRecovery") : nil,
                    onSubmit: save
                )
                .disabled(saving)
            }

            HStack {
                Spacer()
                if result == .verified {
                    Button("agents.close") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction).disabled(saving)
                    Button("agents.apikey.save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(saving || trimmed.isEmpty || host.connection != .connected)
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard !saving, !trimmed.isEmpty else { return }
        saving = true
        result = nil
        Task {
            defer { saving = false }
            let updated = try? await host.setProviderAPIKey(instance: live.id, apiKey: trimmed, modelProvider: option.id)
            apiKey = ""
            result = updated?.isReady == true && updated?.connectedModelProviders[option.id] != nil ? .verified : .failed
        }
    }
}
