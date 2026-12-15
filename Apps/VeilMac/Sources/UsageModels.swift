import Foundation
import Observation
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Layout style for active provider accounts on the Usage & Balances page.
enum UsageViewMode: String, CaseIterable, Identifiable {
    case card
    case list

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .card: "usage.view.card"
        case .list: "usage.view.list"
        }
    }

    var systemImage: String {
        switch self {
        case .card: "square.grid.2x2"
        case .list: "list.bullet"
        }
    }
}

/// Grouping strategy for the Usage & Balances page.
enum UsageGroupMode: String, CaseIterable, Identifiable {
    case grouped
    case flat

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .grouped: "usage.group_mode.grouped"
        case .flat: "usage.group_mode.flat"
        }
    }
}

/// Ordering for accounts on the Usage & Balances page.
enum UsageSortOrder: String, CaseIterable, Identifiable {
    case `default`
    case leastRemaining
    case soonestReset

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .default: "usage.sort.default"
        case .leastRemaining: "usage.sort.least_remaining"
        case .soonestReset: "usage.sort.soonest_reset"
        }
    }
}

/// Interactive KPI filter tiles at the top of the Usage & Balances page.
enum UsageKPIFilter: String, CaseIterable, Identifiable {
    case all
    case attention
    case resetSoon
    case issues

    var id: String { rawValue }
}

/// Overall health state of a provider instance's usage snapshot.
enum UsageSeverity: Equatable {
    case loading
    case error
    case exhausted
    case warning
    case pastReset
    case ok
    case empty
}

extension UsageFailure {
    var localizedMessage: String {
        switch self {
        case .notLoggedIn:
            VeilLabels.provider(.notLoggedIn)
        case .failed:
            String(localized: "usage.failed")
        }
    }
}

/// Pure helpers for computing PRV-09 percentages, urgency, filtering, and grouping.
enum UsageMetrics {
    static let resetSoonInterval: TimeInterval = 3 * 3600

    static func usedPercent(_ window: VPUsageWindow) -> Double {
        window.hasPreciseUsedPercent ? window.preciseUsedPercent : Double(window.usedPercent)
    }

    static func remainingPercent(_ window: VPUsageWindow) -> Double {
        max(0, 100 - usedPercent(window))
    }

    static func showsFreeModelQuotaHint(account: VPAccountInfo) -> Bool {
        account.usage.contains { remainingPercent($0) <= 0 }
    }

    static func minRemaining(_ account: VPAccountInfo?) -> Double? {
        guard let account, !account.usage.isEmpty else { return nil }
        return account.usage.map(remainingPercent).min()
    }

    static func nearestResetDate(_ account: VPAccountInfo?) -> Date? {
        guard let account else { return nil }
        let dates = account.usage.compactMap { window -> Date? in
            guard window.resetsAtMs > 0 else { return nil }
            return Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
        }
        return dates.min()
    }

    static func hasPastReset(_ account: VPAccountInfo?, now: Date) -> Bool {
        guard let account else { return false }
        return account.usage.contains { window in
            guard window.resetsAtMs > 0 else { return false }
            let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
            return date <= now
        }
    }

    static func resetsSoon(_ account: VPAccountInfo?, now: Date) -> Bool {
        guard let account else { return false }
        let cutoff = now.addingTimeInterval(resetSoonInterval)
        return account.usage.contains { window in
            guard window.resetsAtMs > 0 else { return false }
            let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
            return date > now && date <= cutoff
        }
    }

    static func severity(for record: UsageRecord?, now: Date) -> UsageSeverity {
        guard let record else { return .loading }
        if record.loading && record.response == nil && record.failure == nil {
            return .loading
        }
        if let failure = record.failure {
            return failure == .notLoggedIn ? .empty : .error
        }
        guard let response = record.response else {
            return .loading
        }
        return severity(for: response.account, now: now)
    }

    static func severity(for account: VPAccountInfo, now: Date) -> UsageSeverity {
        if let minRem = minRemaining(account) {
            if minRem == 0 { return .exhausted }
            if minRem <= 15 { return .warning }
        }
        if hasPastReset(account, now: now) {
            return .pastReset
        }
        if account.usage.isEmpty && !account.hasCredits {
            return .empty
        }
        return .ok
    }

    static func maxRemainingHeadroom(records: [UsageRecord?]) -> Double? {
        let minimums = records.compactMap { record -> Double? in
            guard let record, record.failure == nil else { return nil }
            return minRemaining(record.response?.account)
        }
        return minimums.max()
    }

    static func isZeroBalance(_ credits: VPCreditBalance) -> Bool {
        guard !credits.unlimited else { return false }
        if !credits.amount.isEmpty,
           let decimal = Decimal(string: credits.amount, locale: Locale(identifier: "en_US_POSIX")) {
            return decimal == 0
        }
        return credits.amount.isEmpty && !credits.available
    }

    static func cycleElapsedPercent(_ window: VPUsageWindow, now: Date) -> Double? {
        guard window.windowMinutes > 0, window.resetsAtMs > 0 else { return nil }
        let total = Double(window.windowMinutes) * 60
        guard total > 0 else { return nil }
        let resetDate = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
        let remaining = resetDate.timeIntervalSince(now)
        let elapsed = min(max(0, total - remaining), total)
        return (elapsed / total) * 100
    }

    static func groupedPools(_ windows: [VPUsageWindow]) -> [(scope: String, subtitle: String?, windows: [VPUsageWindow])] {
        var order: [String] = []
        var buckets: [String: [VPUsageWindow]] = [:]
        var subtitles: [String: String] = [:]
        for window in windows {
            let key = window.scope
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(window)
            if subtitles[key] == nil, !window.subtitle.isEmpty {
                subtitles[key] = window.subtitle
            }
        }
        return order.compactMap { key in
            guard let items = buckets[key] else { return nil }
            return (scope: key, subtitle: subtitles[key], windows: items)
        }
    }

    static func formatPercent(_ value: Double, maxFractionDigits: Int = 2) -> String {
        let format = FloatingPointFormatStyle<Double>.Percent
            .percent
            .scale(1)
            .precision(.fractionLength(0...maxFractionDigits))
        return value.formatted(format)
    }

    static func formatShortReset(_ date: Date, now: Date) -> String {
        let diff = date.timeIntervalSince(now)
        if diff <= 0 {
            return String(localized: "usage.reset.passed_short")
        }
        if diff < 24 * 3600 {
            let seconds = max(60, Int64(diff.rounded()))
            let formatted = Duration.seconds(seconds).formatted(
                .units(allowed: [.hours, .minutes], width: .narrow, maximumUnitCount: 2)
            )
            return String(localized: "usage.reset.in \(formatted)")
        }
        return date.formatted(.dateTime.month().day().hour().minute())
    }

    static func filteredAndSorted(
        providers: [VPProviderInstance],
        records: [String: UsageRecord],
        kpiFilter: UsageKPIFilter,
        driverFilter: String?,
        search: String,
        sortBy: UsageSortOrder,
        now: Date
    ) -> [VPProviderInstance] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)

        let filtered = providers.filter { provider in
            let record = records[provider.id]
            let account = record?.response?.account
            let sev = severity(for: record, now: now)

            switch kpiFilter {
            case .all:
                break
            case .attention:
                guard sev == .warning || sev == .exhausted else { return false }
            case .resetSoon:
                guard resetsSoon(account, now: now) else { return false }
            case .issues:
                guard sev == .error || sev == .pastReset else { return false }
            }

            if let driverFilter, provider.driver != driverFilter {
                return false
            }

            if !query.isEmpty {
                let instanceName = VeilLabels.instance(provider)
                let driverName = VeilLabels.driver(provider.driver)
                let planLabel = account.map(VeilLabels.account) ?? ""
                let accountName = account?.accountName ?? ""
                let workspaceName = account?.workspaceName ?? ""
                let windowTexts = account?.usage.map(VeilLabels.usagePeriod).joined(separator: " ") ?? ""
                let matched = instanceName.localizedStandardContains(query)
                    || driverName.localizedStandardContains(query)
                    || planLabel.localizedStandardContains(query)
                    || accountName.localizedStandardContains(query)
                    || workspaceName.localizedStandardContains(query)
                    || windowTexts.localizedStandardContains(query)
                if !matched { return false }
            }

            return true
        }

        switch sortBy {
        case .default:
            return filtered
        case .leastRemaining:
            return filtered.enumerated().sorted { lhs, rhs in
                let remL = minRemaining(records[lhs.element.id]?.response?.account) ?? 101
                let remR = minRemaining(records[rhs.element.id]?.response?.account) ?? 101
                if remL != remR { return remL < remR }
                return lhs.offset < rhs.offset
            }.map(\.element)
        case .soonestReset:
            return filtered.enumerated().sorted { lhs, rhs in
                let dateL = nearestResetDate(records[lhs.element.id]?.response?.account) ?? .distantFuture
                let dateR = nearestResetDate(records[rhs.element.id]?.response?.account) ?? .distantFuture
                if dateL != dateR { return dateL < dateR }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }
    }

    static func grouped(_ providers: [VPProviderInstance]) -> [(driver: String, providers: [VPProviderInstance])] {
        var order: [String] = []
        var buckets: [String: [VPProviderInstance]] = [:]
        for provider in providers {
            if buckets[provider.driver] == nil {
                order.append(provider.driver)
                buckets[provider.driver] = []
            }
            buckets[provider.driver]?.append(provider)
        }
        return order.compactMap { driver in
            guard let items = buckets[driver] else { return nil }
            return (driver: driver, providers: items)
        }
    }
}
