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
    var descriptor: DriverDescriptor { DriverDescriptor(supportsCatalogHarvest: true, harvestsSlashCommands: harvestsSlashCommands) }
    let result: HarvestResult
    let initialModels: [ModelInfo]
    let harvests = OSAllocatedUnfairLock(initialState: [HarvestContext]())

    init(result: HarvestResult, initialModels: [ModelInfo] = [], harvestsSlashCommands: Bool = false) {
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
        return result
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
