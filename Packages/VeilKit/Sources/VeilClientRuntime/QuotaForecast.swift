import Foundation
import VeilProtocol

/// PRV-09. A rate is percentage points of this individual allowance per hour.
/// Forecasts never drive routing, retries or authentication.
public struct QuotaForecast: Equatable, Sendable {
    public enum Basis: Equatable, Sendable { case sampling, cycleEstimate, observed }
    public let index: Int
    public let basis: Basis
    public let usedPercent: Double
    public let elapsedPercent: Double
    public let ratePerHour: Double?
    public let exhaustsAt: Date?
    public let resetsAt: Date

    public var isAtRisk: Bool {
        basis == .observed && usedPercent < 100 && exhaustsAt.map { $0 < resetsAt } == true
    }
}

/// In-memory only. Aligned to the latest response so no account names,
/// credentials, or raw provider responses need to be copied into the series.
struct QuotaSamples: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        let at: Date
        let used: Double
    }

    private struct Key: Hashable {
        let scope: String
        let kind: Int
        let minutes: Int64
        let reset: Int64
        let bonus: Bool

        init(_ window: VPUsageWindow) {
            scope = window.scope
            kind = window.kind.rawValue
            minutes = window.windowMinutes
            reset = window.resetsAtMs
            bonus = window.isBonus
        }
    }

    private var windows: [[Point]] = []

    mutating func observe(_ account: VPAccountInfo, replacing previous: VPAccountInfo?, at date: Date) {
        let sameAccount = previous?.kind == account.kind && previous?.plan == account.plan
            && previous?.accountName == account.accountName && previous?.workspaceName == account.workspaceName
        let old = sameAccount ? previous?.usage ?? [] : []
        let indices = Dictionary(grouping: old.indices, by: { Key(old[$0]) })
        let current = Dictionary(grouping: account.usage.indices, by: { Key(account.usage[$0]) })
        windows = account.usage.map { window -> [Point] in
            let key = Key(window)
            let used = window.hasPreciseUsedPercent ? window.preciseUsedPercent : Double(window.usedPercent)
            guard key.minutes > 0, key.reset > 0, (0...100).contains(used) else { return [] }
            let reset = Date(timeIntervalSince1970: Double(key.reset) / 1000)
            let duration = Double(key.minutes) * 60
            guard date < reset, reset.timeIntervalSince(date) <= duration else { return [] }
            let point = Point(at: date, used: used)
            // Do not combine indistinguishable pools, replenishments or long sleep gaps.
            guard current[key]?.count == 1, let matches = indices[key], matches.count == 1,
                  let i = matches.first, windows.indices.contains(i), let last = windows[i].last,
                  date > last.at, date.timeIntervalSince(last.at) <= 30 * 60, used >= last.used
            else { return [point] }

            let horizon = min(24 * 3600, max(15 * 60, duration / 5))
            var series = windows[i].filter { date.timeIntervalSince($0.at) <= horizon }
            // Coalesce manual refreshes, keeping the first sample as the baseline.
            if series.count > 1 && date.timeIntervalSince(series[series.count - 2].at) < 300 {
                series.removeLast()
            }
            series.append(point)
            return Array(series.suffix(300))
        }
    }

    func forecasts(for account: VPAccountInfo, now: Date) -> [QuotaForecast] {
        account.usage.indices.compactMap { index -> QuotaForecast? in
            guard windows.indices.contains(index), let first = windows[index].first, let last = windows[index].last,
                  now >= last.at, now.timeIntervalSince(last.at) <= 15 * 60 else { return nil }
            let window = account.usage[index]
            let reset = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
            let duration = Double(window.windowMinutes) * 60
            let elapsed = duration - reset.timeIntervalSince(last.at)
            guard duration > 0, now < reset, elapsed >= 0 else { return nil }

            let span = last.at.timeIntervalSince(first.at)
            let minimum = min(duration / 2, duration >= 86400 ? 3600 : 900)
            let rate: Double?
            let basis: QuotaForecast.Basis
            if span >= minimum && windows[index].count >= 3 {
                rate = (last.used - first.used) * 3600 / span
                basis = .observed
            } else if elapsed >= duration * 0.03 && last.used > 0 {
                rate = last.used * 3600 / elapsed
                basis = .cycleEstimate
            } else {
                rate = nil
                basis = .sampling
            }
            // Only extrapolate inside the current quota period. A predicted
            // date in the past is not evidence that the allowance ran out.
            var exhaustion: Date?
            if let rate, rate > 0, last.used < 100 {
                let delay = (100 - last.used) * 3600 / rate
                if delay < reset.timeIntervalSince(last.at) {
                    let predicted = last.at.addingTimeInterval(delay)
                    if predicted <= now { return nil }
                    exhaustion = predicted
                }
            }
            return QuotaForecast(index: index, basis: basis, usedPercent: last.used,
                                 elapsedPercent: 100 * (duration - reset.timeIntervalSince(now)) / duration,
                                 ratePerHour: rate, exhaustsAt: exhaustion, resetsAt: reset)
        }
    }
}

public extension UsageRecord {
    func forecasts(now: Date) -> [QuotaForecast] {
        guard failure == nil, let account = response?.account else { return [] }
        return samples.forecasts(for: account, now: now)
    }
}
