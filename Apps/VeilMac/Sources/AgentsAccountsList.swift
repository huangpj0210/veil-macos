import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: - Layer 2: Accounts List

struct AgentAccountsSection: View {
    @Environment(HostStore.self) private var host
    let group: AgentEngineGroup
    let selectedAccountID: String?
    let onSelect: (VPProviderInstance) -> Void
    let onAddAccount: () -> Void

    var body: some View {
        if group.primary.state == .notInstalled || group.primary.state == .unsupported {
            emptyState
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: String(localized: "agents.accounts.header \(group.accounts.count)"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text("agents.accounts.subtitle")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Spacer(minLength: 12)
                    if !group.isSynthetic {
                        Button(action: onAddAccount) {
                            HStack(spacing: 5) {
                                Image(systemName: "plus")
                                Text("agents.accounts.add")
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(host.connection != .connected)
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 12, alignment: .top)], spacing: 12) {
                    ForEach(group.accounts, id: \.id) { account in
                        AgentAccountCard(
                            provider: account,
                            setup: host.setupStore(for: account.id),
                            siblingCount: group.accounts.count,
                            isSelected: account.id == selectedAccountID,
                            onSelect: { onSelect(account) }
                        )
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Text(verbatim: group.primary.state == .unsupported
                 ? String(localized: "agents.unsupported.note \(VeilLabels.driver(group.driver))")
                 : String(localized: "agents.accounts.install_first \(VeilLabels.driver(group.driver))"))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .multilineTextAlignment(.center)
            if let needs = VeilLabels.agentNeeds(group.driver) {
                Text(verbatim: needs)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }
}

struct AgentAccountMenu: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    let setup: SetupStore
    let siblingCount: Int
    @State private var showRename = false
    @State private var confirmDelete = false

    var body: some View {
        Menu {
            Button("agents.account.rename") { showRename = true }
            if siblingCount > 1 && !provider.isDefault {
                Button("agents.account.set_default") {
                    Task { await host.setDefaultProvider(instance: provider.id) }
                }
            }
            Divider()
            Button("agents.account.delete", role: .destructive) { confirmDelete = true }
                .disabled(setup.isRunning)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 15))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(Text("agents.account.actions"))
        .disabled(host.connection != .connected)
        .sheet(isPresented: $showRename) {
            RenameAccountSheet(provider: provider).environment(host)
        }
        .alert("agents.account.delete.title", isPresented: $confirmDelete) {
            Button("agents.account.delete", role: .destructive) {
                Task { await host.deleteProvider(instance: provider.id) }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: {
            if siblingCount == 1 {
                Text("agents.account.delete.last \(VeilLabels.instance(provider))")
            } else {
                Text("agents.account.delete.message \(VeilLabels.instance(provider))")
            }
        }
    }
}

private struct AgentAccountCard: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    let setup: SetupStore
    let siblingCount: Int
    let isSelected: Bool
    let onSelect: () -> Void

    private var supportsAccounts: Bool { !provider.isSynthetic && provider.state != .unsupported }
    private var visibleModelsCount: Int { provider.models.filter { !$0.hidden }.count }
    private var usageRecord: UsageRecord? { host.usage.record(for: provider) }
    private var account: VPAccountInfo { usageRecord?.response?.account ?? provider.account }
    private var pendingUsageLabel: LocalizedStringKey {
        switch host.connection {
        case .connecting: "host.connecting"
        case .connected: "usage.loading"
        case .unreachable: "settings.host_offline.title"
        }
    }
    private var configuredModelLabel: String? {
        let modelID = provider.preferences.defaultModel
        if !modelID.isEmpty, let match = provider.models.first(where: { $0.id == modelID }) {
            return VeilLabels.model(match)
        }
        return provider.models.first(where: \.isDefault).map(VeilLabels.model)
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 10) {
                topRow.padding(.trailing, supportsAccounts ? 30 : 0)
                middleInfo
                Divider()
                footerRow
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(isSelected ? VeilTheme.accent.opacity(0.07) : VeilTheme.surface,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? VeilTheme.link.opacity(0.65) : VeilTheme.border)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onKeyPress(.return) { onSelect(); return .handled }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .topTrailing) {
            if supportsAccounts {
                AgentAccountMenu(provider: provider, setup: setup, siblingCount: siblingCount)
                    .padding(10)
            }
        }
    }

    private var topRow: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: VeilLabels.instance(provider))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    if siblingCount > 1 && provider.isDefault {
                        Text("agents.detail.default")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    statusBadge
                }
                Text(verbatim: accountSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 4) {
            Circle().fill(statusColor).frame(width: 6, height: 6)
            Text(verbatim: VeilLabels.providerState(provider))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(statusColor)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(statusColor.opacity(0.12), in: Capsule())
    }

    private var statusColor: Color {
        switch provider.state {
        case .ready, .updateAvailable, .cannotAutoUpdate:
            let windows = provider.canQueryUsage ? usageRecord?.response?.account.usage ?? [] : provider.account.usage
            return windows.contains { UsageMetrics.remainingPercent($0) <= 10 } ? VeilTheme.warning : VeilTheme.added
        case .error: return VeilTheme.danger
        case .checking, .installing, .loggingIn: return VeilTheme.secondaryText
        default: return VeilTheme.warning
        }
    }

    private var accountSubtitle: String {
        if provider.hasAccount || usageRecord?.response != nil {
            let label = VeilLabels.account(account)
            if !label.isEmpty { return label }
        }
        if provider.state == .notLoggedIn {
            return String(localized: provider.usesModelProviders ? "agents.providers.hint" : "agents.log_in_hint")
        }
        if provider.isSynthetic { return String(localized: "agents.account.replay_subtitle") }
        return VeilLabels.driver(provider.driver)
    }

    @ViewBuilder private var middleInfo: some View {
        if let login = setup.loginProgress, login.active {
            Text(login.title).font(.callout).foregroundStyle(VeilTheme.link)
        } else if setup.isRunning, let stage = setup.setupStage {
            SetupStatusLabel(setup: setup, stage: stage)
        } else if setup.isRunning, let flow = setup.flow {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                if let text = flow.phaseText {
                    Text(verbatim: text).font(.system(size: 12)).foregroundStyle(VeilTheme.primaryText).lineLimit(1)
                }
            }
        } else if let failure = usageRecord?.failure {
            Text(verbatim: failure.localizedMessage)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.warning)
        } else if usageRecord?.loading == true && usageRecord?.response == nil {
            Text(pendingUsageLabel)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
        } else if !(provider.canQueryUsage && usageRecord?.response == nil) && !account.usage.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(account.usage.prefix(2).enumerated()), id: \.offset) { _, window in
                    CompactQuotaBar(window: window)
                }
                if UsageMetrics.showsFreeModelQuotaHint(account: account) {
                    Text("agents.account.free_model_quota_hint")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if provider.canQueryUsage && usageRecord?.response == nil {
            Text(pendingUsageLabel)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
        } else if provider.state == .ready || provider.state == .updateAvailable || provider.state == .cannotAutoUpdate {
            Text(provider.capabilities.accountUsage ? "agents.account.no_quota_windows" : "agents.account.usage_not_reported")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.tertiaryText)
        }
    }

    private var footerRow: some View {
        HStack(spacing: 8) {
            if visibleModelsCount > 0 {
                Text(verbatim: String(localized: "agents.models \(visibleModelsCount)"))
                    .foregroundStyle(VeilTheme.secondaryText)
            } else {
                Text("agents.models.pending")
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            if let configuredModelLabel {
                Text(verbatim: "·")
                    .foregroundStyle(VeilTheme.tertiaryText)
                Text(verbatim: configuredModelLabel)
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .accessibilityLabel(Text("agents.account.configuring"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.accent)
            }
        }
        .font(.system(size: 11.5))
        .monospacedDigit()
    }
}

struct CompactQuotaBar: View {
    let window: VPUsageWindow

    private var used: Double { window.hasPreciseUsedPercent ? window.preciseUsedPercent : Double(window.usedPercent) }
    private var remaining: Double { max(0, 100 - used) }
    private var tint: Color { remaining <= 10 ? VeilTheme.danger : remaining <= 25 ? VeilTheme.warning : VeilTheme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: [VeilLabels.usagePeriod(window), VeilLabels.usageReset(window)].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(verbatim: String(localized: "usage.remaining \(remaining.formatted(.percent.scale(1).precision(.fractionLength(0...1))))"))
                    .foregroundStyle(remaining <= 25 ? tint : VeilTheme.primaryText)
                    .fontWeight(.medium)
            }
            .font(.system(size: 11.5))
            .monospacedDigit()
            GeometryReader { geo in
                Capsule().fill(VeilTheme.rowSelected)
                    .overlay(alignment: .leading) {
                        if remaining > 0 {
                            Capsule().fill(tint).frame(width: geo.size.width * remaining / 100)
                        }
                    }
            }
            .frame(height: 5)
        }
    }
}
