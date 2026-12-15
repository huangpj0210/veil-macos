import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: - Layer 3: Per-Account Differentiated Inspector

struct AgentAccountInspector: View {
    @Environment(HostStore.self) var host
    @Environment(WindowModel.self) var window
    let provider: VPProviderInstance
    let singleAccount: Bool
    @Binding var activeTab: AgentInspectorTab
    var onAddAccount: (() -> Void)? = nil
    let onRefresh: () -> Void
    let onOpenSetupPlan: () -> Void
    let onShowOutput: () -> Void

    @State var modelQuery = ""
    @State var modelProviderFilter = ""
    @State var refreshingCatalog = false
    @State private var showAPIKeySheet = false
    @State private var showCloudAuthSheet = false

    var environment: VPAgentEnvironment? {
        host.agentLibrary.catalog.environments.first { $0.instanceID == provider.id }
    }

    var isSynthetic: Bool { provider.isSynthetic }
    private var usageRecord: UsageRecord? { host.usage.record(for: provider) }
    private var liveUsage: VPProviderUsageResponse? { usageRecord?.response }
    private var loadingUsage: Bool { usageRecord?.loading == true }
    private var usageError: String? { usageRecord?.failure?.localizedMessage }
    private var pendingUsageLabel: LocalizedStringKey {
        switch host.connection {
        case .connecting: "host.connecting"
        case .connected: "usage.loading"
        case .unreachable: "settings.host_offline.title"
        }
    }
    private var setup: SetupStore { host.setupStore(for: provider.id) }
    private var setupOutcome: VPSetupFlow? {
        setup.flow.flatMap { ![.install, .update].contains($0.action) && [.failed, .cancelled].contains($0.phase) ? $0 : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isSynthetic {
                inspectorHeader
                    .padding(.bottom, 12)
            }
            tabBar
            Divider()
            tabBody
                .padding(.top, 16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showAPIKeySheet) {
            APIKeySheet(provider: provider).environment(host)
        }
        .sheet(isPresented: $showCloudAuthSheet) {
            CloudAuthSheet(provider: provider).environment(host)
        }
    }

    private var singleWindowQuota: Double? {
        let windows = provider.canQueryUsage ? liveUsage?.account.usage ?? [] : provider.account.usage
        guard usageError == nil, windows.count == 1, let window = windows.first else { return nil }
        return UsageMetrics.remainingPercent(window)
    }

    private var inspectorHeader: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: String(localized: "agents.inspector.title \(VeilLabels.instance(provider))"))
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(VeilLabels.instance(provider))
                HStack(spacing: 8) {
                    if provider.state == .ready && setup.loginProgress?.active != true {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(VeilTheme.added)
                    }
                    if let login = setup.loginProgress, login.active {
                        (setup.providerStatus(for: provider)?.title ?? Text(login.title))
                    } else if provider.state == .notLoggedIn && activeTab == .config && !provider.usesModelProviders {
                        Text("agents.log_in_hint")
                    } else {
                        Text(verbatim: VeilLabels.providerState(provider))
                    }
                    if singleAccount && provider.isReady, let remaining = singleWindowQuota {
                        Label(String(localized: "usage.remaining \(remaining.formatted(.percent.scale(1).precision(.fractionLength(0...1))))"),
                              systemImage: "gauge.with.dots.needle.50percent")
                            .foregroundStyle(remaining <= 10 ? VeilTheme.warning : VeilTheme.secondaryText)
                    }
                    if environment?.isolated == true {
                        Label("agents.engine.isolated_badge", systemImage: "lock.shield")
                    }
                }
                .font(.callout)
                .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 0)
            if environment?.isolated == true {
                Button {
                    Task {
                        if !setup.isRunning { await host.startSetup(instance: provider.id, action: .configure) }
                        onShowOutput()
                    }
                } label: {
                    Label("library.configure", systemImage: "terminal")
                }
                .labelStyle(.iconOnly)
                .help(Text("library.configure"))
            }
            Button {
                onRefresh()
                if provider.isReady && provider.capabilities.accountUsage {
                    host.usage.refresh(provider: provider)
                }
            } label: {
                Label("agents.account.refresh", systemImage: "arrow.clockwise")
            }
            .labelStyle(.iconOnly)
            .help(Text("agents.account.refresh"))
            if singleAccount {
                if let onAddAccount {
                    Button(action: onAddAccount) {
                        Label("agents.accounts.add", systemImage: "plus")
                    }
                }
                AgentAccountMenu(provider: provider, setup: setup, siblingCount: 1)
            }
        }
        .buttonStyle(.borderless)
        .disabled(host.connection != .connected)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(AgentInspectorTab.allCases) { tab in
                let selected = activeTab == tab
                Button {
                    activeTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Text(tab.title)
                        if tab == .models && !provider.models.isEmpty {
                            Text(verbatim: "\(provider.models.count)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.tertiaryText)
                        }
                    }
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.secondaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .overlay(alignment: .bottom) {
                        if selected {
                            Rectangle().fill(VeilTheme.accent).frame(height: 2)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var tabBody: some View {
        switch activeTab {
        case .config:
            configTab
        case .models:
            modelsTab
        case .isolation:
            isolationTab
        case .skills:
            resourcesTab(.skills)
        case .mcp:
            resourcesTab(.mcp)
        }
    }

    // MARK: Tab 1 — Per-Account Differentiated Config

    private var resolvedDefaultModel: VPModelInfo? {
        let modelID = provider.preferences.defaultModel
        if !modelID.isEmpty, let found = provider.models.first(where: { $0.id == modelID }) {
            return found
        }
        return provider.models.first(where: \.isDefault) ?? provider.models.first
    }

    @ViewBuilder private var configTab: some View {
        if isSynthetic {
            Text("agents.config.replay_note")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                if setup.providerStatus(for: provider) == nil {
                    if let login = setup.loginProgress, login != .verified {
                        HStack {
                            Text(login.title)
                            Spacer()
                            Button("login.details", action: onShowOutput)
                                .buttonStyle(PrimaryCapsuleStyle())
                        }
                        .padding(14)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                    } else if setup.isRunning, setup.setupStage == nil, let flow = setup.flow {
                        setupProgressCard(flow)
                    } else if let outcome = setupOutcome {
                        setupOutcomeCard(outcome)
                    }
                }

                if provider.usesModelProviders {
                    ModelProvidersPanel(provider: provider, onAddAccount: onAddAccount, onShowOutput: onShowOutput) { targetProvider, target, plan in
                        window.providerSetup = .login(targetProvider, target, plan)
                    }
                } else if provider.state == .notLoggedIn && !setup.isRunning {
                    notLoggedInBanner
                }

                if provider.state != .notLoggedIn && provider.state != .loggingIn {
                    defaultModelAndOptionsSection
                    defaultRuntimeModeCard
                    if provider.capabilities.accountUsage || provider.hasAccount || liveUsage != nil {
                        usageCard
                    }
                    if !provider.usesModelProviders && !setup.isRunning {
                        if !provider.capabilities.accountLoginTargets.isEmpty { loginTargetsCard }
                        if !provider.capabilities.apiKeyEnvVar.isEmpty { apiKeyAuthCard }
                        if !provider.capabilities.cloudProviders.isEmpty { cloudAuthCard }
                    }
                    AgentsSwitchPolicyCard(provider: provider)
                }
            }
        }
    }

    private func setupProgressCard(_ flow: VPSetupFlow) -> some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: VeilLabels.providerState(provider))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                if let text = flow.phaseText {
                    Text(verbatim: text)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                if let last = setup.lastLine {
                    Text(verbatim: last)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if (provider.state == .loggingIn || flow.action == .login), setup.link != nil {
                    Button("agents.continue_in_browser") { setup.openLogin() }
                        .buttonStyle(SecondaryCapsuleStyle())
                }
                if setup.hasOutput {
                    Button("setup.output.show", action: onShowOutput)
                        .buttonStyle(SecondaryCapsuleStyle())
                }
                Button("setup.action.cancel") {
                    Task { await host.cancelSetup(instance: provider.id) }
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func setupOutcomeCard(_ outcome: VPSetupFlow) -> some View {
        HStack(spacing: 12) {
            if let text = outcome.phaseText {
                Text(verbatim: text)
                    .font(.system(size: 12))
                    .foregroundStyle(outcome.phase == .failed ? VeilTheme.danger : VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if setup.hasOutput {
                Button("setup.output.show", action: onShowOutput)
                    .buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var notLoggedInBanner: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("agents.config.login_required.title")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("agents.config.login_required.body")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            FlowWrap(spacing: 8) {
                if !provider.capabilities.accountLoginTargets.isEmpty {
                    Menu("setup.action.log_in") {
                        AccountLoginButtons(provider: provider)
                    }
                    .fixedSize()
                } else {
                    Button("setup.action.log_in", action: onOpenSetupPlan)
                        .buttonStyle(PrimaryCapsuleStyle())
                }
                if !provider.capabilities.apiKeyEnvVar.isEmpty {
                    Button("agents.apikey.use") { showAPIKeySheet = true }
                        .buttonStyle(SecondaryCapsuleStyle())
                }
                if !provider.capabilities.cloudProviders.isEmpty {
                    Button("agents.cloud.use") { showCloudAuthSheet = true }
                        .buttonStyle(SecondaryCapsuleStyle())
                }
            }
            .disabled(host.connection != .connected)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var apiKeyAuthCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("agents.apikey.section")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if provider.authMode == .apiKey {
                        Text(verbatim: provider.capabilities.apiKeyEnvVar)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(VeilTheme.surface, in: Capsule())
                    }
                }
                Text(provider.authMode == .apiKey ? "agents.apikey.mode.apikey" : "agents.apikey.mode.vendor")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 12)
            Button(provider.authMode == .apiKey ? "agents.apikey.manage" : "agents.apikey.use") {
                showAPIKeySheet = true
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(host.connection != .connected)
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var cloudAuthCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("agents.cloud.section")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if provider.authMode == .cloudProvider, !provider.cloudProvider.isEmpty {
                        Text(verbatim: provider.cloudProvider)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(VeilTheme.surface, in: Capsule())
                    }
                }
                Text(provider.authMode == .cloudProvider ? "agents.cloud.mode.active" : "agents.cloud.mode.inactive")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 12)
            Button(provider.authMode == .cloudProvider ? "agents.cloud.manage" : "agents.cloud.use") {
                showCloudAuthSheet = true
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(host.connection != .connected)
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var loginTargetsCard: some View {
        let hasPlanModels = provider.models.contains(where: \.nonInteractiveApprovals)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.accountLoginTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(provider.loginRegions.isEmpty ? "picker.account.isolated" : "picker.account.region.hint")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer(minLength: 12)
                HStack(spacing: 8) {
                    AccountLoginButtons(provider: provider)
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
            if hasPlanModels {
                Label("picker.account.availability", systemImage: "checkmark.shield")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var defaultModelAndOptionsSection: some View {
        let modelProviders = ModelPickerRows.modelProviders(of: provider)
        let hasHidden = provider.models.contains(where: \.hidden)
        let showHidden = provider.preferences.showHiddenModels
        let selectableModels = provider.models.filter { model in
            (showHidden || !model.hidden) && (modelProviderFilter.isEmpty || model.providerID == modelProviderFilter)
        }
        let activeModel = resolvedDefaultModel
        let efforts = activeModel?.efforts ?? []
        let tiers = activeModel?.serviceTiers ?? []

        return VStack(alignment: .leading, spacing: 12) {
            let hasOptions = !efforts.isEmpty || !tiers.isEmpty
            let columns = hasOptions ? [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)]
                                     : [GridItem(.flexible())]
            LazyVGrid(columns: columns, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("agents.config.default_model")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 8)
                        if hasHidden {
                            Toggle("agents.config.show_hidden", isOn: Binding(
                                get: { provider.preferences.showHiddenModels },
                                set: { next in
                                    var prefs = provider.preferences
                                    prefs.showHiddenModels = next
                                    savePreferences(prefs)
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                        }
                    }

                    if modelProviders.count > 1 {
                        Picker("picker.providers", selection: $modelProviderFilter) {
                            Text("picker.providers.all").tag("")
                            ForEach(modelProviders) { item in
                                Text(verbatim: item.name).tag(item.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }

                    if selectableModels.isEmpty {
                        HStack {
                            Text("agents.models.pending")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Spacer()
                            Button("picker.catalog.refresh") { refreshCatalog() }
                                .buttonStyle(SecondaryCapsuleStyle())
                                .disabled(refreshingCatalog || host.connection != .connected)
                        }
                    } else {
                        Picker("agents.config.default_model", selection: Binding(
                            get: { provider.preferences.defaultModel },
                            set: { chooseDefaultModel($0) }
                        )) {
                            Text("agents.config.model_follow_catalog").tag("")
                            ForEach(selectableModels, id: \.id) { model in
                                Text(verbatim: modelPickerLabel(model)).tag(model.id)
                            }
                        }
                        .labelsHidden()
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))

                if hasOptions {
                    VStack(alignment: .leading, spacing: 12) {
                        if !efforts.isEmpty {
                            effortControl(efforts: efforts, model: activeModel)
                        }
                        if !tiers.isEmpty {
                            serviceTierControl(tiers: tiers, model: activeModel)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
            if provider.capabilities.nativeCompactWindow {
                NativeCompactionSetting(provider: provider)
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(VeilTheme.border))
            }
        }
    }

    private func modelPickerLabel(_ model: VPModelInfo) -> String {
        var name = VeilLabels.model(model)
        if model.hidden { name += " [\(String(localized: "agents.models.hidden"))]" }
        if !model.providerName.isEmpty { name += " · \(model.providerName)" }
        return name
    }

    private func effortControl(efforts: [String], model: VPModelInfo?) -> some View {
        let activeEffort = provider.preferences.defaultEffort
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("composer.effort")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer()
                if let def = model?.defaultEffort, !def.isEmpty {
                    Text(verbatim: String(localized: "agents.config.default_tag \(VeilLabels.effort(def))"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            FlowWrap(spacing: 6) {
                optionPill(label: String(localized: "agents.config.follow_model"), selected: activeEffort.isEmpty) {
                    var prefs = provider.preferences
                    prefs.defaultEffort = ""
                    savePreferences(prefs)
                }
                ForEach(efforts, id: \.self) { effort in
                    optionPill(label: VeilLabels.effort(effort), selected: activeEffort == effort) {
                        var prefs = provider.preferences
                        prefs.defaultEffort = effort
                        savePreferences(prefs)
                    }
                }
            }
        }
    }

    @ViewBuilder private func serviceTierControl(tiers: [VPServiceTier], model: VPModelInfo?) -> some View {
        if let fastTier = ModelCatalog.fastTier(of: model) {
            let defaultIsFast = model?.defaultServiceTier == fastTier.id
            let currentTier = provider.preferences.defaultServiceTier
            let isFastEnabled = currentTier == fastTier.id || (currentTier.isEmpty && defaultIsFast)
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(
                    get: { isFastEnabled },
                    set: { enabled in
                        var prefs = provider.preferences
                        if enabled {
                            prefs.defaultServiceTier = fastTier.id
                        } else {
                            prefs.defaultServiceTier = defaultIsFast ? "standard" : ""
                        }
                        savePreferences(prefs)
                    }
                )) {
                    Text(verbatim: VeilLabels.serviceTier(fastTier))
                        .font(.system(size: 13, weight: .semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                if !fastTier.description_p.isEmpty {
                    Text(verbatim: fastTier.description_p)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("picker.tier")
                    .font(.system(size: 13, weight: .semibold))
                FlowWrap(spacing: 6) {
                    let current = provider.preferences.defaultServiceTier
                    optionPill(label: String(localized: "picker.tier.standard"), selected: current.isEmpty || current == "standard") {
                        var prefs = provider.preferences
                        prefs.defaultServiceTier = (model?.defaultServiceTier.isEmpty == false) ? "standard" : ""
                        savePreferences(prefs)
                    }
                    ForEach(tiers, id: \.id) { tier in
                        optionPill(label: VeilLabels.serviceTier(tier), selected: current == tier.id) {
                            var prefs = provider.preferences
                            prefs.defaultServiceTier = tier.id
                            savePreferences(prefs)
                        }
                    }
                }
            }
        }
    }

    private func optionPill(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : VeilTheme.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected ? VeilTheme.accent : VeilTheme.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(selected ? VeilTheme.accent : VeilTheme.border))
        }
        .buttonStyle(.plain)
    }

    private var defaultRuntimeModeCard: some View {
        let supportedModes = provider.capabilities.permissionModes
        let allModes: [VPRuntimeMode] = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
        let saved = provider.preferences.defaultRuntimeMode

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("agents.config.default_mode")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text("agents.config.default_mode.hint")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer()
                if saved != .unspecified {
                    Button("agents.config.reset_mode") {
                        var prefs = provider.preferences
                        prefs.defaultRuntimeMode = .unspecified
                        savePreferences(prefs)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.link)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 195), spacing: 8)], spacing: 8) {
                ForEach(allModes, id: \.self) { mode in
                    let supported = supportedModes.contains(mode)
                    let selected = saved == mode && supported
                    let native = provider.capabilities.modeSupport.nativeModeLabel(for: mode)
                    Button {
                        guard supported else { return }
                        var prefs = provider.preferences
                        prefs.defaultRuntimeMode = (saved == mode) ? .unspecified : mode
                        savePreferences(prefs)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: VeilLabels.mode(mode))
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(supported ? VeilTheme.primaryText : VeilTheme.tertiaryText)
                                Spacer(minLength: 4)
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(VeilTheme.accent)
                                }
                            }
                            Text(verbatim: supported ? (native ?? String(localized: "agents.capabilities.supported"))
                                 : String(localized: "agents.capabilities.unsupported"))
                                .font(.system(size: 11, design: supported && native != nil ? .monospaced : .default))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(selected ? VeilTheme.accent.opacity(0.12) : VeilTheme.surface,
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(selected ? VeilTheme.accent : VeilTheme.border))
                        .opacity(supported ? 1 : 0.55)
                    }
                    .buttonStyle(.plain)
                    .disabled(!supported)
                }
            }
            if supportedModes.contains(.supervised) {
                Text("composer.mode.supervised.notice")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var usageCard: some View {
        let account = liveUsage?.account ?? provider.account
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("usage.title")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if !VeilLabels.account(account).isEmpty {
                        Text(verbatim: VeilLabels.account(account))
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    UsageAccountIdentityRow(account: account)
                }
                Spacer()
                if account.hasCredits {
                    Text(verbatim: "\(String(localized: "usage.balance")): \(VeilLabels.creditBalance(account.credits))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                }
                if provider.capabilities.accountUsage && provider.isReady {
                    Button {
                        host.usage.refresh(provider: provider)
                    } label: {
                        HStack(spacing: 4) {
                            if loadingUsage { ProgressView().controlSize(.mini) }
                            else { Image(systemName: "arrow.clockwise") }
                            Text("agents.usage.refresh")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(loadingUsage || host.connection != .connected)
                }
            }
            if account.hasResetCredits && account.resetCredits.availableCount > 0 {
                UsageResetCreditsStrip(resetCredits: account.resetCredits, accent: UsageAccentPalette.color(for: account.accent))
            }
            if let usageError {
                Text(verbatim: usageError).font(.system(size: 12)).foregroundStyle(VeilTheme.warning)
            } else if provider.canQueryUsage && liveUsage == nil {
                Text(pendingUsageLabel).font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
            } else if account.usage.isEmpty && !account.hasCredits {
                Text("usage.unavailable").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
            } else {
                ForEach(Array(account.usage.enumerated()), id: \.offset) { _, window in
                    CompactQuotaBar(window: window)
                }
                if UsageMetrics.showsFreeModelQuotaHint(account: account) {
                    Text("agents.account.free_model_quota_hint")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    // MARK: Actions

    func chooseDefaultModel(_ modelID: String) {
        var prefs = provider.preferences
        prefs.defaultModel = modelID
        let targetModel = modelID.isEmpty ? provider.models.first(where: \.isDefault) : provider.models.first { $0.id == modelID }
        if !prefs.defaultEffort.isEmpty, !(targetModel?.efforts.contains(prefs.defaultEffort) ?? false) {
            prefs.defaultEffort = ""
        }
        if !prefs.defaultServiceTier.isEmpty, prefs.defaultServiceTier != "standard",
           !(targetModel?.serviceTiers.contains { $0.id == prefs.defaultServiceTier } ?? false) {
            prefs.defaultServiceTier = ""
        }
        savePreferences(prefs)
    }

    func savePreferences(_ preferences: VPProviderPreferences) {
        Task { await host.saveProviderPreferences(instance: provider.id, preferences) }
    }

    func refreshCatalog() {
        guard !refreshingCatalog else { return }
        refreshingCatalog = true
        Task {
            defer { refreshingCatalog = false }
            await host.refreshModelCatalog(instance: provider.id)
        }
    }

    func toggleSkill(_ skill: VPSkill) {
        var next = skill
        var ids = Set(next.excludedInstances)
        if !ids.insert(provider.id).inserted { ids.remove(provider.id) }
        next.excludedInstances = ids.sorted()
        Task {
            await host.agentLibrary.save(host, .skillPut, .with {
                $0.id = next.id
                $0.skill = next
            })
        }
    }

    func toggleServer(_ server: VPMcpServer) {
        var next = server
        var ids = Set(next.excludedInstances)
        if !ids.insert(provider.id).inserted { ids.remove(provider.id) }
        next.excludedInstances = ids.sorted()
        Task {
            await host.agentLibrary.save(host, .mcpPut, .with {
                $0.id = next.id
                $0.server = next
            })
        }
    }
}
