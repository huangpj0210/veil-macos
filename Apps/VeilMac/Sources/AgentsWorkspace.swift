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

struct AgentsEngineList: View {
    let allGroups: [AgentEngineGroup]
    let filteredGroups: [AgentEngineGroup]
    @Binding var filter: AgentEngineFilter
    @Binding var selectedDriver: String?

    private var engineGroups: [AgentEngineGroup] { filteredGroups.filter { !$0.isSynthetic } }
    private var exampleGroups: [AgentEngineGroup] { filteredGroups.filter(\.isSynthetic) }
    private var attentionCount: Int { allGroups.filter(\.needsAttention).count }
    private var updatableCount: Int { allGroups.filter(\.hasUpdate).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filterBar
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if !engineGroups.isEmpty {
                        sectionHeader("agents.section.engines")
                        ForEach(engineGroups) { group in
                            engineRow(group)
                        }
                    } else if exampleGroups.isEmpty {
                        Text("agents.filter.empty")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 28)
                    }
                    if !exampleGroups.isEmpty {
                        Divider().padding(.vertical, 8)
                        sectionHeader("agents.section.examples")
                        ForEach(exampleGroups) { group in
                            engineRow(group)
                        }
                    }
                }
                .padding(10)
            }
            Divider()
            complianceFooter
        }
        .frame(width: 268)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(VeilTheme.separator)
                .frame(width: 1)
                .allowsHitTesting(false)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 4) {
            filterPill(.all, label: "agents.filter.all", count: allGroups.filter { !$0.isSynthetic }.count)
            filterPill(.attention, label: "agents.filter.attention", count: attentionCount)
            filterPill(.updatable, label: "agents.filter.updatable", count: updatableCount)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    private func filterPill(_ value: AgentEngineFilter, label: LocalizedStringKey, count: Int) -> some View {
        let active = filter == value
        return Button {
            filter = value
        } label: {
            HStack(spacing: 4) {
                Text(label)
                if count > 0 || value == .all {
                    Text(verbatim: "\(count)")
                        .monospacedDigit()
                        .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.tertiaryText)
                }
            }
            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(active ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(VeilTheme.tertiaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    private func engineRow(_ group: AgentEngineGroup) -> some View {
        let selected = selectedDriver == group.driver
        let primary = group.primary
        return Button {
            selectedDriver = group.driver
        } label: {
            HStack(spacing: 10) {
                AgentTile(group.driver, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: VeilLabels.driver(group.driver))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if !group.isSynthetic && group.isInstalled {
                            Text(verbatim: "\(group.accounts.count)")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                        if group.needsAttention {
                            Circle().fill(VeilTheme.warning).frame(width: 6, height: 6)
                        }
                    }
                    HStack(spacing: 5) {
                        Circle().fill(statusTint(group)).frame(width: 6, height: 6)
                        Text(verbatim: subline(group, primary: primary))
                            .font(.system(size: 11.5))
                            .foregroundStyle(sublineColor(group))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.accent.opacity(0.65), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("agents.engine.\(group.driver)")
    }

    private func subline(_ group: AgentEngineGroup, primary: VPProviderInstance) -> String {
        if group.isSynthetic { return VeilLabels.provider(primary.state) }
        if primary.state == .unsupported {
            return primary.executablePath.isEmpty
                ? String(localized: "agents.state.unsupported.missing")
                : String(localized: "agents.state.unsupported.installed")
        }
        if primary.state == .notInstalled { return VeilLabels.provider(.notInstalled) }
        if !primary.availableVersion.isEmpty {
            return String(localized: "agents.version_arrow \(primary.updateFromVersion) \(primary.availableVersion)")
        }
        if group.unloggedInCount > 0 {
            if group.accounts.count == 1 { return VeilLabels.providerState(primary) }
            return String(localized: "agents.engine.unlogged \(group.unloggedInCount)")
        }
        if !primary.updateFromVersion.isEmpty {
            return String(localized: "agents.version \(primary.updateFromVersion)")
        }
        return VeilLabels.provider(primary.state)
    }

    private func statusTint(_ group: AgentEngineGroup) -> Color {
        if group.isUnsupported { return VeilTheme.tertiaryText }
        if group.primary.state == .error { return VeilTheme.danger }
        if group.needsAttention || group.primary.state == .cannotAutoUpdate { return VeilTheme.warning }
        if group.primary.state == .checking || group.primary.state == .installing || group.primary.state == .loggingIn {
            return VeilTheme.secondaryText
        }
        return VeilTheme.added
    }

    private func sublineColor(_ group: AgentEngineGroup) -> Color {
        if group.primary.state == .updateAvailable { return VeilTheme.accent }
        if group.needsAttention { return VeilTheme.warning }
        return VeilTheme.secondaryText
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

    private var primaryEnvironment: VPAgentEnvironment? {
        host.agentLibrary.catalog.environments.first { $0.instanceID == group.primary.id }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                AgentEngineHeaderCard(
                    group: group,
                    environment: primaryEnvironment,
                    setup: host.setupStore(for: group.primary.id),
                    onRefresh: { onRefreshInstance(group.primary.id) },
                    onDiagnostics: { showDiagnostics = true },
                    onPrimarySetup: {
                        if group.primary.state == .notLoggedIn && !group.primary.availableVersion.isEmpty {
                            onUpdate(group.primary)
                        } else { onOpenSetupPlan(group.primary) }
                    },
                    onShowOutput: { showSetupOutputFor = SetupOutputTarget(provider: group.primary) }
                )

                AgentAccountsSection(
                    group: group,
                    selectedAccountID: selectedAccount?.id,
                    onSelect: { selectedAccountID = $0.id },
                    onAddAccount: { onAddAccount(group.driver) },
                    onPrimarySetup: onOpenSetupPlan
                )

                if let selectedAccount, group.primary.state != .notInstalled, group.primary.state != .unsupported {
                    AgentAccountInspector(
                        provider: selectedAccount,
                        activeTab: $activeTab,
                        onAddAccount: { onAddAccount(group.driver) },
                        onRefresh: { onRefreshInstance(selectedAccount.id) },
                        onOpenSetupPlan: { onOpenSetupPlan(selectedAccount) },
                        onShowOutput: { showSetupOutputFor = SetupOutputTarget(provider: selectedAccount) }
                    )
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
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
