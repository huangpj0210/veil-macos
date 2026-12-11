import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MAC-02 / PRV-09. A read-only view of the same per-instance quotas as the usage page.
struct MenuBarContent: View {
    @Environment(HostStore.self) private var host

    var body: some View {
        // Keep provider ordering independent of individual refresh completions.
        MenuBarQuotaList(
            providers: host.connection == .connected ? AgentOrder.sorted(host.shell.providers.values) : [],
            usage: host.usage
        )
    }
}

private struct MenuBarQuotaHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct MenuBarQuotaList: View {
    let providers: [VPProviderInstance]
    let usage: UsageStore
    @State private var visibleHeight: CGFloat = .infinity
    @State private var measuredHeight: CGFloat = 0

    private static let cardWidth: CGFloat = 360
    private static let inset: CGFloat = 20

    var body: some View {
        let quotas = MenuBarQuota.available(providers: providers, records: usage.records)
        Group {
            if quotas.isEmpty {
                if usage.isAnyLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("usage.loading")
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                } else {
                    Text("menubar.usage.empty")
                        .foregroundStyle(.secondary)
                        .padding()
                }
            } else {
                quotaList(quotas)
            }
        }
        .frame(width: Self.cardWidth + 2 * Self.inset)
        .onChange(of: quotas.isEmpty) { _, isEmpty in
            if isEmpty { measuredHeight = 0 }
        }
        .onAppear {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            visibleHeight = screen?.visibleFrame.height ?? .infinity
        }
    }

    private func quotaList(_ quotas: [MenuBarQuota]) -> some View {
        let driverCounts = Dictionary(grouping: quotas, by: \.provider.driver).mapValues(\.count)
        let maxHeight = min(640, max(200, visibleHeight * 0.8))
        let estimatedHeight = CGFloat(quotas.count) * 140 + 24
        let panelHeight = measuredHeight > 0 ? min(measuredHeight, maxHeight) : min(estimatedHeight, maxHeight)
        return TimelineView(.periodic(from: .now, by: 60)) { context in
            ScrollView(.vertical) {
                LazyVStack(spacing: 8) {
                    ForEach(quotas) { quota in
                        MenuBarUsageAccountCard(
                            provider: quota.provider,
                            account: quota.account,
                            showDefault: quota.provider.isDefault && (driverCounts[quota.provider.driver] ?? 0) > 1,
                            now: context.date
                        )
                    }
                }
                // Anchor to the panel edge. A non-overlay macOS scroller takes
                // space from the trailing gutter without shifting the cards.
                .frame(width: Self.cardWidth)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, Self.inset)
                .padding(.vertical, 12)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: MenuBarQuotaHeightKey.self, value: proxy.size.height)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .frame(height: panelHeight)
            .onPreferenceChange(MenuBarQuotaHeightKey.self) { height in
                let clamped = ceil(height)
                if clamped > 0, abs(clamped - measuredHeight) > 0.5 {
                    measuredHeight = clamped
                }
            }
            .accessibilityLabel(Text("menubar.usage.title"))
        }
    }
}

private struct MenuBarUsageAccountCard: View {
    let provider: VPProviderInstance
    let account: VPAccountInfo
    let showDefault: Bool
    let now: Date

    private var subtitle: String {
        let driver = VeilLabels.driver(provider.driver)
        let name = VeilLabels.instance(provider)
        let identity = account.accountName
        let workspace = account.workspaceName
        return [
            name.localizedStandardContains(driver) ? "" : driver,
            VeilLabels.account(account),
            identity == name ? "" : identity,
            workspace == identity ? "" : workspace,
        ].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    AgentLogo(provider.driver, size: 16)
                    Text(verbatim: VeilLabels.instance(provider))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if showDefault {
                        Text("agents.detail.default")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Spacer(minLength: 4)
                    status
                }
                let detail = subtitle
                if !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)

            if account.hasCredits {
                HStack {
                    Text("usage.balance")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer()
                    UsageBalanceView(account: account)
                }
                .accessibilityElement(children: .combine)
            }
            ForEach(account.usage.indices, id: \.self) { index in
                MenuBarUsageWindowRow(window: account.usage[index], now: now)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border)
        }
    }

    @ViewBuilder private var status: some View {
        if account.resetCredits.availableCount > 0 {
            Text("usage.reset_credits.count \(Int(account.resetCredits.availableCount))")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(VeilTheme.primaryText)
        }
        let severity = UsageMetrics.severity(for: account, now: now)
        if severity == .warning || severity == .exhausted || severity == .pastReset {
            UsageStatusBadge(severity: severity)
        }
    }
}

private struct MenuBarUsageWindowRow: View {
    let window: VPUsageWindow
    let now: Date

    private var remaining: Double { UsageMetrics.remainingPercent(window) }
    private var tint: Color {
        remaining == 0 ? VeilTheme.danger : remaining <= 15 ? VeilTheme.warning : VeilTheme.accent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: VeilLabels.usagePeriod(window))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)

                if window.resetsAtMs > 0 {
                    let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                    Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(date <= now ? VeilTheme.warning : VeilTheme.secondaryText)
                        .fixedSize()
                }

                Spacer(minLength: 4)

                Text("usage.remaining \(UsageMetrics.formatPercent(remaining, maxFractionDigits: 1))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(remaining <= 15 ? tint : VeilTheme.primaryText)
                    .fixedSize()
            }

            GeometryReader { frame in
                Capsule().fill(VeilTheme.rowSelected)
                    .overlay(alignment: .leading) {
                        if remaining > 0 {
                            Capsule().fill(tint).frame(width: frame.size.width * remaining / 100)
                        }
                    }
            }
            .frame(height: 4.5)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}
