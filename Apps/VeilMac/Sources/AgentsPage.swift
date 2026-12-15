import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Every agent the host knows (ONB-02) organized as two layers:
/// 1) Shared CLI engines in the left master list and top overview card,
/// 2) Isolated accounts and per-account differentiated configuration on the right.
struct AgentsPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @State private var refreshing = false
    @State private var checkResult: String?
    @State private var checkFailed = false
    @State private var updateAll = false
    @State private var copiedPrompt = false
    @State private var addAccountDriver: AddAccountSelection?
    @State private var filter: AgentEngineFilter = .all
    @State private var selectedDriver: String?
    @State private var selectedAccountID: String?
    @State private var activeTab: AgentInspectorTab = .config
    @State private var pendingPlan: SetupPlanItem?

    private var providers: [VPProviderInstance] { AgentOrder.sorted(host.shell.providers.values) }
    private var groups: [AgentEngineGroup] {
        let visible = host.shell.providers.values.map { provider in
            let setup = host.setupStore(for: provider.id)
            return provider.presentingInstallation(setup.isInstall && setup.isRunning && setup.loginProgress == nil)
                .presentingLogin(setup.loginProgress?.active == true)
        }
        return AgentsDirectory.groups(from: visible, driverName: VeilLabels.driver)
    }
    private var filteredGroups: [AgentEngineGroup] {
        AgentsDirectory.filtered(groups, by: filter)
    }
    private var selectedGroup: AgentEngineGroup? {
        if let selectedDriver, let match = filteredGroups.first(where: { $0.driver == selectedDriver }) {
            return match
        }
        return filteredGroups.first
    }
    private var hasSupportedDriver: Bool {
        providers.contains { !$0.isSynthetic && $0.state != .unsupported }
    }
    private var realGroups: [AgentEngineGroup] { groups.filter { !$0.isSynthetic } }
    private var installedEnginesCount: Int { realGroups.filter(\.isInstalled).count }
    private var totalAccountsCount: Int { realGroups.reduce(0) { $0 + $1.accounts.count } }

    private var updateCount: Int { realGroups.filter(\.hasUpdate).count }

    /// Installs Veil may update by itself (ONB-05); deduplicate by driver so
    /// multiple accounts sharing one CLI update once.
    private var updatable: [VPProviderInstance] {
        var seen = Set(groups.filter { host.engineSetup($0).isRunning }.map(\.driver))
        return providers.filter {
            $0.state == .updateAvailable && !$0.isSynthetic && seen.insert($0.driver).inserted
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                HStack(spacing: 10) {
                    GlobalPageTitle(image: .agent, title: "agents.title")
                    if !realGroups.isEmpty {
                        HStack(spacing: 6) {
                            summaryPill(String(localized: "agents.summary.installed \(installedEnginesCount) \(realGroups.count)"))
                            summaryPill(String(localized: "agents.summary.accounts \(totalAccountsCount)"))
                            if updateCount > 0 {
                                summaryPill(String(localized: "agents.summary.updatable \(updateCount)"), accent: true)
                            }
                        }
                    }
                }
            } trailing: {
                HStack(spacing: 8) {
                    if updatable.count >= 2 {
                        Button { updateAll = true } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.up.circle")
                                Text("agents.update_all")
                            }
                        }
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(host.connection != .connected)
                    }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(VeilSetupPrompt.markdown, forType: .string)
                        copiedPrompt = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedPrompt = false
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: copiedPrompt ? "checkmark" : "doc.on.doc")
                            Text(copiedPrompt ? "agents.copied" : "agents.copy_setup_prompt")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    Button {
                        addAccountDriver = AddAccountSelection(driver: selectedGroup?.driver)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                            Text("agents.add_account")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(!hasSupportedDriver || host.connection != .connected)
                    Button { refresh("") } label: {
                        HStack(spacing: 5) {
                            if refreshing { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise") }
                            Text("agents.refresh_all")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(refreshing || host.connection != .connected)
                }
            }

            if let checkResult {
                Text(verbatim: checkResult)
                    .font(.callout)
                    .foregroundStyle(checkFailed ? VeilTheme.warning : VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .task(id: checkResult) {
                        guard !checkFailed else { return }
                        try? await Task.sleep(for: .seconds(6))
                        if !Task.isCancelled { self.checkResult = nil }
                    }
            }

            if groups.isEmpty && !host.shell.hasSnapshot {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groups.isEmpty {
                ContentUnavailableView("agents.empty.title", systemImage: "cpu")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    AgentsEngineList(
                        allGroups: groups,
                        filteredGroups: filteredGroups,
                        filter: $filter,
                        selectedDriver: $selectedDriver
                    )
                    .zIndex(1)
                    if let group = selectedGroup {
                        AgentEngineWorkspace(
                            group: group,
                            selectedAccountID: $selectedAccountID,
                            activeTab: $activeTab,
                            onAddAccount: { driver in addAccountDriver = AddAccountSelection(driver: driver) },
                            onUpdate: { provider in
                                Task {
                                    if let plan = await host.setupPlan(instance: provider.id, forUpdate: true) {
                                        pendingPlan = SetupPlanItem(provider: provider, plan: plan)
                                    }
                                }
                            },
                            onRefreshInstance: { instanceID in refresh(instanceID) },
                            onOpenSetupPlan: { provider in
                                if provider.usesModelProviders && provider.state == .notLoggedIn {
                                    window.providerSetup = .modelProviders(provider)
                                    return
                                }
                                Task {
                                    if let plan = await host.setupPlan(instance: provider.id) {
                                        pendingPlan = SetupPlanItem(provider: provider, plan: plan)
                                    }
                                }
                            }
                        )
                    } else {
                        ContentUnavailableView("agents.filter.empty", systemImage: "line.3.horizontal.decrease.circle")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { syncSelection() }
        .onChange(of: filteredGroups.map(\.driver)) { syncSelection() }
        .onChange(of: filter) { syncSelection() }
        .onChange(of: selectedDriver) { syncAccountSelection() }
        .task(id: host.connection == .connected ? providers.map { [$0.id, $0.version, $0.error.code] } : nil) {
            if host.connection == .connected { await host.agentLibrary.load(host) }
        }
        .sheet(isPresented: $updateAll) {
            UpdateAllSheet(providers: updatable)
                .environment(host)
        }
        .sheet(item: $addAccountDriver) { selection in
            AddAccountSheet(initialDriver: selection.driver) { created in
                filter = .all
                selectedDriver = created.driver
                selectedAccountID = created.id
                activeTab = .config
            }
            .environment(host)
        }
        .sheet(item: $pendingPlan) { item in
            AccountLoginSheet(provider: item.provider, target: "", plan: item.plan)
        }
    }

    private func summaryPill(_ text: String, accent: Bool = false) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5, weight: accent ? .semibold : .medium))
            .monospacedDigit()
            .foregroundStyle(accent ? VeilTheme.accent : VeilTheme.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(accent ? VeilTheme.accent.opacity(0.12) : VeilTheme.surface, in: Capsule())
    }

    private func syncSelection() {
        let visible = filteredGroups
        // An empty filter has no detail view. Keep the previous engine and account for the return trip.
        guard !visible.isEmpty else { return }
        if let selectedDriver, visible.contains(where: { $0.driver == selectedDriver }) {
            syncAccountSelection()
            return
        }
        selectedDriver = visible.first?.driver
        syncAccountSelection()
    }

    private func syncAccountSelection() {
        guard let group = selectedGroup else {
            selectedAccountID = nil
            return
        }
        if let selectedAccountID, group.accounts.contains(where: { $0.id == selectedAccountID }) {
            return
        }
        selectedAccountID = group.primary.id
    }

    private func refresh(_ instance: String) {
        guard !refreshing else { return }
        refreshing = true
        checkResult = nil
        Task {
            if let response = await host.checkAgentUpdates(instance: instance) {
                let checked = response.providers.filter { !$0.isSynthetic && (instance.isEmpty || $0.id == instance) }
                let failures = response.updateCheckFailures.map(VeilLabels.driver).joined(separator: ", ")
                checkFailed = !failures.isEmpty
                let count = Set(checked.filter { !$0.checkedUpdateVersion.isEmpty }.map(\.driver)).count
                if checkFailed {
                    checkResult = String(localized: "agents.check_failed \(failures)")
                } else if count > 0 {
                    checkResult = String(localized: "agents.summary.updatable \(count)")
                } else {
                    checkResult = String(localized: "agents.no_updates")
                }
            }
            if host.connection == .connected { await host.agentLibrary.load(host) }
            refreshing = false
        }
    }
}

private struct SetupPlanItem: Identifiable {
    let provider: VPProviderInstance
    let plan: VPSetupPlan
    var id: String { provider.id + ":" + plan.commands.joined(separator: "\n") }
}

enum AgentOrder {
    /// Agents Veil can run first, then the ones it cannot run yet, the example agent last.
    /// Within the same driver, the default account appears first.
    static func sorted(_ providers: some Sequence<VPProviderInstance>) -> [VPProviderInstance] {
        providers.sorted {
            (rank($0), VeilLabels.driver($0.driver), $0.isDefault ? 0 : 1, VeilLabels.instance($0), $0.id)
                < (rank($1), VeilLabels.driver($1.driver), $1.isDefault ? 0 : 1, VeilLabels.instance($1), $1.id)
        }
    }

    private static func rank(_ provider: VPProviderInstance) -> Int {
        provider.isSynthetic ? 2 : provider.state == .unsupported ? 1 : 0
    }
}

private struct AddAccountSelection: Identifiable {
    let id = UUID()
    let driver: String?
}

/// One agent's card (requirements §5.4): the same size for every agent, a
/// single primary button, and the facts its state calls for. Long output,
/// details and diagnostics open in sheets so the card never grows.
struct AgentCard: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let provider: VPProviderInstance
    let setup: SetupStore
    var siblingCount: Int = 1
    let refresh: () -> Void
    var onAddAccount: ((String) -> Void)? = nil
    @State private var plan: VPSetupPlan?
    @State private var sheet: AgentSheet?
    @State private var confirmDelete = false

    static let height: CGFloat = 178

    private var next: SetupNextStep? { SetupNextStep.of(provider, running: setup.isRunning) }
    private var name: String { VeilLabels.instance(provider) }
    private var installed: Bool { !provider.executablePath.isEmpty }
    private var supportsAccounts: Bool { !provider.isSynthetic && provider.state != .unsupported }
    /// Models in the agent's default list; hidden ones are only offered on request.
    private var modelCount: Int { provider.models.filter { !$0.hidden }.count }
    /// A flow that did not work out stays on the card until the next one starts.
    private var outcome: VPSetupFlow? { setup.flow.flatMap { [.failed, .cancelled].contains($0.phase) ? $0 : nil } }
    private var browserLink: URL? { setup.isRunning && (provider.state == .loggingIn || setup.flow?.action == .login) ? setup.link : nil }
    private var showsOutput: Bool { (setup.hasOutput || setup.loginProgress != nil) && (setup.isRunning || outcome != nil || setup.startFailed) }
    private var showsDiagnostics: Bool { provider.state == .error }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            details.padding(.top, 12)
            Spacer(minLength: 6)
            footer
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .topLeading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .sheet(item: Binding(get: { plan.map(PlanBox.init) }, set: { plan = $0?.plan })) { box in
            AccountLoginSheet(provider: provider, target: "", plan: box.plan)
        }
        .sheet(item: $sheet) { sheet in
            Group {
                switch sheet {
                case .environment: AgentEnvironmentSheet(provider: provider, setup: setup)
                case .output: SetupOutputSheet(provider: provider, setup: setup)
                case .details: AgentDetailSheet(provider: provider, refresh: refresh)
                case .diagnostics: DiagnosticsSheet(instanceID: provider.id, driver: provider.driver)
                case .rename: RenameAccountSheet(provider: provider)
                case .apiKey: APIKeySheet(provider: provider)
                case .cloudAuth: CloudAuthSheet(provider: provider)
                }
            }
            .environment(host)
        }
        .contextMenu {
            if supportsAccounts { accountMenuItems }
        }
        .alert("agents.account.delete.title", isPresented: $confirmDelete) {
            Button("agents.account.delete", role: .destructive) {
                Task { await host.deleteProvider(instance: provider.id) }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: {
            if siblingCount == 1 {
                Text("agents.account.delete.last \(name)")
            } else {
                Text("agents.account.delete.message \(name)")
            }
        }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 11) {
            AgentTile(provider.driver, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: name).font(.system(size: 14, weight: .semibold)).foregroundStyle(VeilTheme.primaryText).lineLimit(1)
                    if siblingCount > 1 && provider.isDefault {
                        Text("agents.detail.default")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                }
                HStack(spacing: 5) {
                    Circle().fill(tint).frame(width: 6, height: 6)
                    Text(verbatim: stateText).font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                action
                if supportsAccounts {
                    Menu {
                        accountMenuItems
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(width: 22, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(Text("agents.account.actions"))
                    .accessibilityLabel(Text("agents.account.actions"))
                }
            }
        }
    }

    @ViewBuilder private var accountMenuItems: some View {
        if !provider.capabilities.apiKeyEnvVar.isEmpty {
            Button("agents.apikey.configure") { sheet = .apiKey }
        }
        Button("agents.account.rename") { sheet = .rename }
        if siblingCount > 1 && !provider.isDefault {
            Button("agents.account.set_default") {
                Task { await host.setDefaultProvider(instance: provider.id) }
            }
        }
        if let onAddAccount {
            Button("agents.account.add_another") { onAddAccount(provider.driver) }
        }
        Divider()
        Button("agents.account.delete", role: .destructive) { confirmDelete = true }
            .disabled(setup.isRunning)
    }

    @ViewBuilder private var action: some View {
        if let next, next == .logIn || next == .setUp, !provider.usesModelProviders, !provider.capabilities.accountLoginTargets.isEmpty {
            Menu(next.title) { AccountLoginButtons(provider: provider) }
                .fixedSize()
        } else if setup.loginProgress?.active == true {
            Button("login.details") { sheet = .output }.buttonStyle(PrimaryCapsuleStyle())
        } else if setup.isRunning && setup.setupStage != nil {
            Button(setup.detailsTitle) { sheet = .output }.buttonStyle(SecondaryCapsuleStyle())
        } else if let next {
            Button(action: primary) { Text(next.title) }
                .buttonStyle(AnyCapsule(primary: next.isProminent))
        } else if provider.state == .unsupported {
            Text("agents.coming_soon")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .overlay(Capsule().strokeBorder(VeilTheme.border))
        } else {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let login = setup.loginProgress, login.active || setup.startFailed {
                Text(login.title).font(.callout)
            } else if let stage = setup.setupStage {
                SetupStatusLabel(setup: setup, stage: stage)
            } else if setup.isRunning, let flow = setup.flow {
                line(flow.phaseText ?? "", .primary)
                if let last = setup.lastLine {
                    Text(verbatim: last).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(VeilTheme.tertiaryText).lineLimit(1)
                }
            } else if let outcome, let text = outcome.phaseText {
                line(text, outcome.phase == .failed ? .danger : .secondary, lines: 3)
            } else {
                stateDetails
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var stateDetails: some View {
        switch provider.state {
        case .notInstalled:
            if let intro = VeilLabels.agentIntro(provider.driver) { line(intro, .primary, lines: 2) }
            if let needs = VeilLabels.agentNeeds(provider.driver) { line(needs, .secondary, lines: 2) }
        case .unsupported:
            if let intro = VeilLabels.agentIntro(provider.driver) { line(intro, .primary) }
            if provider.hasError {
                line(ErrorText.describe(provider.error), .warning)
            } else if installed {
                line(String(localized: "agents.version \(provider.version)"), .secondary)
            } else if let needs = VeilLabels.agentNeeds(provider.driver) {
                line(needs, .secondary)
            }
            line(String(localized: "agents.unsupported.note \(name)"), .tertiary, lines: 2)
        case .notLoggedIn:
            line(String(localized: "agents.version \(provider.version)"), .secondary)
            line(String(localized: provider.usesModelProviders ? "agents.providers.hint" : "agents.log_in_hint"), .tertiary, lines: 2)
        case .ready, .updateAvailable, .cannotAutoUpdate:
            // 可更新 shows current → new instead of the plain version (§5.4).
            if provider.state != .ready, !provider.checkedUpdateVersion.isEmpty {
                line(String(localized: "agents.version_arrow \(provider.updateFromVersion) \(provider.checkedUpdateVersion)"), .primary)
            } else {
                line(summary, .secondary)
            }
            if provider.hasAccount {
                line(VeilLabels.account(provider.account), .secondary)
            } else if let intro = VeilLabels.agentIntro(provider.driver) {
                line(intro, .tertiary, lines: 2)
            }
            if provider.state == .cannotAutoUpdate {
                line(String(localized: "agents.manual_update \(provider.installSourceLabel ?? VeilLabels.installSource(.unknown) ?? "")"),
                     .warning, lines: 2)
            } else if let usage {
                line(usage, provider.account.usage.contains { $0.usedPercent >= 90 } ? .warning : .tertiary)
            }
            // A runnable agent only carries an error when its version has known problems (ONB-07).
            if provider.hasError {
                line(VeilLabels.error(provider.error), .warning, lines: 2)
            }
        case .versionTooLow:
            if let minimum = provider.error.args["minimum"], !minimum.isEmpty {
                line(String(localized: "agents.version_too_low \(provider.version) \(minimum)"), .warning, lines: 2)
            } else {
                line(String(localized: "agents.version \(provider.version)"), .warning)
            }
            line(String(localized: "agents.version_too_low.reason"), .tertiary, lines: 2)
        case .error:
            line(provider.hasError ? ErrorText.describe(provider.error) : VeilLabels.provider(.error), .danger, lines: 3)
        default:
            line(VeilLabels.provider(provider.state), .secondary)
        }
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 14) {
            if installed, !provider.isSynthetic, !setup.isRunning {
                footerLink("library.environment") { sheet = .environment }
            }
            if installed, !provider.isSynthetic, !setup.isRunning, !provider.capabilities.apiKeyEnvVar.isEmpty {
                footerLink(provider.authMode == .apiKey ? "agents.apikey.manage" : "agents.apikey.use") { sheet = .apiKey }
            }
            if installed, !provider.isSynthetic, !setup.isRunning, !provider.capabilities.cloudProviders.isEmpty {
                footerLink(provider.authMode == .cloudProvider ? "agents.cloud.manage" : "agents.cloud.use") { sheet = .cloudAuth }
            }
            if installed, !provider.isSynthetic, !setup.isRunning, provider.usesModelProviders {
                footerLink("agents.providers.manage") { window.providerSetup = .modelProviders(provider) }
            } else if provider.isReady, !setup.isRunning, !provider.capabilities.accountLoginTargets.isEmpty {
                Menu(provider.accountLoginTitle) { AccountLoginButtons(provider: provider) }
                    .menuStyle(.borderlessButton).fixedSize().font(.system(size: 12))
            }
            if setup.setupStage != nil {
                if !setup.isRunning { footerLink(setup.detailsTitle) { sheet = .output } }
            } else if showsOutput { footerLink("setup.output.show") { sheet = .output } }
            if browserLink != nil { footerLink("agents.continue_in_browser") { setup.openLogin() } }
            if showsDiagnostics { footerLink("agents.diagnostics") { sheet = .diagnostics } }
            if installed, !showsOutput, browserLink == nil, !showsDiagnostics {
                Text(verbatim: location)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: provider.executablePath))
            }
            Spacer(minLength: 0)
        }
        .frame(height: 16)
    }

    private func footerLink(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(VeilTheme.link)
    }

    private enum Tone { case primary, secondary, tertiary, warning, danger }

    private func line(_ text: String, _ tone: Tone, lines: Int = 1) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12.5))
            .foregroundStyle(color(tone))
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .primary: VeilTheme.primaryText
        case .secondary: VeilTheme.secondaryText
        case .tertiary: VeilTheme.tertiaryText
        case .warning: VeilTheme.warning
        case .danger: VeilTheme.danger
        }
    }

    // MARK: Facts

    private var stateText: String {
        let base: String
        if provider.state == .unsupported {
            base = installed ? String(localized: "agents.state.unsupported.installed") : String(localized: "agents.state.unsupported.missing")
        } else {
            base = VeilLabels.providerState(provider)
        }
        let driverName = VeilLabels.driver(provider.driver)
        if siblingCount > 1, !provider.displayName.isEmpty, !provider.displayName.localizedStandardContains(driverName) {
            return "\(driverName) · \(base)"
        }
        return base
    }

    private var tint: Color {
        switch provider.state {
        case .ready, .updateAvailable: VeilTheme.added
        case .error: VeilTheme.danger
        case .checking, .installing, .loggingIn: VeilTheme.secondaryText
        case .unsupported: VeilTheme.tertiaryText
        default: VeilTheme.warning
        }
    }

    /// "Version 0.147.0 · 6 models".
    private var summary: String {
        var parts = [String(localized: "agents.version \(provider.version)")]
        if modelCount > 0 { parts.append(String(localized: "agents.models \(modelCount)")) }
        return parts.joined(separator: " · ")
    }

    /// "Weekly limit 31% used · resets Dec 16", for each window the agent reports.
    private var usage: String? {
        let windows = provider.account.usage.map { window in
            [VeilLabels.usage(window), VeilLabels.usageReset(window)].compactMap { $0 }.joined(separator: " · ")
        }
        return windows.isEmpty ? nil : windows.joined(separator: " · ")
    }

    /// Where the CLI lives and who manages it.
    private var location: String {
        let path = (provider.executablePath as NSString).abbreviatingWithTildeInPath
        guard let source = provider.installSourceLabel else { return path }
        return "\(path) · \(source)"
    }

    private func primary() {
        switch next {
        case .cancel:
            Task { await host.cancelSetup(instance: provider.id) }
        case .manage:
            sheet = .details
        case .retry:
            refresh()
        case .configureProviders:
            window.providerSetup = .modelProviders(provider)
        case .setUp, .logIn, .update, .copyCommand:
            Task { plan = await host.setupPlan(instance: provider.id) }
        case nil:
            break
        }
    }
}

/// A plan as a sheet item.
struct PlanBox: Identifiable {
    let plan: VPSetupPlan
    var id: String { plan.commands.joined(separator: "\n") }
}

/// Primary or secondary capsule, chosen at runtime.
struct AnyCapsule: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        if primary { PrimaryCapsuleStyle().makeBody(configuration: configuration) } else { SecondaryCapsuleStyle().makeBody(configuration: configuration) }
    }
}
