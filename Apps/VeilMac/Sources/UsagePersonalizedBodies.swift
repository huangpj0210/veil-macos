import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Light/dark-adaptive accent colors mapped from host-published `VPAccountInfo.UsageAccent`.
enum UsageAccentPalette {
    static func color(for accent: VPAccountInfo.UsageAccent) -> Color {
        switch accent {
        case .indigo: dynamic(light: 0x4F46E5, dark: 0x818CF8)
        case .emerald: dynamic(light: 0x0E9F6E, dark: 0x34D399)
        case .violet: dynamic(light: 0x7C3AED, dark: 0xA78BFA)
        case .amber: dynamic(light: 0xD97706, dark: 0xFBBF24)
        case .cobalt: dynamic(light: 0x2563EB, dark: 0x60A5FA)
        case .cyan: dynamic(light: 0x0284C7, dark: 0x38BDF8)
        case .terracotta: dynamic(light: 0xC2593F, dark: 0xE58A70)
        default: VeilTheme.accent
        }
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light)
        })
    }

    private static func rgb(_ value: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// Compact pill showing resolved account identity (`Email > Username > ID`) and optional workspace.
struct UsageAccountIdentityRow: View {
    let account: VPAccountInfo

    var body: some View {
        let hasName = !account.accountName.isEmpty
        let hasWorkspace = !account.workspaceName.isEmpty && account.workspaceName != account.accountName
        if hasName || hasWorkspace {
            HStack(spacing: 6) {
                if hasName {
                    HStack(spacing: 4) {
                        Image(systemName: iconName(for: account.accountNameKind))
                            .font(.system(size: 10.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                        let kindLabel = VeilLabels.accountNameKind(account.accountNameKind)
                        if !kindLabel.isEmpty {
                            Text(verbatim: "\(kindLabel):")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                        Text(verbatim: account.accountName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(VeilTheme.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.separator))
                }
                if hasWorkspace {
                    Text("usage.workspace \(account.workspaceName)")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                }
            }
        }
    }

    private func iconName(for kind: VPAccountInfo.AccountNameKind) -> String {
        switch kind {
        case .email: "envelope"
        case .username: "person"
        case .id: "number"
        default: "person.crop.circle"
        }
    }
}

/// Prominent voucher strip for free rate-limit reset credits (e.g. Codex `rateLimitResetCredits`).
struct UsageResetCreditsStrip: View {
    let resetCredits: VPResetCredits
    let accent: Color

    @State private var expanded = false

    var body: some View {
        let count = Int(resetCredits.availableCount)
        if count > 0 {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.trianglehead.2.counterclockwise.rotate.90")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 24, height: 24)
                        .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    VStack(alignment: .leading, spacing: 1) {
                        Text("usage.reset_credits.available \(count)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.primaryText)
                        Text("usage.reset_credits.subtitle")
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if !resetCredits.items.isEmpty {
                        Button {
                            expanded.toggle()
                        } label: {
                            Text(expanded ? "usage.reset_credits.hide" : "usage.reset_credits.show")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(VeilTheme.surface, in: Capsule())
                                .overlay(Capsule().strokeBorder(accent.opacity(0.35)))
                        }
                        .buttonStyle(.plain)
                    }
                }

                if expanded && !resetCredits.items.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(resetCredits.items.enumerated()), id: \.offset) { idx, item in
                            HStack(spacing: 8) {
                                Text(verbatim: "#\(idx + 1) \(item.title)")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                if item.expiresAtMs > 0 {
                                    let date = Date(timeIntervalSince1970: Double(item.expiresAtMs) / 1000)
                                    Text("usage.reset_credits.expires \(date.formatted(.dateTime.year().month().day()))")
                                        .font(.system(size: 11))
                                        .monospacedDigit()
                                        .foregroundStyle(VeilTheme.secondaryText)
                                }
                            }
                        }
                    }
                }
            }
            .padding(10)
            .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(accent.opacity(0.28)))
        }
    }
}

/// Switches card body visualization solely by host-declared `VPAccountInfo.UsageLayout` (PRV-07).
struct UsagePersonalizedBody: View {
    let account: VPAccountInfo
    let now: Date
    let accent: Color
    let isExpanded: Bool
    let connected: Bool
    let isLoading: Bool
    let onToggleExpand: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if UsageMetrics.hasPastReset(account, now: now) {
                pastResetBanner
            }

            switch account.layout {
            case .poolMatrix:
                poolMatrixBody
            case .cadenceArcs:
                cadenceArcsBody
            case .creditVault:
                creditVaultBody
            case .burnPace:
                burnPaceBody
            case .tieredRail:
                tieredRailBody
            case .horizonTracks:
                horizonTracksBody
            case .structuredStack:
                structuredStackBody
            default:
                genericWindowsBody
            }
        }
    }

    private var pastResetBanner: some View {
        HStack(spacing: 8) {
            Text("usage.card.past_reset")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.warning)
            Spacer(minLength: 4)
            Button("usage.action.refresh_now", action: onRefresh)
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.link)
                .disabled(!connected || isLoading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(VeilTheme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    // MARK: - Pool Matrix (Multi-Pool Models)

    private var poolMatrixBody: some View {
        let pools = UsageMetrics.groupedPools(account.usage)
        return VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8, alignment: .top)], spacing: 8) {
                ForEach(Array(pools.enumerated()), id: \.offset) { _, pool in
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: pool.scope.isEmpty ? VeilLabels.usagePeriod(VPUsageWindow()) : pool.scope)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)
                            if let subtitle = pool.subtitle, !subtitle.isEmpty {
                                Text(verbatim: subtitle)
                                    .font(.system(size: 11))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .lineLimit(1)
                            }
                        }

                        ForEach(Array(pool.windows.enumerated()), id: \.offset) { _, window in
                            compactPodWindow(window)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
                }
            }
        }
    }

    private func compactPodWindow(_ window: VPUsageWindow) -> some View {
        let remaining = UsageMetrics.remainingPercent(window)
        let used = UsageMetrics.usedPercent(window)
        let tint = windowTint(remaining: remaining, defaultTint: accent)
        let title = shortWindowTitle(window)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer(minLength: 4)
                Text(verbatim: UsageMetrics.formatPercent(remaining))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(remaining <= 15 ? tint : VeilTheme.primaryText)
            }
            capsuleBar(remaining: remaining, tint: tint, height: 5)
            HStack(spacing: 4) {
                Text("usage.used \(UsageMetrics.formatPercent(used))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .monospacedDigit()
                Spacer(minLength: 4)
                if window.resetsAtMs > 0 {
                    let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                    Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(date <= now ? VeilTheme.warning : VeilTheme.secondaryText)
                } else if used == 0 {
                    Text("usage.pool.idle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
            }
        }
    }

    // MARK: - Cadence Arcs + Reset Credits

    private var cadenceArcsBody: some View {
        let primary = Array(account.usage.prefix(2))
        let extra = Array(account.usage.dropFirst(2))
        return VStack(alignment: .leading, spacing: 10) {
            if !primary.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 8)], spacing: 8) {
                    ForEach(Array(primary.enumerated()), id: \.offset) { _, window in
                        arcGaugePod(window)
                    }
                }
            }

            if account.hasResetCredits && account.resetCredits.availableCount > 0 {
                UsageResetCreditsStrip(resetCredits: account.resetCredits, accent: accent)
            }

            if !extra.isEmpty {
                ForEach(Array(extra.enumerated()), id: \.offset) { _, window in
                    UsageWindowRow(window: window, now: now)
                }
            }

            if account.hasCredits {
                HStack(spacing: 6) {
                    Text("usage.extra_credits \(VeilLabels.creditBalance(account.credits))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(.horizontal, 2)
            }
        }
    }

    private func arcGaugePod(_ window: VPUsageWindow) -> some View {
        let remaining = UsageMetrics.remainingPercent(window)
        let used = UsageMetrics.usedPercent(window)
        let tint = windowTint(remaining: remaining, defaultTint: accent)

        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(VeilTheme.rowSelected, lineWidth: 5)
                Circle()
                    .trim(from: 0, to: CGFloat(min(1, max(0, remaining / 100))))
                    .stroke(tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(verbatim: UsageMetrics.formatPercent(remaining, maxFractionDigits: 0))
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(VeilTheme.primaryText)
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: VeilLabels.usagePeriod(window))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Text("usage.used \(UsageMetrics.formatPercent(used))")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(VeilTheme.secondaryText)
                if window.resetsAtMs > 0 {
                    let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                    Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(date <= now ? VeilTheme.warning : VeilTheme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
    }

    // MARK: - Credit Vault & Bonus Stack

    private var creditVaultBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if account.hasCredits {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("usage.vault.title")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text(verbatim: VeilLabels.creditBalance(account.credits))
                            .font(.system(size: 22, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(accent)
                    }
                    Spacer(minLength: 8)
                }
                .padding(11)
                .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
            }

            ForEach(Array(account.usage.enumerated()), id: \.offset) { _, window in
                let remaining = UsageMetrics.remainingPercent(window)
                let tint = windowTint(remaining: remaining, defaultTint: accent)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if window.isBonus {
                            Text("usage.vault.bonus")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(accent.opacity(0.12), in: Capsule())
                        }
                        Text(verbatim: VeilLabels.usagePeriod(window))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        if !window.remainingAmount.isEmpty && !window.limitAmount.isEmpty {
                            Text("usage.vault.amount_ratio \(window.remainingAmount) \(window.limitAmount)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.primaryText)
                        } else {
                            Text("usage.remaining \(UsageMetrics.formatPercent(remaining))")
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.primaryText)
                        }
                    }

                    capsuleBar(remaining: remaining, tint: window.isBonus ? tint.opacity(0.82) : tint, height: 6)

                    HStack(spacing: 8) {
                        Text("usage.remaining \(UsageMetrics.formatPercent(remaining))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.secondaryText)
                        Spacer(minLength: 4)
                        if window.resetsAtMs > 0 {
                            let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                            Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(date <= now ? VeilTheme.warning : VeilTheme.secondaryText)
                        }
                    }
                }
                .padding(9)
                .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(
                            VeilTheme.separator,
                            style: window.isBonus ? StrokeStyle(lineWidth: 1, dash: [4, 3]) : StrokeStyle(lineWidth: 1)
                        )
                )
            }
        }
    }

    // MARK: - Single-Window Burn Pace

    private var burnPaceBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let primary = account.usage.first {
                let remaining = UsageMetrics.remainingPercent(primary)
                let used = UsageMetrics.usedPercent(primary)
                let tint = windowTint(remaining: remaining, defaultTint: accent)
                let elapsed = UsageMetrics.cycleElapsedPercent(primary, now: now)

                VStack(alignment: .leading, spacing: 9) {
                    HStack(alignment: .bottom, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: VeilLabels.usagePeriod(primary))
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(verbatim: UsageMetrics.formatPercent(remaining))
                                    .font(.system(size: 24, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(remaining <= 30 ? tint : VeilTheme.primaryText)
                                Text("usage.used \(UsageMetrics.formatPercent(used))")
                                    .font(.system(size: 12))
                                    .monospacedDigit()
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                        Spacer(minLength: 6)
                        if let elapsed {
                            paceBadge(used: used, elapsed: elapsed)
                        }
                    }

                    // 20-segment telemetry bar
                    let filledSegments = Int((remaining / 100.0 * 20.0).rounded())
                    HStack(spacing: 3) {
                        ForEach(0..<20, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(index < filledSegments ? tint : VeilTheme.rowSelected)
                                .frame(height: 10)
                        }
                    }
                    .accessibilityHidden(true)

                    HStack(spacing: 8) {
                        if let elapsed {
                            Text("usage.pace.elapsed \(UsageMetrics.formatPercent(elapsed, maxFractionDigits: 0))")
                                .font(.system(size: 11.5))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        Spacer(minLength: 4)
                        if primary.resetsAtMs > 0 {
                            let date = Date(timeIntervalSince1970: Double(primary.resetsAtMs) / 1000)
                            Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                                .font(.system(size: 11.5))
                                .monospacedDigit()
                                .foregroundStyle(date <= now ? VeilTheme.warning : VeilTheme.secondaryText)
                        }
                    }
                }
                .padding(11)
                .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
            }

            ForEach(Array(account.usage.dropFirst().enumerated()), id: \.offset) { _, window in
                UsageWindowRow(window: window, now: now)
            }
        }
    }

    private func paceBadge(used: Double, elapsed: Double) -> some View {
        let delta = used - elapsed
        let titleKey: LocalizedStringKey = delta > 5
            ? "usage.pace.fast"
            : (delta < -5 ? "usage.pace.ahead" : "usage.pace.on_track")
        let tint: Color = delta > 5 ? VeilTheme.warning : (delta < -5 ? VeilTheme.added : VeilTheme.secondaryText)

        return Text(titleKey)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    // MARK: - Tiered Quota + Dedicated Tool Rail

    private var tieredRailBody: some View {
        let primary = account.usage.filter { $0.details.isEmpty && !$0.isBonus && $0.scope.isEmpty }
        let rails = account.usage.filter { !$0.details.isEmpty || !$0.scope.isEmpty || $0.isBonus }

        return VStack(alignment: .leading, spacing: 9) {
            if !primary.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 8)], spacing: 8) {
                    ForEach(Array(primary.enumerated()), id: \.offset) { _, window in
                        let remaining = UsageMetrics.remainingPercent(window)
                        let used = UsageMetrics.usedPercent(window)
                        let tint = windowTint(remaining: remaining, defaultTint: accent)
                        let resetsSoon = isResetsSoon(window)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                Text(verbatim: VeilLabels.usagePeriod(window))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(VeilTheme.primaryText)
                                Spacer(minLength: 4)
                                if resetsSoon {
                                    Text("usage.tier.soon_reset")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(VeilTheme.added)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(VeilTheme.added.opacity(0.12), in: Capsule())
                                }
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(verbatim: UsageMetrics.formatPercent(remaining))
                                    .font(.system(size: 18, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(VeilTheme.primaryText)
                                Spacer(minLength: 4)
                                Text("usage.used \(UsageMetrics.formatPercent(used))")
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                            capsuleBar(remaining: remaining, tint: tint, height: 5)
                            if window.resetsAtMs > 0 {
                                let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                                Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(date <= now ? VeilTheme.warning : VeilTheme.secondaryText)
                            }
                        }
                        .padding(10)
                        .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
                    }
                }
            }

            ForEach(Array(rails.enumerated()), id: \.offset) { _, window in
                let remaining = UsageMetrics.remainingPercent(window)
                let tint = windowTint(remaining: remaining, defaultTint: VeilTheme.added)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text(verbatim: VeilLabels.usagePeriod(window))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 6)
                        if !window.remainingAmount.isEmpty && !window.limitAmount.isEmpty {
                            Text("usage.vault.amount_ratio \(window.remainingAmount) \(window.limitAmount)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.primaryText)
                        } else {
                            Text(verbatim: UsageMetrics.formatPercent(remaining))
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.primaryText)
                        }
                    }

                    capsuleBar(remaining: remaining, tint: tint, height: 5)

                    if !window.details.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(window.details.enumerated()), id: \.offset) { _, detail in
                                Text(verbatim: "\(detail.label) \(detail.value)")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(VeilTheme.separator))
                            }
                            Spacer(minLength: 4)
                            if window.resetsAtMs > 0 {
                                let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                                Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                    }
                }
                .padding(10)
                .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
            }
        }
    }

    // MARK: - Horizon Tracks

    private var horizonTracksBody: some View {
        let allFull = !account.usage.isEmpty && account.usage.allSatisfy { UsageMetrics.usedPercent($0) == 0 }
        return VStack(alignment: .leading, spacing: 9) {
            if allFull {
                HStack(spacing: 8) {
                    Text("usage.horizon.full_headroom")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.added)
                    Spacer(minLength: 4)
                    if let nextDate = UsageMetrics.nearestResetDate(account) {
                        Text(verbatim: UsageMetrics.formatShortReset(nextDate, now: now))
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(VeilTheme.added.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            ForEach(Array(account.usage.enumerated()), id: \.offset) { _, window in
                let remaining = UsageMetrics.remainingPercent(window)
                let used = UsageMetrics.usedPercent(window)
                let tint = windowTint(remaining: remaining, defaultTint: accent)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(verbatim: VeilLabels.usagePeriod(window))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 6)
                        Text("usage.remaining \(UsageMetrics.formatPercent(remaining))")
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(remaining <= 15 ? tint : VeilTheme.primaryText)
                        Text("usage.used \(UsageMetrics.formatPercent(used))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    capsuleBar(remaining: remaining, tint: tint, height: 6)
                    if window.resetsAtMs > 0 {
                        let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                        Text(verbatim: UsageMetrics.formatShortReset(date, now: now))
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(date <= now ? VeilTheme.warning : VeilTheme.secondaryText)
                    }
                }
                .padding(9)
                .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
            }
        }
    }

    // MARK: - Structured Stack

    private var structuredStackBody: some View {
        let regular = account.usage.filter { $0.scope.isEmpty && $0.kind != .spending }
        let scoped = account.usage.filter { !$0.scope.isEmpty || $0.kind == .spending }
        return VStack(alignment: .leading, spacing: 9) {
            if !regular.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 8)], spacing: 8) {
                    ForEach(Array(regular.enumerated()), id: \.offset) { _, window in
                        compactPodWindow(window)
                            .padding(9)
                            .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.separator))
                    }
                }
            }
            if !scoped.isEmpty {
                ForEach(Array(scoped.enumerated()), id: \.offset) { _, window in
                    UsageWindowRow(window: window, now: now)
                }
            }
        }
    }

    // MARK: - Generic Fallback

    private var genericWindowsBody: some View {
        let windows = account.usage
        let visible = isExpanded ? windows : Array(windows.prefix(3))
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(visible.enumerated()), id: \.offset) { _, window in
                UsageWindowRow(window: window, now: now)
            }
            if windows.count > 3 {
                Button(action: onToggleExpand) {
                    Text(isExpanded
                         ? LocalizedStringKey("usage.card.collapse_more")
                         : LocalizedStringKey("usage.card.expand_more \(windows.count - 3)"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(VeilTheme.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Helpers

    private func windowTint(remaining: Double, defaultTint: Color) -> Color {
        remaining == 0 ? VeilTheme.danger : remaining <= 15 ? VeilTheme.warning : defaultTint
    }

    private func isResetsSoon(_ window: VPUsageWindow) -> Bool {
        guard window.resetsAtMs > 0 else { return false }
        let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
        return date > now && date <= now.addingTimeInterval(UsageMetrics.resetSoonInterval)
    }

    private func shortWindowTitle(_ window: VPUsageWindow) -> String {
        if window.windowMinutes == 300 { return VeilLabels.usagePeriod(VPUsageWindow.with { $0.windowMinutes = 300 }) }
        if window.windowMinutes == 10080 { return VeilLabels.usagePeriod(VPUsageWindow.with { $0.windowMinutes = 10080 }) }
        if window.windowMinutes == 1440 { return VeilLabels.usagePeriod(VPUsageWindow.with { $0.windowMinutes = 1440 }) }
        return VeilLabels.usagePeriod(window)
    }

    private func capsuleBar(remaining: Double, tint: Color, height: CGFloat) -> some View {
        GeometryReader { frame in
            Capsule().fill(VeilTheme.rowSelected)
                .overlay(alignment: .leading) {
                    if remaining > 0 {
                        Capsule().fill(tint).frame(width: frame.size.width * remaining / 100)
                    }
                }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
