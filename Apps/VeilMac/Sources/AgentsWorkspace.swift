import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Tabs inside the selected account's inspector on the Agents page.
enum AgentInspectorTab: String, CaseIterable, Identifiable {
    case config
    case models
    case isolation
    case skills
    case mcp

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .config: "agents.tab.config"
        case .models: "agents.tab.models"
        case .isolation: "agents.tab.isolation"
        case .skills: "library.skills"
        case .mcp: "library.mcp"
        }
    }
}

// MARK: - Left Master List (Engines)

extension HostStore {
    func engineSetup(_ group: AgentEngineGroup) -> SetupStore {
        let stores = group.accounts.map { setupStore(for: $0.id) }
        return stores.first { $0.loginProgress?.active == true }
            ?? stores.first { $0.isRunning && $0.setupStage != nil }
            ?? stores.first { $0.isRunning && $0.instanceID == group.primary.id }
            ?? stores.filter { $0.setupStage != nil }.max { ($0.flow?.startedAtMs ?? 0) < ($1.flow?.startedAtMs ?? 0) }
            ?? setupStore(for: group.primary.id)
    }
}

struct AgentsEngineList: View {
    @Environment(HostStore.self) private var host
    let allGroups: [AgentEngineGroup]
    let filteredGroups: [AgentEngineGroup]
    @Binding var filter: AgentEngineFilter
    @Binding var selectedDriver: String?

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var listFocused: Bool
    @State private var hoveredDriver: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filterBar
            Divider()
            if filteredGroups.isEmpty {
                VStack(spacing: 10) {
                    Text("agents.filter.empty")
                        .foregroundStyle(VeilTheme.secondaryText)
                    Button("agents.filter.all") { filter = .all }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                engineList
            }
            Divider()
            complianceFooter
        }
        .frame(width: 268)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle().fill(VeilTheme.separator).frame(width: 1).allowsHitTesting(false)
        }
    }

    private var engineList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    section("agents.section.engines", groups: filteredGroups.filter { !$0.isSynthetic })
                    section("agents.section.examples", groups: filteredGroups.filter(\.isSynthetic))
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { moveSelection(-1) }
            .onKeyPress(.downArrow) { moveSelection(1) }
            .onChange(of: selectedDriver, initial: true) {
                if let selectedDriver { proxy.scrollTo(selectedDriver) }
            }
        }
    }

    private func moveSelection(_ offset: Int) -> KeyPress.Result {
        guard let index = filteredGroups.firstIndex(where: { $0.driver == selectedDriver }) else { return .ignored }
        let next = index + offset
        if filteredGroups.indices.contains(next) {
            selectedDriver = filteredGroups[next].driver
        }
        return .handled
    }

    private var filterBar: some View {
        HStack(spacing: 2) {
            filterTab(.all, label: "agents.filter.all", count: allGroups.filter { !$0.isSynthetic }.count)
            filterTab(.attention, label: "agents.filter.attention", count: allGroups.filter(\.inAttentionFilter).count)
            filterTab(.updatable, label: "agents.filter.updatable", count: allGroups.filter(\.hasUpdate).count)
        }
        .padding(3)
        .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 9))
        .padding(10)
    }

    private func filterTab(_ value: AgentEngineFilter, label: LocalizedStringKey, count: Int) -> some View {
        let active = filter == value
        let fill = colorScheme == .dark ? Color.white.opacity(0.19) : VeilTheme.surfaceRaised
        return Button {
            filter = value
        } label: {
            HStack(spacing: 4) {
                Text(label)
                Text(verbatim: String(count)).monospacedDigit()
            }
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.composerSecondaryText)
            .frame(maxWidth: .infinity, minHeight: 24)
            .background(active ? fill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, groups: [AgentEngineGroup]) -> some View {
        if !groups.isEmpty {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 9)
                .padding(.top, 14)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            ForEach(groups) { group in
                engineRow(group).id(group.driver)
            }
        }
    }

    private func engineRow(_ group: AgentEngineGroup) -> some View {
        let selected = selectedDriver == group.driver
        let setup = host.engineSetup(group)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            selectedDriver = group.driver
            listFocused = true
        } label: {
            HStack(spacing: 10) {
                AgentLogo(group.driver, size: 22)
                    .environment(\.colorScheme, .light)
                    .frame(width: 30, height: 30)
                    .background(colorScheme == .dark ? Color.white.opacity(0.92) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: VeilLabels.driver(group.driver))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 0)
                        if !group.isSynthetic && group.accounts.count > 1 {
                            HStack(spacing: 4) {
                                Image(systemName: "person.2")
                                Text(verbatim: String(group.accounts.count))
                            }
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VeilTheme.secondaryText)
                                .accessibilityLabel(Text("agents.summary.accounts \(group.accounts.count)"))
                        }
                    }
                    if let login = setup.loginProgress, login.active {
                        Text(login.title).font(.callout).foregroundStyle(VeilTheme.link)
                    } else if let stage = setup.setupStage, setup.isRunning || (stage == .failed && filter != .updatable) {
                        SetupStatusLabel(setup: setup, stage: stage)
                    } else {
                        status(group)
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(selected ? VeilTheme.accent.opacity(0.14) :
                hoveredDriver == group.driver ? VeilTheme.rowHover : Color.clear, in: shape)
            .overlay {
                if selected && listFocused { shape.strokeBorder(VeilTheme.link.opacity(0.65)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { inside in
            if inside { hoveredDriver = group.driver }
            else if hoveredDriver == group.driver { hoveredDriver = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("agents.engine.\(group.driver)")
    }

    private func status(_ group: AgentEngineGroup) -> some View {
        let summary = statusSummary(group)
        return HStack(spacing: 5) {
            Image(systemName: summary.icon)
                .foregroundStyle(summary.color)
                .frame(width: 12)
                .accessibilityHidden(true)
            Text(verbatim: summary.text)
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .help(summary.text)
        }
        .font(.system(size: 11.5))
    }

    private func statusSummary(_ group: AgentEngineGroup) -> (text: String, icon: String, color: Color) {
        let primary = group.primary
        if group.isUnsupported {
            let text = group.isInstalled ? String(localized: "agents.state.unsupported.installed")
                : String(localized: "agents.state.unsupported.missing")
            return (text, "minus.circle", VeilTheme.secondaryText)
        }
        if filter != .updatable && group.needsAttention {
            if group.accounts.contains(where: { $0.state == .error }) {
                return (VeilLabels.provider(.error), "exclamationmark.circle.fill", VeilTheme.danger)
            }
            if let problem = group.accounts.first(where: { [.notInstalled, .versionTooLow].contains($0.state) }) {
                return (VeilLabels.providerState(problem), "exclamationmark.circle", VeilTheme.warning)
            }
            if group.unloggedInCount > 0 {
                let text = group.accounts.count == 1 ? VeilLabels.providerState(primary)
                    : String(localized: "agents.engine.unlogged \(group.unloggedInCount)")
                return (text, "person.crop.circle", VeilTheme.warning)
            }
            return (VeilLabels.provider(.error), "exclamationmark.circle.fill", VeilTheme.danger)
        }
        if group.hasUpdate {
            let text = !primary.checkedUpdateVersion.isEmpty && !primary.updateFromVersion.isEmpty
                ? String(localized: "agents.version_arrow \(primary.updateFromVersion) \(primary.checkedUpdateVersion)")
                : VeilLabels.provider(primary.state == .cannotAutoUpdate ? .cannotAutoUpdate : .updateAvailable)
            return (text, "arrow.up.circle.fill", VeilTheme.link)
        }
        if primary.state == .ready {
            let text = primary.updateFromVersion.isEmpty || group.isSynthetic ? VeilLabels.provider(.ready)
                : String(localized: "agents.version \(primary.updateFromVersion)")
            return (text, "checkmark.circle.fill", VeilTheme.added)
        }
        return (VeilLabels.providerState(primary), "clock", VeilTheme.secondaryText)
    }

    private var complianceFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("agents.compliance.title", systemImage: "lock.shield")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text("agents.compliance.body")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Right Detail Workspace

struct AgentEngineWorkspace: View {
    @Environment(HostStore.self) private var host
    let group: AgentEngineGroup
    @Binding var selectedAccountID: String?
    @Binding var activeTab: AgentInspectorTab
    let onAddAccount: (String) -> Void
    let onUpdate: (VPProviderInstance) -> Void
    let onRefreshInstance: (String) -> Void
    let onOpenSetupPlan: (VPProviderInstance) -> Void

    @State private var showDiagnostics = false
    @State private var showSetupOutputFor: SetupOutputTarget?

    private var selectedAccount: VPProviderInstance? {
        if let selectedAccountID, let found = group.accounts.first(where: { $0.id == selectedAccountID }) {
            return found
        }
        return group.primary
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                let engineSetup = host.engineSetup(group)
                AgentEngineHeaderCard(
                    group: group,
                    setup: engineSetup,
                    onRefresh: { onRefreshInstance(group.primary.id) },
                    onDiagnostics: { showDiagnostics = true },
                    onPrimarySetup: {
                        if group.primary.state == .notLoggedIn && !group.primary.availableVersion.isEmpty {
                            onUpdate(group.primary)
                        } else { onOpenSetupPlan(group.primary) }
                    },
                    onShowOutput: { showSetupOutputFor = SetupOutputTarget(provider: host.shell.providers[engineSetup.instanceID] ?? group.primary) }
                )

                if group.primary.state != .installing { Divider() }
                let needsInstallation = group.primary.state == .notInstalled || group.primary.state == .unsupported
                let showAccounts = !needsInstallation && group.primary.state != .installing
                if needsInstallation || (showAccounts && group.accounts.count > 1) {
                    AgentAccountsSection(
                        group: group,
                        selectedAccountID: selectedAccount?.id,
                        onSelect: { selectedAccountID = $0.id },
                        onAddAccount: { onAddAccount(group.driver) }
                    )
                }

                if let selectedAccount, showAccounts {
                    AgentAccountInspector(
                        provider: selectedAccount,
                        singleAccount: group.accounts.count == 1,
                        activeTab: $activeTab,
                        onAddAccount: { onAddAccount(group.driver) },
                        onRefresh: { onRefreshInstance(selectedAccount.id) },
                        onOpenSetupPlan: { onOpenSetupPlan(selectedAccount) },
                        onShowOutput: { showSetupOutputFor = SetupOutputTarget(provider: selectedAccount) }
                    )
                    .id(selectedAccount.id)
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .id(group.driver)
        .onChange(of: selectedAccount?.id, initial: true) {
            if selectedAccount?.state == .notLoggedIn { activeTab = .config }
        }
        .background(VeilTheme.background)
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsSheet(instanceID: group.primary.id, driver: group.driver)
                .environment(host)
        }
        .sheet(item: $showSetupOutputFor) { target in
            SetupOutputSheet(provider: host.shell.providers[target.provider.id] ?? target.provider,
                             setup: host.setupStore(for: target.provider.id))
                .environment(host)
        }
    }
}

private struct SetupOutputTarget: Identifiable {
    let provider: VPProviderInstance
    var id: String { provider.id }
}

/// Simple horizontal wrapping layout for capability & option chips.
struct FlowWrap: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : x, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
