import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
@testable import VeilHostServices

/// When the harvester fires and what it commits (PRV-06 caveat: probes stay
/// passive; the harvest is the one-off lifecycle action behind ONB-04/ONB-06).
@Suite struct CatalogHarvestTests {
    @Test func sessionOnlyAuthenticationProfiles() {
        #expect(ACPDriver(.antigravity).descriptor.requiresSessionForLogin)
        #expect(ACPDriver(.kimi).descriptor.requiresSessionForLogin)
        #expect(!ACPDriver(.kiro).descriptor.requiresSessionForLogin)
        #expect(!ACPDriver(.devin).descriptor.requiresSessionForLogin)
        #expect(!ACPDriver(.grok).descriptor.requiresSessionForLogin)
    }

    @Test(arguments: [true, false])
    func sessionLoginInvalidatesCachedCatalogAndResistsPassiveProbe(startup: Bool) async throws {
        let fixture = Fixture()
        let driver = FakeHarvestingDriver(result: HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotLoggedIn)),
                                          sessionOnly: true)
        let host = try await VeilHost.start(fixture.configuration(others: [driver]))
        defer { Task { await host.shutdown() } }
        var cached = try #require(await host.context.processor.read { $0.instances.values.first { $0.driver == driver.kind } })
        cached.state = .ready
        cached.models = [ModelInfo(id: "old")]
        cached.checkedAt = Date()
        try await host.context.processor.submit(.updateInstances([cached]))
        let client = try await fixture.client()
        defer { client.close() }
        let id = cached.id.rawValue
        let request = VPProviderRefreshRequest.with { $0.instanceID = id }
        if startup {
            try await host.context.probe(startup: true)
        } else {
            let _: VPProviderListResponse = try await client.call(.providerRefresh, request)
        }
        let passive: VPProviderListResponse = try await client.call(.providerRefresh, VPProviderRefreshRequest())
        let agent = try #require(passive.providers.first { $0.id == id })
        #expect(agent.state == .notLoggedIn)
        #expect(agent.models.isEmpty)
        #expect(agent.error.code == VPErrorCode.providerNotLoggedIn)
        #expect(driver.harvests.withLock { $0.count } == 1)
        driver.replacement.withLock { $0 = HarvestResult(models: [.init(id: "new")]) }
        let recovered: VPProviderListResponse = try await client.call(.providerRefresh, request)
        let fresh = try #require(recovered.providers.first { $0.id == id })
        #expect(fresh.state == .ready)
        #expect(fresh.models.map(\.id) == ["new"])
        #expect(!fresh.hasError)
    }

    @Test func coldStartDoesNotPublishCachedLoginBeforeSessionVerdict() async throws {
        let fixture = Fixture()
        let driver = FakeHarvestingDriver(result: HarvestResult(models: []), sessionOnly: true)
        var config = fixture.configuration(others: [driver])
        let original = try await VeilHost.start(config)
        var old = try #require(await original.context.processor.read { $0.instances.values.first { $0.driver == driver.kind } })
        old.state = .ready
        old.models = [ModelInfo(id: "stale")]
        try await original.context.processor.submit(.updateInstances([old]))
        await original.shutdown()

        config.probeOnStart = true
        let restarted = try await VeilHost.start(config)
        defer { Task { await restarted.shutdown() } }
        let id = old.id
        let initial = try #require(await restarted.context.processor.read { $0.instances[id] })
        #expect(!initial.state.isRunnable && initial.models.isEmpty)
        for _ in 0..<200 {
            if await restarted.context.processor.read({ $0.instances[id]?.state != .checking }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let final = try #require(await restarted.context.processor.read { $0.instances[id] })
        #expect(final.state == .error && final.error?.code == VPErrorCode.providerModelUnavailable)
        #expect(final.models.isEmpty)
    }

    @Test func onlyANamedExplicitRequestHarvestsAnExistingCatalogOverVP() async throws {
        let fixture = Fixture()
        let driver = FakeHarvestingDriver(result: HarvestResult(models: [.init(id: "b/shared", providerID: "b", providerName: "Second")]),
                                          initialModels: [.init(id: "a/shared", providerID: "a", providerName: "First")])
        let host = try await fixture.start(others: [driver])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        let list: VPProviderListResponse = try await client.call(.providerRefresh, VPProviderRefreshRequest())
        let agent = try #require(list.providers.first { $0.driver == driver.kind })
        #expect(agent.models.map(\.providerName) == ["First"])
        #expect(driver.harvests.withLock { $0.isEmpty })
        var request = VPProviderRefreshRequest.with { $0.refreshModelCatalog = true }
        do {
            let _: VPProviderListResponse = try await client.call(.providerRefresh, request)
            Issue.record("An unnamed request must never open scratch sessions for all agents")
        } catch let error as VPRemoteError {
            #expect(error.error.code == VPErrorCode.invalidArgument)
        }
        request.instanceID = agent.id
        let refreshed: VPProviderListResponse = try await client.call(.providerRefresh, request)
        #expect(refreshed.providers.first { $0.id == agent.id }?.models.map(\.providerName) == ["Second"])
        #expect(driver.harvests.withLock { $0.count } == 1)
    }

    @Test func harvestFiresForRunnableInstancesWithoutACatalog() async throws {
        let fixture = CatalogFixture(result: HarvestResult(models: [ModelInfo(id: "m1", displayName: "M1", isDefault: true)]))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: record, previous: nil)
        #expect(await fixture.harvestCount() == 1)
        #expect(await fixture.committed()?.models.map(\.id) == ["m1"])
        // A stable runnable instance keeps its catalog: no second harvest.
        harvester.consider(updated: await fixture.committed() ?? record, previous: record)
        #expect(await fixture.stillHarvests(1))
    }

    @Test func harvestDoesNotFireForInstancesThatCannotRun() async throws {
        let fixture = CatalogFixture(result: HarvestResult(models: [ModelInfo(id: "m1")]))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .notLoggedIn, capabilities: Capabilities(), models: [])
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: record, previous: nil)
        #expect(await fixture.stillHarvests(0))
    }

    @Test func harvestRefreshesTheCatalogWhenTheVersionChanges() async throws {
        let fixture = CatalogFixture(result: HarvestResult(models: [ModelInfo(id: "m2")]))
        let previous = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(),
                                      models: [ModelInfo(id: "m1")], version: "1.0.0")
        var mutated = previous
        mutated.version = "1.1.0"
        let updated = mutated
        fixture.instances.withLock { $0[updated.id] = updated }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: updated, previous: previous)
        #expect(await fixture.harvestCount() == 1)
        #expect(await fixture.committed()?.models.map(\.id) == ["m2"])
    }

    @Test func harvestKeepsTheCatalogWhenTheVersionIsUnchanged() async throws {
        let fixture = CatalogFixture(result: HarvestResult(models: [ModelInfo(id: "m2")]))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(),
                                    models: [ModelInfo(id: "m1")], version: "1.0.0")
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: record, previous: record)
        #expect(await fixture.stillHarvests(0))
    }

    @Test func setupReturnsTheNewModelsBeforePublishingReady() async {
        let new = ModelInfo(id: "new/model", providerID: "new")
        let fixture = CatalogFixture(result: HarvestResult(models: [new]))
        let record = InstanceRecord(id: .make(), driver: "fake", authMode: .vendorCLI, state: .ready,
                                    capabilities: Capabilities(), models: [ModelInfo(id: "prior/model")])
        let updated = await fixture.makeHarvester().afterSetup(record)
        #expect(updated.models == [new])
        #expect(updated.state == .ready)
        #expect(fixture.instances.withLock { $0.isEmpty })
        let absent = CatalogFixture(result: HarvestResult(models: [], error: DomainError(VPErrorCode.providerNotLoggedIn)))
        let signedOut = await absent.makeHarvester().afterSetup(record)
        #expect(signedOut.models.isEmpty && signedOut.state == .notLoggedIn)
    }

    @Test func userRefreshReplacesAStableCatalogAndWaitsForCommit() async throws {
        let new = ModelInfo(id: "two/m", providerID: "two", providerName: "Two")
        let fixture = CatalogFixture(result: HarvestResult(models: [new]))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready,
                                    capabilities: Capabilities(), models: [ModelInfo(id: "one/m")], version: "1")
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        try await harvester.refresh(record.id)
        #expect(fixture.instances.withLock { $0[record.id]?.models } == [new])
        #expect(await fixture.harvestCount() == 1)
    }

    @Test func partialRefreshKeepsKnownLevelsOnlyForUnconfirmedModelsOfTheSameVersion() async throws {
        var explicitEmpty = ModelInfo(id: "b")
        explicitEmpty.effortOptionsKnown = true
        let partial = [ModelInfo(id: "a", displayName: "Renamed"), explicitEmpty]
        let fixture = CatalogFixture(result: HarvestResult(models: partial, partialModelOptions: true))
        let previous = InstanceRecord(id: .make(), driver: "fake", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(),
                                      models: ["a", "b", "gone"].map { ModelInfo(id: $0, efforts: ["low", "high"], defaultEffort: "high") },
                                      version: "1")
        fixture.instances.withLock { $0[previous.id] = previous }
        let harvester = fixture.makeHarvester()
        try await harvester.refresh(previous.id)
        let merged = try #require(fixture.instances.withLock { $0[previous.id]?.models })
        #expect(merged.map(\.id) == ["a", "b"])
        #expect(merged[0].displayName == "Renamed" && merged[0].defaultEffort == "high")
        #expect(merged[1].efforts.isEmpty)
        var next = previous
        next.version = "2"
        let update = next
        fixture.instances.withLock { $0[previous.id] = update }
        harvester.consider(updated: update, previous: previous)
        #expect(await fixture.harvestCount(atLeast: 2) == 2)
        #expect(await fixture.committed(atLeast: 2)?.models == partial)
    }

    @Test func failedRefreshKeepsTheLastGoodCatalog() async throws {
        let error = DomainError(VPErrorCode.providerProcessExited)
        let fixture = CatalogFixture(result: HarvestResult(models: [], error: error))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready,
                                    capabilities: Capabilities(), models: [ModelInfo(id: "one/m")])
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        await #expect(throws: error) { try await harvester.refresh(record.id) }
        #expect(fixture.instances.withLock { $0[record.id]?.models } == record.models)
    }

    @Test func signedOutHarvestMarksTheInstance() async throws {
        let failure = DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "fake"])
        let fixture = CatalogFixture(result: HarvestResult(models: [], error: failure))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: record, previous: nil)
        #expect(await fixture.harvestCount() == 1)
        #expect(await fixture.committed()?.state == .notLoggedIn)
        #expect(await fixture.committed()?.error?.code == VPErrorCode.providerNotLoggedIn)
        // Not runnable any more: the failure does not loop.
        harvester.consider(updated: await fixture.committed() ?? record, previous: record)
        #expect(await fixture.stillHarvests(1))
    }

    @Test func failuresAreThrottledWithinOneHostRun() async throws {
        let fixture = CatalogFixture(result: HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": "fake"])))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: record, previous: nil)
        #expect(await fixture.harvestCount() == 1)
        // Same state probed again: throttled. Becoming runnable again is what re-arms it.
        harvester.consider(updated: record, previous: record)
        #expect(await fixture.stillHarvests(1))
        var signedOutMutated = record
        signedOutMutated.state = .notLoggedIn
        let signedOut = signedOutMutated
        harvester.consider(updated: record, previous: signedOut)
        #expect(await fixture.harvestCount(atLeast: 2) == 2)
    }

    @Test func emptyCatalogsRetrySoonerThanHardFailures() async throws {
        // An empty catalog without an error is a thin upstream, not a local
        // failure: it re-arms on the short interval, hard failures on the long one.
        let soft = CatalogFixture(result: HarvestResult(models: []))
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])
        soft.instances.withLock { $0[record.id] = record }
        let harvester = soft.makeHarvester(retryInterval: 60, emptyRetryInterval: 0.3)
        harvester.consider(updated: record, previous: nil)
        #expect(await soft.harvestCount() == 1)
        harvester.consider(updated: record, previous: record)
        #expect(await soft.stillHarvests(1))
        harvester.consider(updated: record, previous: record)
        #expect(await soft.harvestCount(atLeast: 2) == 2)

        let hard = CatalogFixture(result: HarvestResult(models: [], error: DomainError(VPErrorCode.providerProcessExited, ["driver": "fake"])))
        hard.instances.withLock { $0[record.id] = record }
        let hardHarvester = hard.makeHarvester(retryInterval: 60, emptyRetryInterval: 0.3)
        hardHarvester.consider(updated: record, previous: nil)
        #expect(await hard.harvestCount() == 1)
        try? await Task.sleep(for: .milliseconds(400))
        hardHarvester.consider(updated: record, previous: record)
        #expect(await hard.stillHarvests(1))
    }

    @Test func driversWithoutHarvestingAreLeftAlone() async throws {
        let fixture = CatalogFixture(result: nil)
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "plain", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: record, previous: nil)
        #expect(await fixture.stillHarvests(0))
    }

    @Test func harvestFiresWhenModelsExistButSlashCommandsAreMissingAndDriverHarvestsCommands() async throws {
        let commands = [SlashCommandInfo(name: "goal", description: "Run until done", kind: .command)]
        let fixture = CatalogFixture(
            result: HarvestResult(models: [ModelInfo(id: "m1")], slashCommands: commands),
            harvestsSlashCommands: true
        )
        let record = InstanceRecord(id: InstanceID("pin_a"), driver: "fake", authMode: .vendorCLI, state: .ready,
                                    capabilities: Capabilities(), models: [ModelInfo(id: "m1")], slashCommands: [])
        fixture.instances.withLock { $0[record.id] = record }
        let harvester = fixture.makeHarvester()
        harvester.consider(updated: record, previous: nil)
        #expect(await fixture.harvestCount() == 1)
        #expect(await fixture.committed()?.slashCommands == commands)
        harvester.consider(updated: await fixture.committed() ?? record, previous: record)
        #expect(await fixture.stillHarvests(1))
    }

    @Test func preliminaryCatalogCommitsBeforeOptionProbingFinishes() async throws {
        var prelimDefault = ModelInfo(id: "m1", displayName: "M1", isDefault: true, efforts: ["low", "high"], defaultEffort: "low")
        prelimDefault.effortOptionsKnown = true
        var prelimOther = ModelInfo(id: "m2", displayName: "M2")
        prelimOther.effortOptionsKnown = false
        let preliminary = HarvestResult(
            models: [prelimDefault, prelimOther],
            slashCommands: [SlashCommandInfo(name: "compact", description: "Compact", kind: .command)],
            partialModelOptions: true
        )
        var finalOther = ModelInfo(id: "m2", displayName: "M2", efforts: ["medium", "max"], defaultEffort: "max")
        finalOther.effortOptionsKnown = true
        let final = HarvestResult(
            models: [prelimDefault, finalOther],
            slashCommands: [SlashCommandInfo(name: "compact", description: "Compact", kind: .command)],
            partialModelOptions: false
        )

        let gated = GatedHarvestingDriver(preliminary: preliminary, final: final)
        let instances = OSAllocatedUnfairLock(initialState: [InstanceID: InstanceRecord]())
        let commits = OSAllocatedUnfairLock(initialState: [InstanceRecord]())
        let record = InstanceRecord(id: InstanceID("pin_devin"), driver: gated.kind, authMode: .vendorCLI, state: .ready,
                                    capabilities: Capabilities(), models: [], version: "1.0")
        instances.withLock { $0[record.id] = record }
        let harvester = CatalogHarvester(
            hooks: CatalogHarvester.Hooks(
                instance: { id in instances.withLock { $0[id] } },
                commit: { updated in
                    instances.withLock { $0[updated.id] = updated }
                    commits.withLock { $0.append(updated) }
                },
                environment: { _ in [:] },
                observer: NullCatalogObserver()
            ),
            drivers: DriverRegistry([gated]),
            scratchRoot: NSTemporaryDirectory()
        )

        harvester.consider(updated: record, previous: nil)
        #expect(await gated.waitUntilEntered(1))
        var firstCommit: InstanceRecord?
        for _ in 0..<200 {
            if let item = commits.withLock({ $0.first }) { firstCommit = item; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let prelimCommit = try #require(firstCommit)
        #expect(prelimCommit.models.map(\.id) == ["m1", "m2"])
        #expect(prelimCommit.models[1].effortOptionsKnown == false)
        #expect(prelimCommit.slashCommands.map(\.name) == ["compact"])
        #expect(commits.withLock { $0.count } == 1)

        gated.release()
        var secondCommit: InstanceRecord?
        for _ in 0..<200 {
            if let item = commits.withLock({ $0.count >= 2 ? $0[1] : nil }) { secondCommit = item; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let finalCommit = try #require(secondCommit)
        #expect(finalCommit.models[1].effortOptionsKnown == true)
        #expect(finalCommit.models[1].efforts == ["medium", "max"])

        // Manual refresh (`reuseOptions == true`) preserves known options during the preliminary commit.
        var staleM2 = ModelInfo(id: "m2", displayName: "M2", efforts: ["prior-low"], defaultEffort: "prior-low")
        staleM2.effortOptionsKnown = true
        let priorSameVersion = InstanceRecord(id: record.id, driver: gated.kind, authMode: .vendorCLI, state: .ready,
                                              capabilities: Capabilities(), models: [prelimDefault, staleM2], version: "1.0")
        instances.withLock { $0[record.id] = priorSameVersion }
        commits.withLock { $0.removeAll() }
        let refreshTask = Task { try await harvester.refresh(record.id) }
        #expect(await gated.waitUntilEntered(2))
        var refreshPrelim: InstanceRecord?
        for _ in 0..<200 {
            if let item = commits.withLock({ $0.first }) { refreshPrelim = item; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(try #require(refreshPrelim).models[1].efforts == ["prior-low"])
        #expect(try #require(refreshPrelim).models[1].effortOptionsKnown == true)
        gated.release()
        try await refreshTask.value
        #expect(commits.withLock { $0.last?.models[1].efforts } == ["medium", "max"])

        // Version change (`reuseOptions == false`) must not copy stale options into the preliminary commit.
        var next = priorSameVersion
        next.version = "2.0"
        let bumped = next
        instances.withLock { $0[record.id] = bumped }
        commits.withLock { $0.removeAll() }
        harvester.consider(updated: bumped, previous: priorSameVersion)
        #expect(await gated.waitUntilEntered(3))
        var versionPrelim: InstanceRecord?
        for _ in 0..<200 {
            if let item = commits.withLock({ $0.first }) { versionPrelim = item; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(try #require(versionPrelim).models[1].efforts.isEmpty)
        #expect(try #require(versionPrelim).models[1].effortOptionsKnown == false)
        gated.release()
        for _ in 0..<200 {
            if commits.withLock({ $0.count >= 2 }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(commits.withLock { $0.last?.models[1].efforts } == ["medium", "max"])
    }
}

/// Harness: a fake driver with a scripted harvest result, an in-memory
/// instance store, and commit recording. `result == nil` registers a driver
/// without harvesting instead.
final class CatalogFixture: Sendable {
    let driver: any ProviderDriver
    let instances = OSAllocatedUnfairLock(initialState: [InstanceID: InstanceRecord]())
    private let commits = OSAllocatedUnfairLock(initialState: [InstanceRecord]())

    init(result: HarvestResult?, harvestsSlashCommands: Bool = false) {
        driver = result.map { FakeHarvestingDriver(result: $0, harvestsSlashCommands: harvestsSlashCommands) as any ProviderDriver } ?? PlainCatalogDriver()
    }

    private var harvests: OSAllocatedUnfairLock<[HarvestContext]>? {
        (driver as? FakeHarvestingDriver)?.harvests
    }

    func makeHarvester(retryInterval: TimeInterval = CatalogHarvester.retryInterval,
                       emptyRetryInterval: TimeInterval = CatalogHarvester.emptyRetryInterval) -> CatalogHarvester {
        let instances = instances
        let commits = commits
        return CatalogHarvester(hooks: CatalogHarvester.Hooks(
            instance: { id in instances.withLock { $0[id] } },
            commit: { record in
                instances.withLock { $0[record.id] = record }
                commits.withLock { $0.append(record) }
            },
            environment: { _ in [:] },
            observer: NullCatalogObserver()),
            drivers: DriverRegistry([driver]), scratchRoot: NSTemporaryDirectory(),
            retryInterval: retryInterval, emptyRetryInterval: emptyRetryInterval)
    }

    /// The count once at least `atLeast` harvests ran; otherwise after giving it time.
    func harvestCount(atLeast: Int = 1) async -> Int {
        for _ in 0..<200 {
            let count = harvests?.withLock { $0.count } ?? 0
            if count >= atLeast { return count }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return harvests?.withLock { $0.count } ?? 0
    }

    /// Waits, then counts: nothing fired in the meantime must stay visible.
    func stillHarvests(_ expected: Int) async -> Bool {
        try? await Task.sleep(for: .milliseconds(500))
        return (harvests?.withLock { $0.count } ?? 0) == expected
    }

    func committed(atLeast: Int = 1) async -> InstanceRecord? {
        for _ in 0..<200 {
            if let last = commits.withLock({ $0.count >= atLeast ? $0.last : nil }) { return last }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return commits.withLock { $0.last }
    }
}

final class FakeHarvestingDriver: ProviderDriver, @unchecked Sendable {
    let kind = "fake"
    let harvestsSlashCommands: Bool
    let sessionOnly: Bool
    let replacement = OSAllocatedUnfairLock<HarvestResult?>(initialState: nil)
    var descriptor: DriverDescriptor {
        DriverDescriptor(supportsPassiveLoginCheck: !sessionOnly, requiresSessionForLogin: sessionOnly,
                         supportsCatalogHarvest: true, harvestsSlashCommands: harvestsSlashCommands)
    }
    let result: HarvestResult
    let initialModels: [ModelInfo]
    let harvests = OSAllocatedUnfairLock(initialState: [HarvestContext]())

    init(result: HarvestResult, initialModels: [ModelInfo] = [], harvestsSlashCommands: Bool = false, sessionOnly: Bool = false) {
        self.sessionOnly = sessionOnly
        self.result = result
        self.initialModels = initialModels
        self.harvestsSlashCommands = harvestsSlashCommands
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        ProbeResult(state: .ready, capabilities: Capabilities(), models: initialModels)
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        throw ProviderFailure(VPErrorCode.providerNotFound, ["driver": kind])
    }

    func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        harvests.withLock { $0.append(context) }
        return replacement.withLock { $0 } ?? result
    }
}

/// Same shape minus the harvesting conformance: the harvester must not touch it.
final class PlainCatalogDriver: ProviderDriver, @unchecked Sendable {
    let kind = "plain"
    func probe(_ context: ProbeContext) async -> ProbeResult { ProbeResult(state: .ready, capabilities: Capabilities()) }
    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        throw ProviderFailure(VPErrorCode.providerNotFound, ["driver": kind])
    }
}

final class NullCatalogObserver: ProcessObserver {
    func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
    func exited(_ stamp: ProcessStamp) {}
}

final class GatedHarvestingDriver: ProviderDriver, @unchecked Sendable {
    let kind = "gated"
    var descriptor: DriverDescriptor { DriverDescriptor(supportsCatalogHarvest: true, harvestsSlashCommands: true) }
    private let preliminary: HarvestResult
    private let final: HarvestResult
    private struct GateState {
        var entered = 0
        var waiter: CheckedContinuation<Void, Never>?
        var released = false
    }
    private let gate = OSAllocatedUnfairLock(initialState: GateState())

    init(preliminary: HarvestResult, final: HarvestResult) {
        self.preliminary = preliminary
        self.final = final
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        ProbeResult(state: .ready, capabilities: Capabilities())
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        throw ProviderFailure(VPErrorCode.providerNotFound, ["driver": kind])
    }

    func harvestCatalog(_ context: HarvestContext) async -> HarvestResult {
        await context.onPreliminary?(preliminary)
        await withCheckedContinuation { continuation in
            let immediate = gate.withLock { state -> Bool in
                state.entered += 1
                if state.released {
                    state.released = false
                    return true
                }
                state.waiter = continuation
                return false
            }
            if immediate { continuation.resume() }
        }
        return final
    }

    func waitUntilEntered(_ count: Int) async -> Bool {
        for _ in 0..<200 {
            if gate.withLock({ $0.entered >= count }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func release() {
        let waiter = gate.withLock { state -> CheckedContinuation<Void, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.released = true
            return nil
        }
        waiter?.resume()
    }
}
