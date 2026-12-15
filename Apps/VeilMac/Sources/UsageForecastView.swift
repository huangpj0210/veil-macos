import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// PRV-09. Share one forecast across card and list layouts. Keep every
/// quota pool separate and surface the first limiting window by default.
struct UsageForecastView: View {
    let record: UsageRecord
    let now: Date
    @State private var expanded = false

    var body: some View {
        let values = record.forecasts(now: now).sorted { lhs, rhs in
            let left = priority(lhs), right = priority(rhs)
            return left < right
        }
        if let account = record.response?.account, let first = values.first {
            VStack(alignment: .leading, spacing: 7) {
                Divider()
                details(first, account: account)
                if values.count > 1 {
                    DisclosureGroup("usage.forecast.all", isExpanded: $expanded) {
                        ForEach(values.dropFirst(), id: \.index) { forecast in
                            details(forecast, account: account).padding(.top, 7)
                        }
                    }
                    .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            .font(.system(size: 11.5))
            .monospacedDigit()
            .help(Text("usage.forecast.help"))
            .accessibilityIdentifier("usage.forecast")
        }
    }

    private func priority(_ value: QuotaForecast) -> (Int, Date, Int) {
        let rank = value.usedPercent == 100 ? 0 : value.isAtRisk ? 1 : value.exhaustsAt == nil ? 3 : 2
        return (rank, value.exhaustsAt ?? value.resetsAt, value.index)
    }

    private func details(_ value: QuotaForecast, account: VPAccountInfo) -> some View {
        let window = account.usage[value.index]
        let elapsed = UsageMetrics.formatPercent(value.elapsedPercent, maxFractionDigits: 0)
        let used = UsageMetrics.formatPercent(value.usedPercent, maxFractionDigits: 1)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: value.isAtRisk ? "exclamationmark.triangle" : "chart.line.uptrend.xyaxis")
                    .foregroundStyle(value.isAtRisk ? VeilTheme.warning : VeilTheme.secondaryText)
                Text("usage.forecast.title").fontWeight(.medium)
                Spacer(minLength: 4)
                Text(verbatim: VeilLabels.usagePeriod(window))
                    .multilineTextAlignment(.trailing)
            }
            Text("usage.forecast.cycle \(elapsed) \(used)").foregroundStyle(VeilTheme.secondaryText)
            if value.usedPercent >= 100 {
                Text("usage.forecast.exhausted").foregroundStyle(VeilTheme.danger)
            } else if let rate = value.ratePerHour {
                if rate == 0 {
                    Text("usage.forecast.flat").foregroundStyle(VeilTheme.secondaryText)
                } else {
                    let pace = UsageMetrics.formatPercent(rate, maxFractionDigits: rate < 0.1 ? 3 : 1)
                    if value.basis == .observed {
                        Text("usage.forecast.observed \(pace)")
                    } else {
                        Text("usage.forecast.estimated \(pace)")
                    }
                    if let end = value.exhaustsAt {
                        Text("usage.forecast.exhausts \(end.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(value.isAtRisk ? VeilTheme.warning : VeilTheme.secondaryText)
                    } else {
                        Text("usage.forecast.lasts").foregroundStyle(VeilTheme.secondaryText)
                    }
                }
            } else {
                Text("usage.forecast.sampling").foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
