import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders

/// One-shot model-catalog harvests for agents whose catalog exists only inside
/// a session (ACP, zcode): a short-lived scratch session reads it and closes
/// (see `ProviderDriver.harvestCatalog`). Periodic probes stay passive (PRV-06); harvesting
/// is a lifecycle action and fires only when
///   - an instance becomes runnable with no catalog yet (install, login — ONB-04),
///   - the user explicitly reloads one agent's catalog, or
///   - the CLI version changed (updates refresh the catalog — ONB-06).
/// Failures are throttled per host run so a signed-out or broken CLI is not
/// spawned on every probe.
actor CatalogHarvester {
    struct Hooks: Sendable {
        var instance: @Sendable (InstanceID) async -> InstanceRecord?
        var commit: @Sendable (InstanceRecord) async -> Void
        var environment: @Sendable (InstanceRecord) async throws -> [String: String]
        var observer: any ProcessObserver
    }

    /// Hard failures (spawn, protocol, sign-in) are not retried within this
    /// interval in one host run.
    static let retryInterval: TimeInterval = 20 * 60
    /// An empty catalog without an error is the agent's upstream being thin,
    /// not a local failure (grok's server-side list went empty for a signed-in
    /// account, 2026-12-12): retry sooner so a recovering upstream is picked up.
    static let emptyRetryInterval: TimeInterval = 5 * 60

    private let hooks: Hooks
    private let drivers: DriverRegistry
    private let scratchRoot: String
    private let retryInterval: TimeInterval
    private let emptyRetryInterval: TimeInterval
    private var attempts: [InstanceID: (date: Date, hard: Bool)] = [:]
    private var inFlight: [InstanceID: Task<DomainError?, Never>] = [:]
    private var afterSetupTasks: [InstanceID: Task<InstanceRecord, Never>] = [:]
    private var stopped = false
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "catalog-harvest")

    init(hooks: Hooks, drivers: DriverRegistry, scratchRoot: String,
         retryInterval: TimeInterval = CatalogHarvester.retryInterval, emptyRetryInterval: TimeInterval = CatalogHarvester.emptyRetryInterval) {
        self.hooks = hooks
        self.drivers = drivers
        self.scratchRoot = scratchRoot
        self.retryInterval = retryInterval
        self.emptyRetryInterval = emptyRetryInterval
    }

    /// Considers one freshly probed instance record. Cheap and non-blocking:
    /// the harvest itself runs in a detached task.
    nonisolated func consider(updated: InstanceRecord, previous: InstanceRecord?) {
        Task.detached { await self.evaluate(updated: updated, previous: previous) }
    }

    private func evaluate(updated: InstanceRecord, previous: InstanceRecord?) {
        guard !stopped, updated.state.isRunnable, inFlight[updated.id] == nil,
              let driver = drivers[updated.driver], driver.descriptor.supportsCatalogHarvest else { return }
        let becameRunnable = previous?.state.isRunnable == false
        let versionChanged = updated.version != nil && previous?.version != nil && updated.version != previous?.version
        let accountRouteChanged = (previous?.capabilities.accountLoginTargets ?? [:]) != updated.capabilities.accountLoginTargets
            || (previous?.state == .loggingIn && !updated.capabilities.accountLoginTargets.isEmpty)
        let needsSlashCommands = updated.slashCommands.isEmpty && driver.descriptor.harvestsSlashCommands
        guard updated.models.isEmpty || versionChanged || accountRouteChanged || needsSlashCommands else { return }
        if becameRunnable || versionChanged || accountRouteChanged {
            attempts[updated.id] = nil
        } else if let last = attempts[updated.id] {
            let interval = last.hard ? retryInterval : emptyRetryInterval
            if Date().timeIntervalSince(last.date) < interval { return }
        }
        _ = start(updated.id, driver: driver, reuseOptions: !versionChanged && !accountRouteChanged && !becameRunnable)
    }

    /// An explicit refresh waits for the committed catalog, sharing any
    /// existing harvest. Passive probes never force a fresh scratch session.
    func refresh(_ id: InstanceID) async throws {
        guard !stopped else { throw DomainError(VPErrorCode.hostShuttingDown) }
        guard let record = await hooks.instance(id) else { throw DomainError(VPErrorCode.providerNotFound) }
        guard record.state.isRunnable, let driver = drivers[record.driver], driver.descriptor.supportsCatalogHarvest else {
            throw record.error ?? DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        attempts[id] = nil
        if let error = await start(id, driver: driver).value { throw error }
    }

    func forget(_ id: InstanceID) async {
        attempts[id] = nil
        if let task = inFlight.removeValue(forKey: id) {
            task.cancel()
            _ = await task.value
        }
        if let task = afterSetupTasks.removeValue(forKey: id) {
            task.cancel()
            _ = await task.value
        }
        let workspace = (scratchRoot as NSString).appendingPathComponent("catalog-harvest/" + id.rawValue)
        try? FileManager.default.removeItem(atPath: workspace)
    }

    func stop() async {
        stopped = true
        let running = Array(inFlight.values)
        let after = Array(afterSetupTasks.values)
        for task in running { task.cancel() }
        for task in after { task.cancel() }
        for task in running { _ = await task.value }
        for task in after { _ = await task.value }
        inFlight.removeAll()
        afterSetupTasks.removeAll()
    }

    private func start(_ id: InstanceID, driver: any ProviderDriver, reuseOptions: Bool = true) -> Task<DomainError?, Never> {
        if let task = inFlight[id] { return task }
        attempts[id] = (Date(), hard: true)
        let task = Task { await run(id, driver: driver, reuseOptions: reuseOptions) }
        inFlight[id] = task
        return task
    }

    /// A login can unblock queued turns immediately. Publish the new account
    /// and its actual routes together, before the engine can start those turns.
    /// Explicit changes through the native terminal also bypass the cooldown.
    func afterSetup(_ record: InstanceRecord) async -> InstanceRecord {
        guard !stopped, record.state.isRunnable, let driver = drivers[record.driver], driver.descriptor.supportsCatalogHarvest else { return record }
        attempts[record.id] = nil
        if let task = inFlight[record.id] { _ = await task.value }
        guard !stopped else { return record }
        afterSetupTasks[record.id]?.cancel()
        let task = Task<InstanceRecord, Never> {
            let result = await collect(record, driver: driver)
            var updated = record
            updated.models = result.models
            updated.slashCommands = result.slashCommands
            if let error = result.error {
                updated.state = error.code == VPErrorCode.providerNotLoggedIn ? .notLoggedIn : .error
                updated.error = error
            }
            return updated
        }
        afterSetupTasks[record.id] = task
        let updated = await task.value
        if afterSetupTasks[record.id] == task {
            afterSetupTasks[record.id] = nil
        }
        return updated
    }

    private func collect(_ record: InstanceRecord, driver: any ProviderDriver,
                         onPreliminary: (@Sendable (HarvestResult) async -> Void)? = nil) async -> HarvestResult {
        let workspace = (scratchRoot as NSString).appendingPathComponent("catalog-harvest/" + record.id.rawValue)
        do {
            try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
            let env = try await hooks.environment(record)
            let context = HarvestContext(instanceID: record.id, environment: env, executablePath: record.executablePath,
                                         workspacePath: workspace, processObserver: hooks.observer,
                                         onPreliminary: onPreliminary)
            return await driver.harvestCatalog(context)
        } catch let error as DomainError { return HarvestResult(models: [], error: error) }
        catch { return HarvestResult(models: [], error: DomainError(VPErrorCode.isolationFailed)) }
    }

    private static func merge(_ result: HarvestResult, into fresh: inout InstanceRecord, reuseOptions: Bool) {
        if !result.models.isEmpty {
            let previous = fresh.models
            fresh.models = result.models
            if reuseOptions, result.partialModelOptions {
                let known = Dictionary(previous.filter(\.effortOptionsKnown).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for index in fresh.models.indices where !fresh.models[index].effortOptionsKnown {
                    guard let prior = known[fresh.models[index].id] else { continue }
                    fresh.models[index].efforts = prior.efforts
                    fresh.models[index].defaultEffort = prior.defaultEffort
                    fresh.models[index].effortOptionsKnown = true
                }
            }
        }
        if !result.slashCommands.isEmpty {
            fresh.slashCommands = result.slashCommands
        }
    }

    private func commitPreliminary(_ result: HarvestResult, matching record: InstanceRecord, reuseOptions: Bool) async {
        guard !stopped, !Task.isCancelled, !result.models.isEmpty || !result.slashCommands.isEmpty else { return }
        guard var fresh = await hooks.instance(record.id), fresh.state.isRunnable, fresh.driver == record.driver,
              fresh.version == record.version, fresh.executablePath == record.executablePath,
              fresh.environmentRevision == record.environmentRevision else {
            return
        }
        Self.merge(result, into: &fresh, reuseOptions: reuseOptions)
        await hooks.commit(fresh)
        log.info("harvest \(record.id.rawValue, privacy: .public) preliminary: \(result.models.count, privacy: .public) models, \(result.slashCommands.count, privacy: .public) commands")
    }

    private func run(_ id: InstanceID, driver: any ProviderDriver, reuseOptions: Bool) async -> DomainError? {
        defer { inFlight[id] = nil }
        guard let record = await hooks.instance(id), record.state.isRunnable else { return DomainError(VPErrorCode.providerNotFound) }
        let result = await collect(record, driver: driver, onPreliminary: { [weak self] preliminary in
            await self?.commitPreliminary(preliminary, matching: record, reuseOptions: reuseOptions)
        })
        guard !stopped, !Task.isCancelled else { return nil }
        guard var fresh = await hooks.instance(id), fresh.state.isRunnable, fresh.driver == record.driver,
              fresh.version == record.version, fresh.executablePath == record.executablePath,
              fresh.environmentRevision == record.environmentRevision else {
            return DomainError(VPErrorCode.providerNotFound)
        }
        if let error = result.error, error.code == VPErrorCode.providerNotLoggedIn {
            // The honest login state these agents only show when a session opens:
            // better on the card now than after the user's first turn fails.
            fresh.state = .notLoggedIn
            fresh.error = error
            fresh.models = []
            fresh.slashCommands = []
            attempts[id] = nil
            await hooks.commit(fresh)
            log.info("harvest \(id.rawValue, privacy: .public): not logged in")
        } else if !result.models.isEmpty || !result.slashCommands.isEmpty {
            Self.merge(result, into: &fresh, reuseOptions: reuseOptions)
            if !result.models.isEmpty && (!driver.descriptor.harvestsSlashCommands || !result.slashCommands.isEmpty) {
                attempts[id] = nil
            } else {
                attempts[id] = (Date(), hard: result.error != nil)
            }
            await hooks.commit(fresh)
            log.info("harvest \(id.rawValue, privacy: .public): \(result.models.count, privacy: .public) models, \(result.slashCommands.count, privacy: .public) commands")
        } else {
            attempts[id] = (Date(), hard: result.error != nil)
            log.info("harvest \(id.rawValue, privacy: .public) failed: \(result.error?.code ?? "empty catalog", privacy: .public)")
            return result.error ?? DomainError(VPErrorCode.providerModelUnavailable, ["driver": record.driver])
        }
        return result.error
    }
}
