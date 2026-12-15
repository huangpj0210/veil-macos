import Foundation
import os
import Testing
import VeilTestSupport
@testable import VeilClientRuntime
import VeilProtocol

@MainActor
@Suite struct UsageStoreTests {
    @Test func initialSyncFetchesOnlyEligibleProvidersAndReSyncWithin5MinutesDoesNotRefetch() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        let p1 = makeProvider(id: "pin_codex", driver: "codex", checkedAtMs: 100)
        let p2 = makeProvider(id: "pin_claude", driver: "claude", checkedAtMs: 100)
        let synthetic = makeProvider(id: "pin_replay", driver: "replay", synthetic: true)
        let notReady = makeProvider(id: "pin_not_ready", driver: "codex", state: .notLoggedIn)
        let unsupported = makeProvider(id: "pin_unsupported", driver: "pi", accountUsage: false)

        store.sync(providers: [p1, p2, synthetic, notReady, unsupported], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 2 && !store.isAnyLoading }

        #expect(fetcher.calls.sorted() == ["pin_claude", "pin_codex"])
        #expect(store.records.keys.sorted() == ["pin_claude", "pin_codex"])
        #expect(store.records["pin_codex"]?.fetchedAt == clock.now)

        // Simulate reopening the Usage page and host re-probing (changed checkedAtMs / models) within 5 minutes.
        clock.advance(by: 120)
        var p1Updated = p1
        p1Updated.checkedAtMs = 999
        p1Updated.models = [.with { $0.id = "gpt-6.2-sol" }]
        store.sync(providers: [p1Updated, p2], fetcher: fetcher.fetch)
        await Task.yield()

        #expect(fetcher.callCount == 2)
    }

    @Test func quotaForecastUsesRefreshHistoryAndDropsItAtAnAuthChange() async throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let clock = TestClock(start)
        let store = UsageStore(now: { clock.now })
        defer { store.detach() }
        var provider = makeProvider(id: "pin_1", driver: "codex")
        let fetch: UsageStore.Fetcher = { _ in
            let current = clock.now
            return .with {
                $0.checkedAtMs = Int64(current.timeIntervalSince1970 * 1000)
                $0.account.usage = [.with {
                    $0.windowMinutes = 300
                    $0.resetsAtMs = Int64((start.timeIntervalSince1970 + 7200) * 1000)
                    $0.usedPercent = 60 + UInt32(current.timeIntervalSince(start) / 100)
                }]
            }
        }
        store.sync(providers: [provider], fetcher: fetch)
        try await waitUntil { !store.isAnyLoading }
        for _ in 1...3 {
            clock.advance(by: 300)
            store.refresh(provider: provider)
            try await waitUntil { !store.isAnyLoading }
        }
        let measured = try #require(store.records[provider.id]?.forecasts(now: clock.now).first)
        #expect(measured.basis == .observed)
        #expect(measured.ratePerHour == 36)
        provider.authMode = .apiKey
        clock.advance(by: 300)
        store.refreshAll([provider])
        #expect(store.records[provider.id]?.response == nil)
        try await waitUntil { !store.isAnyLoading }
        #expect(store.records[provider.id]?.forecasts(now: clock.now).first?.basis == .cycleEstimate)
    }

    @Test func periodicTimerRefreshesDueProvidersAfter5MinutesWithoutClearingCache() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        let p1 = makeProvider(id: "pin_1", driver: "codex")
        store.sync(providers: [p1], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 1 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        let initialResponse = store.records["pin_1"]?.response
        #expect(initialResponse != nil)
        #expect(sleeper.requestedDelays == [300])

        // Hold the second fetch open so we can verify cached response remains visible while loading.
        fetcher.holdNext = true
        clock.advance(by: 300)
        sleeper.fireNext()

        try await waitUntil { fetcher.callCount == 2 && store.records["pin_1"]?.loading == true }
        #expect(store.records["pin_1"]?.response == initialResponse)

        fetcher.completeHeld(with: makeResponse(usedPercent: 42, checkedAtMs: 2_000_000))
        try await waitUntil { store.records["pin_1"]?.loading == false }
        #expect(store.records["pin_1"]?.response?.account.usage.first?.usedPercent == 42)
        #expect(store.records["pin_1"]?.fetchedAt == clock.now)

        // Next 5-minute sleep is scheduled.
        try await waitUntil { sleeper.requestedDelays.count == 2 }
        #expect(sleeper.requestedDelays.last == 300)
    }

    @Test func manualRefreshAllResetsScheduleWithoutDuplicateAtOldMark() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        let p1 = makeProvider(id: "pin_1", driver: "codex")
        let p2 = makeProvider(id: "pin_2", driver: "claude")
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 2 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        // At t = 180s, user manually clicks Refresh All.
        clock.advance(by: 180)
        store.refreshAll([p1, p2])
        try await waitUntil { fetcher.callCount == 4 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        // Old timer was cancelled and new one targets t = 480s (delay 300s from t = 180s).
        #expect(sleeper.cancelledCount >= 1)
        #expect(sleeper.requestedDelays.last == 300)

        // Advancing to old 300s mark + syncing does NOT trigger any fetch.
        clock.advance(by: 120)
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        await Task.yield()
        #expect(fetcher.callCount == 4)

        // Reaching t = 480s (300s after manual refresh) triggers auto-refresh.
        clock.advance(by: 180)
        sleeper.fireNext()
        try await waitUntil { fetcher.callCount == 6 && !store.isAnyLoading }
    }

    @Test func singleProviderManualRefreshOnlyPostponesThatProvider() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        let p1 = makeProvider(id: "pin_1", driver: "codex")
        let p2 = makeProvider(id: "pin_2", driver: "claude")
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 2 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        // At t = 180s, user refreshes only p1.
        clock.advance(by: 180)
        store.refresh(provider: p1)
        try await waitUntil { fetcher.callCount == 3 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        // Earliest due is still p2 at t = 300s, so the existing timer stays undisturbed.
        #expect(sleeper.requestedDelays == [300])
        #expect(sleeper.cancelledCount == 0)

        // At t = 300s, only p2 refreshes.
        clock.advance(by: 120)
        sleeper.fireNext()
        try await waitUntil { fetcher.callCount == 4 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        #expect(fetcher.calls.last == "pin_2")
        // Next due is p1 at t = 480s (remaining 180s from t = 300s).
        #expect(sleeper.requestedDelays.last == 180)
    }

    @Test func authModeChangeRefreshesImmediatelyAndRemovedOrUnreadyProviderIsPruned() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        var p1 = makeProvider(id: "pin_1", driver: "codex", authMode: .vendorCli)
        let p2 = makeProvider(id: "pin_2", driver: "claude")
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 2 && !store.isAnyLoading }
        #expect(store.record(for: p1)?.response != nil)

        // Switching authMode on p1 triggers immediate refresh for p1 only.
        clock.advance(by: 30)
        p1.authMode = .apiKey
        // The UI must stop displaying the old account before the next sync.
        #expect(store.record(for: p1) == nil)
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 3 && !store.isAnyLoading }
        #expect(fetcher.calls.last == "pin_1")
        #expect(store.record(for: p1)?.authMode == .apiKey)

        // Making p2 not ready prunes its record.
        let p2NotReady = makeProvider(id: "pin_2", driver: "claude", state: .notLoggedIn)
        #expect(store.record(for: p2NotReady) == nil)
        store.sync(providers: [p1, p2NotReady], fetcher: fetcher.fetch)
        #expect(store.records["pin_2"] == nil)

        // Re-adding p2 as ready fetches p2 once.
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 4 && !store.isAnyLoading }
        #expect(fetcher.calls.last == "pin_2")
    }

    @Test func detachStopsTimerAndCancelsInFlightWhilePreservingFreshCacheAcrossReconnect() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        let p1 = makeProvider(id: "pin_1", driver: "codex")
        let p2 = makeProvider(id: "pin_2", driver: "claude")
        store.sync(providers: [p1], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 1 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        // Start a fetch for p2 and hold it in flight, then detach.
        fetcher.holdNext = true
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 2 && store.records["pin_2"]?.loading == true }

        store.detach()
        #expect(store.records["pin_1"] != nil)
        #expect(store.records["pin_1"]?.loading == false)
        #expect(store.records["pin_2"] == nil) // had no prior data
        #expect(sleeper.cancelledCount >= 1)

        // Reconnect within 5 minutes: p1 reuses cached record without fetching; p2 fetches.
        fetcher.holdNext = false
        clock.advance(by: 60)
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 3 && !store.isAnyLoading }
        #expect(fetcher.calls.last == "pin_2")

        // Detach and reconnect after > 5 minutes: stale records refresh.
        store.detach()
        clock.advance(by: 301)
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 5 && !store.isAnyLoading }
    }

    @Test func errorMappingDoesNotRetryLoopOnSyncAndRetriesOnNextTick() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        let p1 = makeProvider(id: "pin_auth", driver: "codex")
        let p2 = makeProvider(id: "pin_net", driver: "claude")
        fetcher.errorsByID["pin_auth"] = VPRemoteError(code: VPErrorCode.providerNotLoggedIn)
        fetcher.errorsByID["pin_net"] = VPRemoteError(code: VPErrorCode.hostInternal)

        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 2 && !store.isAnyLoading }
        try await waitUntil { sleeper.pendingCount == 1 }

        #expect(store.records["pin_auth"]?.failure == .notLoggedIn)
        #expect(store.records["pin_net"]?.failure == .failed)

        // Re-sync within 5 minutes must not retry failed records in a tight loop.
        clock.advance(by: 30)
        store.sync(providers: [p1, p2], fetcher: fetcher.fetch)
        await Task.yield()
        #expect(fetcher.callCount == 2)

        // Next 5-minute tick retries and clears failures when backend succeeds.
        fetcher.errorsByID.removeAll()
        clock.advance(by: 270)
        sleeper.fireNext()
        try await waitUntil { fetcher.callCount == 4 && !store.isAnyLoading }
        #expect(store.records["pin_auth"]?.failure == nil)
        #expect(store.records["pin_net"]?.failure == nil)
        #expect(store.records["pin_auth"]?.response != nil)
    }

    @Test func menuBarHidesUnavailableFailedAndEmptyAccounts() {
        let provider = makeProvider(id: "p", driver: "codex")
        let record = UsageRecord(
            authMode: .vendorCli, fetchedAt: Date(), response: makeResponse(), failure: nil, loading: false
        )
        func visible(_ instance: VPProviderInstance, _ value: UsageRecord?) -> Bool {
            var records: [String: UsageRecord] = [:]
            records[instance.id] = value
            return !MenuBarQuota.available(providers: [instance], records: records).isEmpty
        }

        #expect(!visible(provider, nil))
        for state in [VPProviderSetupState.notLoggedIn, .error, .notInstalled, .unsupported] {
            #expect(!visible(makeProvider(id: provider.id, driver: provider.driver, state: state), record))
        }
        #expect(!visible(makeProvider(id: provider.id, driver: provider.driver, accountUsage: false), record))
        #expect(!visible(makeProvider(id: provider.id, driver: provider.driver, synthetic: true), record))
        #expect(!visible(makeProvider(id: provider.id, driver: provider.driver, authMode: .apiKey), record))

        var pending = record
        pending.loading = true
        pending.response = nil
        #expect(!visible(provider, pending))
        var empty = record
        empty.response = .with { $0.account.plan = "plus" }
        #expect(!visible(provider, empty))
        for failure in [UsageFailure.notLoggedIn, .failed] {
            var failed = record
            failed.failure = failure
            #expect(!visible(provider, failed))
        }
    }

    @Test func menuBarKeepsReportedZeroValuesAndRefreshesWithoutFlicker() {
        let providers = ["exhausted", "zero", "reset"].map { makeProvider(id: $0, driver: "codex") }
        func snapshot(_ account: VPAccountInfo) -> UsageRecord {
            UsageRecord(authMode: .vendorCli, fetchedAt: Date(), response: .with { $0.account = account },
                        failure: nil, loading: true)
        }
        let records: [String: UsageRecord] = [
            "exhausted": snapshot(.with { $0.usage = [.with { $0.usedPercent = 100 }] }),
            "zero": snapshot(.with { $0.credits.amount = "0" }),
            "reset": snapshot(.with { $0.resetCredits.availableCount = 1 }),
        ]
        let quotas = MenuBarQuota.available(providers: providers, records: records)
        #expect(quotas.map(\.id) == providers.map(\.id))
    }

    @Test func menuBarPreservesEveryInstanceAndWindowInDisplayOrder() {
        let providers = (1...300).map { makeProvider(id: "p\($0)", driver: "codex") }
        let response = VPProviderUsageResponse.with {
            $0.account.usage = (1...6).map { number in .with { $0.scope = "pool-\(number)" } }
        }
        let record = UsageRecord(authMode: .vendorCli, fetchedAt: Date(), response: response,
                                 failure: nil, loading: false)
        let records = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, record) })
        let quotas = MenuBarQuota.available(providers: providers, records: records)
        #expect(quotas.map(\.id) == providers.map(\.id))
        #expect(quotas.allSatisfy { $0.account.usage == response.account.usage })
    }

    @Test func menuBarOtherAccountFilteringExcludesSyntheticNotInstalledAndUnsupported() {
        let readyUsage = makeProvider(id: "p1", driver: "codex", state: .ready, accountUsage: true)
        let readyNoUsage = makeProvider(id: "p2", driver: "pi", state: .ready, accountUsage: false)
        let notLoggedIn = makeProvider(id: "p3", driver: "claude", state: .notLoggedIn, accountUsage: true)
        let errorState = makeProvider(id: "p4", driver: "kimi", state: .error, accountUsage: true)
        let notInstalled = makeProvider(id: "p5", driver: "grok", state: .notInstalled, accountUsage: true)
        let unsupported = makeProvider(id: "p6", driver: "zcode", state: .unsupported, accountUsage: false)
        let synthetic = makeProvider(id: "p7", driver: "replay", state: .ready, accountUsage: true, synthetic: true)

        #expect(!readyUsage.isMenuBarOtherAccount)
        #expect(readyNoUsage.isMenuBarOtherAccount)
        #expect(notLoggedIn.isMenuBarOtherAccount)
        #expect(errorState.isMenuBarOtherAccount)
        #expect(!notInstalled.isMenuBarOtherAccount)
        #expect(!unsupported.isMenuBarOtherAccount)
        #expect(!synthetic.isMenuBarOtherAccount)
    }

    @Test func accountUsageOverviewBuildsHealthCountsAndAllExhaustedCorrectly() {
        let now = Date(timeIntervalSince1970: 2_000)
        let pExhausted = makeProvider(id: "p_exhausted", driver: "codex")
        let pLow = makeProvider(id: "p_low", driver: "claude")
        let pPastReset = makeProvider(id: "p_past", driver: "kimi")
        let pError = makeProvider(id: "p_error", driver: "grok")
        let pOther = makeProvider(id: "p_other", driver: "pi", state: .notLoggedIn, accountUsage: false)
        let pNotInstalled = makeProvider(id: "p_missing", driver: "zcode", state: .notInstalled)

        let records: [String: UsageRecord] = [
            "p_exhausted": UsageRecord(
                authMode: .vendorCli,
                fetchedAt: now,
                response: VPProviderUsageResponse.with {
                    $0.account = .with {
                        $0.usage = [.with {
                            $0.usedPercent = 100
                            $0.preciseUsedPercent = 100.0
                        }]
                    }
                },
                failure: nil,
                loading: false
            ),
            "p_low": UsageRecord(
                authMode: .vendorCli,
                fetchedAt: now,
                response: VPProviderUsageResponse.with {
                    $0.account = .with {
                        $0.usage = [.with {
                            $0.usedPercent = 85
                            $0.preciseUsedPercent = 85.5
                            $0.resetsAtMs = 3_000_000
                        }]
                    }
                },
                failure: nil,
                loading: false
            ),
            "p_past": UsageRecord(
                authMode: .vendorCli,
                fetchedAt: now,
                response: VPProviderUsageResponse.with {
                    $0.account = .with {
                        $0.usage = [.with {
                            $0.usedPercent = 20
                            $0.resetsAtMs = 1_500_000
                        }]
                    }
                },
                failure: nil,
                loading: false
            ),
            "p_error": UsageRecord(
                authMode: .vendorCli,
                fetchedAt: now,
                response: nil,
                failure: .failed,
                loading: false
            ),
        ]

        let overview = AccountUsageOverview.build(
            providers: [pExhausted, pLow, pPastReset, pError, pOther, pNotInstalled],
            records: records,
            now: now
        )

        #expect(overview.activeCount == 4)
        #expect(overview.otherAccountCount == 1)
        #expect(overview.exhaustedCount == 1)
        #expect(overview.lowCount == 1)
        #expect(overview.attentionCount == 2)
        #expect(overview.errorCount == 1)
        #expect(overview.pastResetCount == 1)
        #expect(overview.lowestRemaining == 0)
        #expect(overview.allExhausted == false)

        let allExhaustedOverview = AccountUsageOverview.build(
            providers: [pExhausted, pError],
            records: records,
            now: now
        )
        #expect(allExhaustedOverview.allExhausted == true)
        #expect(allExhaustedOverview.lowestRemaining == 0)

        let emptyOverview = AccountUsageOverview.build(
            providers: [pOther],
            records: [:],
            now: now
        )
        #expect(emptyOverview.activeCount == 0)
        #expect(emptyOverview.otherAccountCount == 1)
        #expect(emptyOverview.allExhausted == false)
        #expect(emptyOverview.lowestRemaining == nil)
    }

    @Test func accountUsageOverviewExcludesNotLoggedInFailureFromActiveAndErrorCounts() {
        let now = Date(timeIntervalSince1970: 2_000)
        let pHealthy = makeProvider(id: "p_ok", driver: "codex")
        let pNotLoggedIn = makeProvider(id: "p_unauth", driver: "claude")
        let pFailed = makeProvider(id: "p_fail", driver: "grok")

        let records: [String: UsageRecord] = [
            "p_ok": UsageRecord(
                authMode: .vendorCli,
                fetchedAt: now,
                response: makeResponse(usedPercent: 20),
                failure: nil,
                loading: false
            ),
            "p_unauth": UsageRecord(
                authMode: .vendorCli,
                fetchedAt: now,
                response: nil,
                failure: .notLoggedIn,
                loading: false
            ),
            "p_fail": UsageRecord(
                authMode: .vendorCli,
                fetchedAt: now,
                response: nil,
                failure: .failed,
                loading: false
            ),
        ]

        let overview = AccountUsageOverview.build(
            providers: [pHealthy, pNotLoggedIn, pFailed],
            records: records,
            now: now
        )

        #expect(overview.activeCount == 2)
        #expect(overview.errorCount == 1)
    }

    @Test func refreshingNotLoggedInRecordPreservesFailureUntilSuccess() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let sleeper = TestSleeper()
        let fetcher = TestFetcher()

        let store = UsageStore(
            refreshInterval: 300,
            now: { clock.now },
            sleep: { try await sleeper.sleep($0) }
        )
        defer { store.detach() }

        let provider = makeProvider(id: "pin_unauth", driver: "codex")
        fetcher.errorsByID["pin_unauth"] = VPRemoteError(code: VPErrorCode.providerNotLoggedIn)

        store.sync(providers: [provider], fetcher: fetcher.fetch)
        try await waitUntil { fetcher.callCount == 1 && !store.isAnyLoading }
        #expect(store.records["pin_unauth"]?.failure == .notLoggedIn)

        fetcher.errorsByID.removeAll()
        fetcher.holdNext = true
        clock.advance(by: 60)
        store.refreshAll([provider])

        try await waitUntil { fetcher.callCount == 2 && store.records["pin_unauth"]?.loading == true }
        #expect(store.records["pin_unauth"]?.failure == .notLoggedIn)

        fetcher.completeHeld(with: makeResponse(usedPercent: 25, checkedAtMs: 2_000_000))
        try await waitUntil { store.records["pin_unauth"]?.loading == false }
        #expect(store.records["pin_unauth"]?.failure == nil)
        #expect(store.records["pin_unauth"]?.response?.account.usage.first?.usedPercent == 25)
    }

    // MARK: - Helpers

    private func makeProvider(
        id: String,
        driver: String,
        state: VPProviderSetupState = .ready,
        accountUsage: Bool = true,
        synthetic: Bool = false,
        authMode: VPAuthMode = .vendorCli,
        checkedAtMs: Int64 = 0
    ) -> VPProviderInstance {
        VPProviderInstance.with {
            $0.id = id
            $0.driver = driver
            $0.state = state
            $0.authMode = authMode
            $0.checkedAtMs = checkedAtMs
            $0.capabilities = .with {
                $0.accountUsage = accountUsage
                $0.isSynthetic = synthetic
            }
        }
    }

    private func makeResponse(usedPercent: UInt32 = 10, checkedAtMs: Int64 = 1_000_000) -> VPProviderUsageResponse {
        VPProviderUsageResponse.with {
            $0.checkedAtMs = checkedAtMs
            $0.account = .with {
                $0.usage = [.with {
                    $0.usedPercent = usedPercent
                    $0.windowMinutes = 10_080
                }]
            }
        }
    }
}

private final class TestClock: Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(_ start: Date) {
        self.state = OSAllocatedUnfairLock(initialState: start)
    }

    var now: Date {
        state.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        state.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class TestSleeper: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var delays: [TimeInterval] = []
        var waiters: [Waiter] = []
        var cancelledCount: Int = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var requestedDelays: [TimeInterval] {
        state.withLock { $0.delays }
    }

    var pendingCount: Int {
        state.withLock { $0.waiters.count }
    }

    var cancelledCount: Int {
        state.withLock { $0.cancelledCount }
    }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock {
                    $0.delays.append(seconds)
                    $0.waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let idx = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                state.cancelledCount += 1
                return state.waiters.remove(at: idx).continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func fireNext() {
        let waiter = state.withLock { state -> Waiter? in
            guard !state.waiters.isEmpty else { return nil }
            return state.waiters.removeFirst()
        }
        waiter?.continuation.resume()
    }
}

@MainActor
private final class TestFetcher {
    var calls: [String] = []
    var errorsByID: [String: any Error] = [:]
    var holdNext = false
    private var heldContinuations: [CheckedContinuation<VPProviderUsageResponse, any Error>] = []

    var callCount: Int { calls.count }

    var fetch: UsageStore.Fetcher {
        { [weak self] instanceID in
            guard let self else { throw CancellationError() }
            return try await self.perform(instanceID)
        }
    }

    private func perform(_ instanceID: String) async throws -> VPProviderUsageResponse {
        calls.append(instanceID)
        if holdNext {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    heldContinuations.append(continuation)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let continuations = self.heldContinuations
                    self.heldContinuations.removeAll()
                    for cont in continuations {
                        cont.resume(throwing: CancellationError())
                    }
                }
            }
        }
        if let error = errorsByID[instanceID] {
            throw error
        }
        return VPProviderUsageResponse.with {
            $0.checkedAtMs = 1_000_000
            $0.account = .with {
                $0.usage = [.with {
                    $0.usedPercent = 15
                    $0.windowMinutes = 10_080
                }]
            }
        }
    }

    func completeHeld(with response: VPProviderUsageResponse) {
        let continuations = heldContinuations
        heldContinuations.removeAll()
        for cont in continuations {
            cont.resume(returning: response)
        }
    }
}
