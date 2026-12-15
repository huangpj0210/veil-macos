import Foundation
import Observation
import VeilProtocol

public extension VPProviderInstance {
    /// Whether this instance is eligible for PRV-09 subscription usage queries.
    var canQueryUsage: Bool {
        !isSynthetic && isReady && capabilities.accountUsage
    }

    /// Configured instances counted separately from queryable accounts in the overview.
    var isMenuBarOtherAccount: Bool {
        !isSynthetic && !canQueryUsage && state != .notInstalled && state != .unsupported
    }
}

/// A successful PRV-09 snapshot for one instance. Keep a previous success
/// visible during refresh, but never carry it across an auth or readiness change.
public struct MenuBarQuota: Identifiable, Sendable {
    public let provider: VPProviderInstance
    public let account: VPAccountInfo
    public var id: String { provider.id }

    public static func available(
        providers: [VPProviderInstance], records: [String: UsageRecord]
    ) -> [MenuBarQuota] {
        providers.compactMap { provider in
            guard provider.canQueryUsage, let record = records[provider.id],
                  record.authMode == provider.authMode, record.failure == nil,
                  let account = record.response?.account,
                  !account.usage.isEmpty || account.hasCredits || account.resetCredits.availableCount > 0
            else { return nil }
            return MenuBarQuota(provider: provider, account: account)
        }
    }
}

/// Aggregate quota health across configured provider accounts for the macOS menu bar label.
public struct AccountUsageOverview: Equatable, Sendable {
    public var activeCount: Int
    public var otherAccountCount: Int
    public var exhaustedCount: Int
    public var lowCount: Int
    public var errorCount: Int
    public var pastResetCount: Int
    public var lowestRemaining: Double?
    public var allExhausted: Bool

    public var attentionCount: Int {
        exhaustedCount + lowCount
    }

    public init(
        activeCount: Int = 0,
        otherAccountCount: Int = 0,
        exhaustedCount: Int = 0,
        lowCount: Int = 0,
        errorCount: Int = 0,
        pastResetCount: Int = 0,
        lowestRemaining: Double? = nil,
        allExhausted: Bool = false
    ) {
        self.activeCount = activeCount
        self.otherAccountCount = otherAccountCount
        self.exhaustedCount = exhaustedCount
        self.lowCount = lowCount
        self.errorCount = errorCount
        self.pastResetCount = pastResetCount
        self.lowestRemaining = lowestRemaining
        self.allExhausted = allExhausted
    }

    public static func build(
        providers: [VPProviderInstance],
        records: [String: UsageRecord],
        now: Date = Date()
    ) -> AccountUsageOverview {
        let active = providers.filter { $0.canQueryUsage && records[$0.id]?.failure != .notLoggedIn }
        let otherAccountCount = providers.filter(\.isMenuBarOtherAccount).count

        var exhaustedCount = 0
        var lowCount = 0
        var errorCount = 0
        var pastResetCount = 0
        var lowestRemaining: Double?
        var accountsWithWindows = 0

        for provider in active {
            guard let record = records[provider.id] else { continue }
            if record.failure != nil {
                errorCount += 1
                continue
            }
            guard let account = record.response?.account else { continue }

            let remainingValues = account.usage.map { window -> Double in
                let used = window.hasPreciseUsedPercent ? window.preciseUsedPercent : Double(window.usedPercent)
                return max(0, 100 - used)
            }
            if let minRem = remainingValues.min() {
                accountsWithWindows += 1
                lowestRemaining = lowestRemaining.map { min($0, minRem) } ?? minRem
                if minRem == 0 {
                    exhaustedCount += 1
                    continue
                }
                if minRem <= 15 {
                    lowCount += 1
                    continue
                }
            }

            let hasPastReset = account.usage.contains { window in
                guard window.resetsAtMs > 0 else { return false }
                let date = Date(timeIntervalSince1970: Double(window.resetsAtMs) / 1000)
                return date <= now
            }
            if hasPastReset {
                pastResetCount += 1
            }
        }

        return AccountUsageOverview(
            activeCount: active.count,
            otherAccountCount: otherAccountCount,
            exhaustedCount: exhaustedCount,
            lowCount: lowCount,
            errorCount: errorCount,
            pastResetCount: pastResetCount,
            lowestRemaining: lowestRemaining,
            allExhausted: accountsWithWindows > 0 && exhaustedCount == accountsWithWindows
        )
    }
}

/// Failure category for a `provider.usage` query, mapped to localized copy in the UI layer.
public enum UsageFailure: Equatable, Sendable {
    case notLoggedIn
    case failed
}

/// Cached per-instance usage query state owned by `UsageStore`.
public struct UsageRecord: Equatable, Sendable {
    public var authMode: VPAuthMode
    /// Start timestamp of the last completed refresh attempt; `nil` before any attempt completes.
    public var fetchedAt: Date?
    public var response: VPProviderUsageResponse?
    public var failure: UsageFailure?
    public var loading: Bool
    var samples = QuotaSamples()

    public init(
        authMode: VPAuthMode,
        fetchedAt: Date?,
        response: VPProviderUsageResponse?,
        failure: UsageFailure?,
        loading: Bool
    ) {
        self.authMode = authMode
        self.fetchedAt = fetchedAt
        self.response = response
        self.failure = failure
        self.loading = loading
    }
}

/// Coordinates cached `provider.usage` queries and 5-minute background refreshes
/// independently of which UI view is currently mounted.
@MainActor
@Observable
public final class UsageStore {
    public static let defaultRefreshInterval: TimeInterval = 5 * 60

    public typealias Fetcher = @Sendable (String) async throws -> VPProviderUsageResponse
    public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

    public private(set) var records: [String: UsageRecord] = [:]

    public var loadingCount: Int {
        records.values.filter(\.loading).count
    }

    public var isAnyLoading: Bool {
        loadingCount > 0
    }

    /// A cached response is only meaningful for the same ready instance and
    /// authentication mode that produced it, even before the next sync arrives.
    public func record(for provider: VPProviderInstance) -> UsageRecord? {
        guard provider.canQueryUsage, let record = records[provider.id], record.authMode == provider.authMode else {
            return nil
        }
        return record
    }

    @ObservationIgnored public let refreshInterval: TimeInterval
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: Sleeper
    @ObservationIgnored private var fetcher: Fetcher?
    @ObservationIgnored private var trackedProviders: [VPProviderInstance] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledTargetDate: Date?

    public init(
        refreshInterval: TimeInterval = defaultRefreshInterval,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping Sleeper = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.refreshInterval = refreshInterval
        self.now = now
        self.sleep = sleep
    }

    public func sync(providers: [VPProviderInstance], fetcher: @escaping Fetcher) {
        self.fetcher = fetcher
        let eligible = providers.filter(\.canQueryUsage)
        trackedProviders = eligible

        let validIDs = Set(eligible.map(\.id))
        for existingID in Array(records.keys) where !validIDs.contains(existingID) {
            tasks[existingID]?.cancel()
            tasks.removeValue(forKey: existingID)
            records.removeValue(forKey: existingID)
        }

        let currentTime = now()
        for provider in eligible {
            if let existing = records[provider.id] {
                if existing.authMode != provider.authMode {
                    startRefresh(provider: provider, clearExisting: true, startedAt: currentTime)
                } else if !existing.loading && isDue(existing, at: currentTime) {
                    startRefresh(provider: provider, clearExisting: false, startedAt: currentTime)
                }
            } else {
                startRefresh(provider: provider, clearExisting: true, startedAt: currentTime)
            }
        }

        reschedule(at: currentTime)
    }

    public func refresh(provider: VPProviderInstance, clearExisting: Bool = false) {
        guard fetcher != nil, provider.canQueryUsage else { return }
        let currentTime = now()
        startRefresh(provider: provider, clearExisting: clearExisting, startedAt: currentTime)
        reschedule(at: currentTime)
    }

    public func refreshAll(_ providers: [VPProviderInstance]) {
        guard fetcher != nil else { return }
        let currentTime = now()
        for provider in providers where provider.canQueryUsage {
            startRefresh(provider: provider, clearExisting: false, startedAt: currentTime)
        }
        reschedule(at: currentTime)
    }

    public func refreshGroup(driver: String, providers: [VPProviderInstance]) {
        guard fetcher != nil else { return }
        let currentTime = now()
        for provider in providers where provider.driver == driver && provider.canQueryUsage {
            startRefresh(provider: provider, clearExisting: false, startedAt: currentTime)
        }
        reschedule(at: currentTime)
    }

    public func detach() {
        fetcher = nil
        schedulerTask?.cancel()
        schedulerTask = nil
        scheduledTargetDate = nil

        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll()

        for id in Array(records.keys) {
            guard var record = records[id], record.loading else { continue }
            if record.response == nil && record.failure == nil {
                records.removeValue(forKey: id)
            } else {
                record.loading = false
                records[id] = record
            }
        }
    }

    private func startRefresh(provider: VPProviderInstance, clearExisting: Bool, startedAt: Date) {
        guard let fetcher else { return }
        let instanceID = provider.id
        let authMode = provider.authMode

        tasks[instanceID]?.cancel()

        let existing = records[instanceID]
        let clearExisting = clearExisting || existing?.authMode != authMode
        let previousResponse = clearExisting ? nil : existing?.response
        let previousFetchedAt = clearExisting ? nil : existing?.fetchedAt
        let previousFailure: UsageFailure? = (!clearExisting && existing?.failure == .notLoggedIn) ? .notLoggedIn : nil
        records[instanceID] = UsageRecord(
            authMode: authMode,
            fetchedAt: previousFetchedAt,
            response: previousResponse,
            failure: previousFailure,
            loading: true
        )

        if !clearExisting, let existing { records[instanceID]?.samples = existing.samples }

        tasks[instanceID] = Task { [weak self] in
            do {
                let value = try await fetcher(instanceID)
                guard !Task.isCancelled, let self else { return }
                let finishedAt = self.now()
                let stamp = finishedAt.timeIntervalSince(startedAt) >= self.refreshInterval ? finishedAt : startedAt
                var updated = UsageRecord(authMode: authMode, fetchedAt: stamp, response: value, failure: nil, loading: false)
                let observed = value.checkedAtMs > 0 ? Date(timeIntervalSince1970: Double(value.checkedAtMs) / 1000) : finishedAt
                if !clearExisting, let existing { updated.samples = existing.samples }
                updated.samples.observe(value.account, replacing: previousResponse?.account, at: observed)
                self.records[instanceID] = updated
                self.tasks.removeValue(forKey: instanceID)
                self.reschedule(at: finishedAt)
            } catch {
                guard !Task.isCancelled, let self else { return }
                let finishedAt = self.now()
                let stamp = finishedAt.timeIntervalSince(startedAt) >= self.refreshInterval ? finishedAt : startedAt
                let failure: UsageFailure = (error as? VPRemoteError)?.error.code == VPErrorCode.providerNotLoggedIn
                    ? .notLoggedIn
                    : .failed
                self.records[instanceID] = UsageRecord(
                    authMode: authMode,
                    fetchedAt: stamp,
                    response: nil,
                    failure: failure,
                    loading: false
                )
                self.tasks.removeValue(forKey: instanceID)
                self.reschedule(at: finishedAt)
            }
        }
    }

    private func isDue(_ record: UsageRecord, at currentTime: Date) -> Bool {
        guard let fetchedAt = record.fetchedAt else { return true }
        return currentTime.timeIntervalSince(fetchedAt) >= refreshInterval
    }

    private func nextDueDate(for record: UsageRecord, at currentTime: Date) -> Date {
        guard let fetchedAt = record.fetchedAt else { return currentTime }
        if fetchedAt > currentTime {
            return currentTime.addingTimeInterval(refreshInterval)
        }
        return fetchedAt.addingTimeInterval(refreshInterval)
    }

    private func reschedule(at currentTime: Date) {
        guard fetcher != nil, !trackedProviders.isEmpty else {
            schedulerTask?.cancel()
            schedulerTask = nil
            scheduledTargetDate = nil
            return
        }

        var earliestDue: Date?
        for provider in trackedProviders {
            if let existing = records[provider.id] {
                guard !existing.loading else { continue }
                let due = nextDueDate(for: existing, at: currentTime)
                if let currentEarliest = earliestDue {
                    if due < currentEarliest { earliestDue = due }
                } else {
                    earliestDue = due
                }
            } else {
                earliestDue = currentTime
                break
            }
        }

        guard let targetDate = earliestDue else {
            schedulerTask?.cancel()
            schedulerTask = nil
            scheduledTargetDate = nil
            return
        }

        if schedulerTask != nil, let scheduledTargetDate, abs(scheduledTargetDate.timeIntervalSince(targetDate)) < 0.01 {
            return
        }

        schedulerTask?.cancel()
        scheduledTargetDate = targetDate

        let rawDelay = targetDate.timeIntervalSince(currentTime)
        let delay = rawDelay <= 0 ? 0 : min(refreshInterval, max(0.05, rawDelay))
        let sleep = self.sleep

        schedulerTask = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.scheduledTargetDate = nil
            self.schedulerTask = nil
            self.refreshDue()
        }
    }

    private func refreshDue() {
        guard fetcher != nil else { return }
        let currentTime = now()
        for provider in trackedProviders {
            if let existing = records[provider.id] {
                if !existing.loading && isDue(existing, at: currentTime) {
                    startRefresh(provider: provider, clearExisting: false, startedAt: currentTime)
                }
            } else {
                startRefresh(provider: provider, clearExisting: true, startedAt: currentTime)
            }
        }
        reschedule(at: currentTime)
    }
}
