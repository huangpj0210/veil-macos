import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ComposerQuotaButton: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    @State private var showing = false

    var body: some View {
        if let record = host.usage.record(for: provider), record.failure == nil,
           let account = record.response?.account, !account.usage.isEmpty || account.hasCredits {
            let window = account.usage.min { UsageMetrics.remainingPercent($0) < UsageMetrics.remainingPercent($1) }
            let remaining = window.map(UsageMetrics.remainingPercent)
            let label = summary(account, remaining: remaining)
            Button { showing.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "creditcard").font(.system(size: 13))
                    ViewThatFits(in: .horizontal) {
                        if let window, remaining != 0 {
                            HStack(spacing: 4) {
                                Text(verbatim: VeilLabels.usagePeriod(window))
                                label
                            }.fixedSize()
                        }
                        label.fixedSize()
                        if let remaining {
                            Text(verbatim: percent(remaining)).fixedSize()
                        }
                    }
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .lineLimit(1)
                }
                .foregroundStyle(tint(account, remaining: remaining))
                .padding(.horizontal, 7)
                .frame(height: 28)
                .background(showing ? VeilTheme.rowSelected : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())
            .accessibilityIdentifier("composer.quota")
            .accessibilityLabel(Text("composer.quota.title"))
            .accessibilityValue(label)
            .help(Text("composer.quota.title"))
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("composer.quota.title").font(.headline)
                        Spacer()
                        if let date = record.fetchedAt {
                            Text("composer.context.updated \(date.formatted(date: .omitted, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let card = CompactUsageAccountCard(provider: provider, account: account, showDefault: false, now: context.date)
                        ViewThatFits(in: .vertical) {
                            card.fixedSize(horizontal: false, vertical: true)
                            ScrollView { card }
                        }
                        .frame(maxHeight: 360)
                    }
                }
                .padding(14)
                .frame(width: 336)
            }
        }
    }

    private func percent(_ remaining: Double) -> String {
        if remaining > 0 && remaining < 1 {
            return String(localized: "composer.context.less_than \(UsageMetrics.formatPercent(1))")
        }
        return UsageMetrics.formatPercent(remaining, maxFractionDigits: 1)
    }

    private func summary(_ account: VPAccountInfo, remaining: Double?) -> Text {
        guard let remaining else { return Text(verbatim: VeilLabels.creditBalance(account.credits)) }
        return remaining == 0 ? Text("usage.status.exhausted") : Text("usage.remaining \(percent(remaining))")
    }

    private func tint(_ account: VPAccountInfo, remaining: Double?) -> Color {
        guard let remaining else {
            return UsageMetrics.isZeroBalance(account.credits) ? VeilTheme.danger : VeilTheme.added
        }
        return remaining == 0 ? VeilTheme.danger : remaining <= 10 ? VeilTheme.warning : VeilTheme.added
    }
}
