import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Collapsible engine group header showing multi-account headroom and batch refresh.
struct UsageGroupHeader: View {
    let driver: String
    let providers: [VPProviderInstance]
    let totalCount: Int
    let records: [String: UsageRecord]
    let now: Date
    let isCollapsed: Bool
    let connected: Bool
    let onToggleCollapse: () -> Void
    let onRefreshGroup: () -> Void

    private var groupRecords: [UsageRecord?] {
        providers.map { records[$0.id] }
    }

    private var isGroupLoading: Bool {
        groupRecords.contains { $0?.loading == true }
    }

    private var bestHeadroom: Double? {
        guard providers.count > 1 else { return nil }
        return UsageMetrics.maxRemainingHeadroom(records: groupRecords)
    }

    private var lowCount: Int {
        groupRecords.filter {
            let sev = UsageMetrics.severity(for: $0, now: now)
            return sev == .warning || sev == .exhausted
        }.count
    }

    private var errorCount: Int {
        groupRecords.filter { UsageMetrics.severity(for: $0, now: now) == .error }.count
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggleCollapse) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 14)

                    AgentLogo(driver, size: 18).frame(width: 20, height: 20)

                    Text(verbatim: VeilLabels.driver(driver))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .accessibilityAddTraits(.isHeader)

                    Text("usage.group.accounts \(totalCount)")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(VeilTheme.surface, in: Capsule())

                    if let bestHeadroom {
                        summaryBadge(
                            String(localized: "usage.group.best_headroom \(UsageMetrics.formatPercent(bestHeadroom, maxFractionDigits: 1))"),
                            tint: VeilTheme.added
                        )
                    }
                    if lowCount > 0 {
                        summaryBadge(String(localized: "usage.group.low_count \(lowCount)"), tint: VeilTheme.warning)
                    }
                    if errorCount > 0 {
                        summaryBadge(String(localized: "usage.group.error_count \(errorCount)"), tint: VeilTheme.danger)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            Button(action: onRefreshGroup) {
                HStack(spacing: 5) {
                    if isGroupLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text("usage.group.refresh")
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(!connected || isGroupLoading)
        }
        .padding(.vertical, 4)
    }

    private func summaryBadge(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

/// Card representation of one provider account's usage windows and balance.
struct UsageAccountCard: View {
    let provider: VPProviderInstance
    let record: UsageRecord?
    let siblingCount: Int
    let showDriver: Bool
    let now: Date
    let isExpanded: Bool
    let connected: Bool
    let onToggleExpand: () -> Void
    let onRefresh: () -> Void
    let onSetDefault: () -> Void
    let onManageAgents: () -> Void

    private var account: VPAccountInfo? { record?.response?.account }
    private var severity: UsageSeverity { UsageMetrics.severity(for: record, now: now) }
    private var isLoading: Bool { record?.loading == true }
    private var name: String { VeilLabels.instance(provider) }
    private var accentColor: Color { UsageAccentPalette.color(for: account?.accent ?? .unspecified) }

    private var subtitle: String {
        let driverName = VeilLabels.driver(provider.driver)
        let planLabel = account.map(VeilLabels.account) ?? ""
        let needsDriver = showDriver || (siblingCount > 1 && !provider.displayName.isEmpty && !provider.displayName.localizedStandardContains(driverName))
        let parts = [needsDriver ? driverName : nil, planLabel.isEmpty ? nil : planLabel].compactMap { $0 }
        return parts.isEmpty ? String(localized: "usage.card.standard_instance") : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(accentColor)
                .frame(height: 2.5)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 12) {
                header
                if let account, account.layout == .unspecified, account.hasCredits {
                    balanceStrip
                }
                contentArea
                if let record, connected { UsageForecastView(record: record, now: now) }
                Spacer(minLength: 0)
                Divider()
                footer
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
                .strokeBorder(VeilTheme.border)
        )
        .clipShape(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            if showDriver {
                AgentLogo(provider.driver, size: 22)
                    .frame(width: 28, height: 28)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.separator))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    if siblingCount > 1 && provider.isDefault {
                        Text("agents.detail.default")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                    }
                }
                Text(verbatim: subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                if let account {
                    UsageAccountIdentityRow(account: account)
                }
            }
            Spacer(minLength: 6)
            HStack(spacing: 4) {
                UsageStatusBadge(severity: severity)
                UsageAccountOverflowMenu(
                    provider: provider,
                    siblingCount: siblingCount,
                    connected: connected,
                    onRefresh: onRefresh,
                    onSetDefault: onSetDefault,
                    onManageAgents: onManageAgents
                )
            }
        }
    }

    private var balanceStrip: some View {
        HStack {
            Text("usage.balance")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
            Spacer(minLength: 8)
            UsageBalanceView(account: account)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.separator))
    }

    @ViewBuilder
    private var contentArea: some View {
        if record == nil || (isLoading && account == nil && record?.failure == nil) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("usage.loading")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .padding(.vertical, 8)
        } else if let failure = record?.failure {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(verbatim: failure.localizedMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(VeilTheme.danger)
                }
                Button("usage.action.retry", action: onRefresh)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(!connected || isLoading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.danger.opacity(0.30)))
        } else if let account {
            if account.usage.isEmpty && !account.hasCredits {
                Text("usage.unavailable")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.vertical, 4)
            } else if account.usage.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if account.layout == .creditVault {
                        UsagePersonalizedBody(
                            account: account,
                            now: now,
                            accent: accentColor,
                            isExpanded: isExpanded,
                            connected: connected,
                            isLoading: isLoading,
                            onToggleExpand: onToggleExpand,
                            onRefresh: onRefresh
                        )
                    } else {
                        Text("agents.account.no_quota_windows")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .padding(.vertical, 4)
                    }
                }
            } else {
                UsagePersonalizedBody(
                    account: account,
                    now: now,
                    accent: accentColor,
                    isExpanded: isExpanded,
                    connected: connected,
                    isLoading: isLoading,
                    onToggleExpand: onToggleExpand,
                    onRefresh: onRefresh
                )
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let checkedMs = record?.response?.checkedAtMs, checkedMs > 0 {
                let date = Date(timeIntervalSince1970: Double(checkedMs) / 1000)
                Text("usage.updated \(date.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(VeilTheme.secondaryText)
            } else if isLoading {
                Text("usage.loading")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 6)
            if isLoading {
                ProgressView().controlSize(.small).frame(width: 28, height: 26)
                    .accessibilityLabel(Text("usage.loading"))
            } else {
                ChromeButton("arrow.clockwise", help: "usage.refresh \(name)", action: onRefresh)
                    .disabled(!connected)
                    .accessibilityIdentifier("usage.refresh.\(provider.id)")
            }
        }
    }
}

/// High-density expandable list row for scanning 10+ multi-account instances.
struct UsageAccountListRow: View {
    let provider: VPProviderInstance
    let record: UsageRecord?
    let siblingCount: Int
    let showDriver: Bool
    let now: Date
    let isExpanded: Bool
    let connected: Bool
    let onToggleExpand: () -> Void
    let onRefresh: () -> Void
    let onSetDefault: () -> Void
    let onManageAgents: () -> Void

    @State private var hovering = false

    private var account: VPAccountInfo? { record?.response?.account }
    private var severity: UsageSeverity { UsageMetrics.severity(for: record, now: now) }
    private var isLoading: Bool { record?.loading == true }
    private var name: String { VeilLabels.instance(provider) }

    private var subtitle: String {
        let driverName = VeilLabels.driver(provider.driver)
        let planLabel = account.map(VeilLabels.account) ?? ""
        let parts = [showDriver ? driverName : nil, planLabel.isEmpty ? nil : planLabel].compactMap { $0 }
        return parts.isEmpty ? String(localized: "usage.card.standard_instance") : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            mainRow
            if isExpanded {
                Divider()
                expandedDrawer
            }
        }
    }

    private var mainRow: some View {
        HStack(spacing: 12) {
            Button(action: onToggleExpand) {
                HStack(spacing: 12) {
                    accountColumn
                    quotaOverviewColumn
                    resetColumn
                    balanceColumn
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            actionsColumn
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(hovering ? VeilTheme.rowHover : Color.clear)
        .onHover { hovering = $0 }
    }

    private var accountColumn: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 12)

            if showDriver {
                AgentLogo(provider.driver, size: 18).frame(width: 22)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    if siblingCount > 1 && provider.isDefault {
                        Text("agents.detail.default")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                    }
                }
                Text(verbatim: subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                if let account, !account.accountName.isEmpty {
                    Text(verbatim: account.accountName)
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: 205, alignment: .leading)
    }

    @ViewBuilder
    private var quotaOverviewColumn: some View {
        Group {
            if record == nil || (isLoading && account == nil && record?.failure == nil) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("usage.loading")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            } else if let failure = record?.failure {
                HStack(spacing: 8) {
                    Text(verbatim: failure.localizedMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.danger)
                        .lineLimit(1)
                    Button("usage.action.retry", action: onRefresh)
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(!connected || isLoading)
                }
            } else if let account {
                if account.usage.isEmpty {
                    Text(account.hasCredits ? "agents.account.no_quota_windows" : "usage.unavailable")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                } else {
                    HStack(spacing: 14) {
                        ForEach(Array(account.usage.prefix(2).enumerated()), id: \.offset) { _, window in
                            UsageCompactWindowChip(window: window)
                        }
                        if account.usage.count > 2 {
                            Text("usage.list.more_windows \(account.usage.count - 2)")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(VeilTheme.background, in: Capsule())
                        }
                        if account.hasResetCredits && account.resetCredits.availableCount > 0 {
                            let count = Int(account.resetCredits.availableCount)
                            let accentColor = UsageAccentPalette.color(for: account.accent)
                            Text("usage.reset_credits.count \(count)")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var resetColumn: some View {
        Group {
            if let nextDate = UsageMetrics.nearestResetDate(account) {
                let past = nextDate <= now
                Text(verbatim: UsageMetrics.formatShortReset(nextDate, now: now))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(past ? VeilTheme.warning : VeilTheme.secondaryText)
                    .lineLimit(1)
            } else {
                Text(verbatim: "—")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
        }
        .frame(width: 112, alignment: .leading)
    }

    private var balanceColumn: some View {
        UsageBalanceView(account: account)
            .frame(width: 100, alignment: .trailing)
    }

    private var actionsColumn: some View {
        HStack(spacing: 4) {
            if let checkedMs = record?.response?.checkedAtMs, checkedMs > 0 {
                let date = Date(timeIntervalSince1970: Double(checkedMs) / 1000)
                Text(verbatim: date.formatted(date: .omitted, time: .standard))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .frame(width: 60, alignment: .trailing)
            } else {
                Spacer().frame(width: 60)
            }

            if isLoading {
                ProgressView().controlSize(.mini).frame(width: 28, height: 26)
                    .accessibilityLabel(Text("usage.loading"))
            } else {
                ChromeButton("arrow.clockwise", help: "usage.refresh \(name)", action: onRefresh)
                    .disabled(!connected)
                    .accessibilityIdentifier("usage.refresh.\(provider.id)")
            }

            UsageAccountOverflowMenu(
                provider: provider,
                siblingCount: siblingCount,
                connected: connected,
                onRefresh: onRefresh,
                onSetDefault: onSetDefault,
                onManageAgents: onManageAgents
            )
        }
        .frame(width: 120, alignment: .trailing)
    }

    private var expandedDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("usage.list.detail_header")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                UsageStatusBadge(severity: severity)
                Spacer(minLength: 8)
                if let checkedMs = record?.response?.checkedAtMs, checkedMs > 0 {
                    let date = Date(timeIntervalSince1970: Double(checkedMs) / 1000)
                    Text("usage.updated \(date.formatted(date: .omitted, time: .standard))")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }

            if let failure = record?.failure {
                Text(verbatim: failure.localizedMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
            } else if let account, !account.usage.isEmpty {
                if account.layout != .unspecified {
                    UsagePersonalizedBody(
                        account: account,
                        now: now,
                        accent: UsageAccentPalette.color(for: account.accent),
                        isExpanded: true,
                        connected: connected,
                        isLoading: isLoading,
                        onToggleExpand: onToggleExpand,
                        onRefresh: onRefresh
                    )
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14, alignment: .top)], spacing: 12) {
                        ForEach(Array(account.usage.enumerated()), id: \.offset) { _, window in
                            UsageWindowRow(window: window, now: now)
                        }
                    }
                }
            } else {
                Text("usage.unavailable")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            if let record, connected { UsageForecastView(record: record, now: now) }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 12)
        .background(VeilTheme.background.opacity(0.6))
    }
}

/// Detailed quota window row with percentage breakdown, capsule bar, and reset timestamp.
struct UsageWindowRow: View {
    let window: VPUsageWindow
    let now: Date

    private var used: Double { UsageMetrics.usedPercent(window) }
    private var remaining: Double { UsageMetrics.remainingPercent(window) }
    private var tint: Color {
        remaining == 0 ? VeilTheme.danger : remaining <= 15 ? VeilTheme.warning : VeilTheme.accent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(verbatim: VeilLabels.usagePeriod(window))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 6)
                HStack(spacing: 8) {
                    Text("usage.used \(UsageMetrics.formatPercent(used))")
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text("usage.remaining \(UsageMetrics.formatPercent(remaining))")
                        .foregroundStyle(remaining <= 15 ? tint : VeilTheme.primaryText)
                        .fontWeight(.semibold)
                }
                .font(.system(size: 12))
                .monospacedDigit()
            }

            GeometryReader { frame in
                Capsule().fill(VeilTheme.rowSelected)
                    .overlay(alignment: .leading) {
                        if remaining > 0 {
                            Capsule().fill(tint).frame(width: frame.size.width * remaining / 100)
                        }
                    }
            }
            .frame(height: 6)
            .accessibilityHidden(true)

            if window.resetsAtMs > 0 {
                let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                if date > now {
                    Text("usage.resets \(date.formatted(.dateTime.month().day().hour().minute()))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .monospacedDigit()
                } else {
                    Text("usage.passed")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.warning)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Compact inline window chip used inside list view rows.
struct UsageCompactWindowChip: View {
    let window: VPUsageWindow

    private var remaining: Double { UsageMetrics.remainingPercent(window) }
    private var tint: Color {
        remaining == 0 ? VeilTheme.danger : remaining <= 15 ? VeilTheme.warning : VeilTheme.accent
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: VeilLabels.usagePeriod(window))
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
                .frame(maxWidth: 92, alignment: .leading)

            GeometryReader { frame in
                Capsule().fill(VeilTheme.rowSelected)
                    .overlay(alignment: .leading) {
                        if remaining > 0 {
                            Capsule().fill(tint).frame(width: frame.size.width * remaining / 100)
                        }
                    }
            }
            .frame(width: 52, height: 5)
            .accessibilityHidden(true)

            Text(verbatim: UsageMetrics.formatPercent(remaining, maxFractionDigits: 1))
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(remaining <= 15 ? tint : VeilTheme.primaryText)
        }
    }
}

/// Distinguishes positive balance, unlimited, explicit zero, and unreported (PRV-09).
struct UsageBalanceView: View {
    let account: VPAccountInfo?

    var body: some View {
        if let account, account.hasCredits {
            let credits = account.credits
            let label = VeilLabels.creditBalance(credits)
            if credits.unlimited {
                badge(label, tint: VeilTheme.added)
            } else if UsageMetrics.isZeroBalance(credits) {
                badge(label, tint: VeilTheme.danger)
            } else {
                Text(verbatim: label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(credits.amount.isEmpty ? VeilTheme.added : VeilTheme.primaryText)
            }
        } else {
            Text("usage.unreported")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.tertiaryText)
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

/// Status pill summarizing an account's bottleneck window or query health.
struct UsageStatusBadge: View {
    let severity: UsageSeverity

    var body: some View {
        if let spec {
            Text(spec.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(spec.tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(spec.tint.opacity(0.12), in: Capsule())
        }
    }

    private var spec: (title: LocalizedStringKey, tint: Color)? {
        switch severity {
        case .ok: ("usage.status.ok", VeilTheme.added)
        case .warning: ("usage.status.warning", VeilTheme.warning)
        case .exhausted: ("usage.status.exhausted", VeilTheme.danger)
        case .pastReset: ("usage.status.past_reset", VeilTheme.warning)
        case .error: ("usage.status.error", VeilTheme.danger)
        case .loading, .empty: nil
        }
    }
}

/// Shared overflow actions menu for card and list rows (C5: manual default only).
private struct UsageAccountOverflowMenu: View {
    let provider: VPProviderInstance
    let siblingCount: Int
    let connected: Bool
    let onRefresh: () -> Void
    let onSetDefault: () -> Void
    let onManageAgents: () -> Void

    var body: some View {
        Menu {
            if siblingCount > 1 && !provider.isDefault {
                Button("agents.account.set_default", action: onSetDefault)
                    .disabled(!connected)
            }
            Button("usage.action.refresh", action: onRefresh)
                .disabled(!connected)
            Button("usage.action.view_in_agents", action: onManageAgents)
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
        .help(Text("agents.account.actions"))
        .accessibilityLabel(Text("agents.account.actions"))
    }
}
