import Foundation
import GRDB
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilToolchain
import VeilTransport
import VeilWorkspace

extension HostContext {
    // MARK: Calls

    /// Persisted concurrency limits; read at startup into the engine config.
    struct Limits: Codable, Sendable {
        var global: Int
        var perProject: Int
    }

    static let limitsKey = "engine.limits"
    static let replyLanguageKey = "engine.reply_language"

    func settings() async -> VPHostSettings {
        let (config, projects) = await processor.read { ($0.config, $0.projects) }
        let access = browser?.accessStore.modes() ?? .default
        let grants = (browser?.accessStore.allGrants() ?? []).map { record -> VPSurfaceAccessGrant in
            var projectID = ""
            let label: String
            if record.scope.hasPrefix("project:") {
                projectID = String(record.scope.dropFirst("project:".count))
                label = projects[ProjectID(projectID)]?.name ?? projectID
            } else if record.scope.hasPrefix("workspace:") {
                label = String(record.scope.dropFirst("workspace:".count))
            } else {
                label = record.scope
            }
            return .with {
                $0.kind = record.kind.rawValue
                $0.scope = record.scope
                $0.projectID = projectID
                $0.label = label
                $0.grantedAt = record.grantedAt
            }
        }
        let sortedProjects = projects.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.rawValue < $1.id.rawValue : order == .orderedAscending
        }
        let projectOverviews = sortedProjects.map { project -> VPProjectConfigOverview in
            let configPath = ProjectConfig.filePath(projectRoot: project.rootPath)
            let hasFile = FileManager.default.fileExists(atPath: configPath)
            let loaded = ProjectConfig.load(projectRoot: project.rootPath)
            let defaults = VPMap.projectDefaults(loaded?.defaults)
            let browserMode = SurfaceAccessMode(loaded?.browser?.access)
            return .with {
                $0.projectID = project.id.rawValue
                $0.hasConfigFile_p = hasFile
                if let browserMode { $0.browserOverride = Self.vpSurfaceAccess(browserMode) }
                $0.defaultDriver = defaults?.driver ?? ""
                $0.defaultModel = defaults?.model ?? ""
                if let runtimeMode = defaults?.runtimeMode { $0.defaultRuntimeMode = VPMap.mode(runtimeMode) }
                if let workspaceMode = defaults?.workspaceMode {
                    $0.defaultWorkspaceMode = switch workspaceMode {
                    case .main: .main
                    case .worktree: .worktree
                    case .scratch: .scratch
                    }
                }
                $0.worktreeCopyFiles = loaded?.worktree?.copyFiles ?? []
                $0.worktreeCloneDirs = loaded?.worktree?.cloneDirs ?? []
                $0.actionNames = loaded?.actions?.map(\.name) ?? []
            }
        }
        let policy = await power.policy
        let cleanup = (try? store.setting("workspace.cleanup_merged", as: Bool.self)) ?? false
        return .with {
            $0.sleepPolicy = policy
            $0.summaryMode = summaryMode()
            $0.cleanupMergedWorktrees = cleanup
            $0.globalConcurrency = UInt32(config.globalConcurrency)
            $0.perProjectConcurrency = UInt32(config.perProjectConcurrency)
            $0.browserAccess = Self.vpSurfaceAccess(access.browser)
            $0.deviceAccess = Self.vpSurfaceAccess(access.device)
            $0.replyLanguage = Self.vpReplyLanguage(config.replyLanguage)
            $0.surfaceGrants = grants
            $0.projectConfigs = projectOverviews
            $0.browserSettings = vpBrowserSettings()
        }
    }

    static func vpReplyLanguage(_ preference: ReplyLanguagePreference) -> VPReplyLanguage {
        switch preference {
        case .system: .system
        case .zhHans: .zhHans
        case .en: .en
        case .matchUser: .matchUser
        }
    }

    static func replyLanguagePreference(_ language: VPReplyLanguage) -> ReplyLanguagePreference {
        switch language {
        case .zhHans: .zhHans
        case .en: .en
        case .matchUser: .matchUser
        default: .system
        }
    }

    static func vpSurfaceAccess(_ mode: SurfaceAccessMode) -> VPSurfaceAccess {
        switch mode {
        case .ask: .ask
        case .allow: .allow
        case .deny: .deny
        }
    }

    static func surfaceAccessMode(_ mode: VPSurfaceAccess) -> SurfaceAccessMode {
        switch mode {
        case .allow: .allow
        case .deny: .deny
        default: .ask
        }
    }

    /// `diff.read` (§9.4). Resolve checkpoint ranges on the host, never from
    /// agent-reported file events or a client's partial timeline.
    func readDiff(_ request: VPDiffReadRequest) async throws -> VPDiffReadResponse {
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        guard let thread = try store.thread(threadID) else { throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue]) }
        guard case let .ready(path, _, isGit) = thread.workspace else {
            throw DomainError(VPErrorCode.threadWorkspaceNotReady, ["thread": threadID.rawValue])
        }
        guard isGit else { throw DomainError(VPErrorCode.workspaceNotGitRepo, ["path": path]) }
        let baseBranch = try thread.projectID.flatMap { try store.project($0) }?.git?.defaultBranch
        let file = request.path.isEmpty ? nil : request.path

        var turnID: TurnID?
        var allowedPaths: Set<String>?
        let query: DiffQuery
        switch request.source {
        case .thread:
            guard let base = thread.baseCheckpoint else {
                return VPMap.diff(DiffResult(files: [], commits: []), source: .thread, turnID: nil)
            }
            if thread.workspaceMode == .main, let paths = thread.attributedPaths { allowedPaths = Set(paths) }
            if thread.activeTurnID != nil || thread.settlingTurnID != nil {
                query = .revisions(from: base, to: nil)
            } else if let target = thread.lastCheckpoint {
                if target == base {
                    return VPMap.diff(DiffResult(files: [], commits: []), source: .thread, turnID: nil)
                }
                query = .revisions(from: base, to: target)
            } else if let latest = try store.turns(in: threadID).last(where: { $0.checkpointAfter != nil })?.checkpointAfter {
                query = .revisions(from: base, to: latest)
            } else {
                return VPMap.diff(DiffResult(files: [], commits: []), source: .thread, turnID: nil)
            }
        case .turn:
            let turns = try store.turns(in: threadID).filter { $0.checkpointBefore != nil }
            let requested: TurnID? = request.turnID.isEmpty ? nil : try Self.id(request.turnID, "turn_id")
            guard let turn = requested.map({ id in turns.first { $0.id == id } }) ?? turns.last else {
                if requested != nil { throw DomainError(VPErrorCode.invalidArgument, ["field": "turn_id"]) }
                return VPMap.diff(DiffResult(files: [], commits: []), source: .turn, turnID: nil)
            }
            turnID = turn.id
            if thread.workspaceMode == .main, let paths = turn.attributedPaths { allowedPaths = Set(paths) }
            query = .revisions(from: turn.checkpointBefore, to: turn.status.isTerminal ? turn.checkpointAfter : nil)
        case .uncommitted:
            query = .uncommitted
        case .base:
            guard let baseBranch else { throw DomainError(VPErrorCode.workspaceGitFailed, ["step": "merge-base"]) }
            query = .base(branch: baseBranch)
        case .commit:
            query = .commit(request.commit.isEmpty ? nil : request.commit, branch: baseBranch)
        default:
            throw DomainError(VPErrorCode.invalidArgument, ["field": "source"])
        }
        do {
            let result = try await workspace().diff(workspace: path, query, path: file, allowedPaths: allowedPaths)
            var response = VPMap.diff(result, source: request.source, turnID: turnID)
            if request.source == .thread, file == nil, !result.files.isEmpty, let checkpoint = thread.lastCheckpoint,
               thread.delegation?.role.isolated == true, thread.delegation?.returned == true,
               thread.pipeline == nil || thread.pipeline?.status == .completed,
               thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty,
               try store.setting(Self.reviewKey(thread.id), as: String.self) == nil {
                response.delegationCheckpoint = checkpoint
            }
            return response
        } catch let error as GitError {
            throw DomainError(VPErrorCode.workspaceGitFailed, ["step": error.step])
        }
    }

    func idempotent(_ op: VPOperation, commandID: String, body: @escaping @Sendable () async throws -> [UInt8]) async throws -> [UInt8] {
        guard let valid = CommandID(validating: commandID) else {
            throw DomainError(VPErrorCode.protocolMissingCommandID)
        }
        return try await inFlightCalls.run(op: op.rawValue, commandID: valid.rawValue) { [store] in
            if let existing = try store.hostReceipt(op: op.rawValue, commandID: valid.rawValue) {
                return existing
            }
            let encoded = try await body()
            try? store.saveHostReceipt(op: op.rawValue, commandID: valid.rawValue, response: encoded)
            return encoded
        }
    }

    func refreshGuardrails(projectID: ProjectID?) async {
        let globalResult = GuardrailLoader.load(fileAt: GuardrailLoader.globalPath(dataDirectory: dataDirectory))
        let snapshot = await processor.read { state in
            (state.config.globalGuardrails, projectID.flatMap { state.projects[$0] })
        }
        let nextGlobal = globalResult.invalid ? snapshot.0 : globalResult.policy
        var projectUpdates: [ProjectID: GuardrailPolicy?] = [:]
        if let projectID, let project = snapshot.1 {
            let loaded = GuardrailLoader.load(fileAt: GuardrailLoader.projectPath(projectRoot: project.rootPath))
            if !loaded.invalid, loaded.policy != project.guardrails {
                projectUpdates[projectID] = loaded.policy
            }
        }
        guard nextGlobal != snapshot.0 || !projectUpdates.isEmpty else { return }
        _ = try? await processor.submit(.updateGuardrails(global: nextGlobal, projects: projectUpdates))
    }

    /// PRV-09. Reads never change readiness, start a catalog harvest, or write
    /// an old instance record over a concurrent login or model publication.
    func accountUsage(_ id: InstanceID) async throws -> VPProviderUsageResponse {
        guard let record = await processor.read({ $0.instances[id] }), let driver = drivers[record.driver] else {
            throw DomainError(VPErrorCode.providerNotFound)
        }
        guard record.state.isRunnable, record.capabilities.accountUsage else {
            throw record.error ?? DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        try await library.verifyInstallation(record)
        let context = ProbeContext(instanceID: id, environment: try await library.variables(record), executablePath: record.executablePath,
                                   processObserver: observer)
        let account: AccountInfo?
        do {
            account = try await driver.accountUsage(context)
        } catch let failure as ProviderFailure {
            throw failure.error
        } catch {
            // Neither raw RPC errors nor CLI output may reach logs or clients.
            throw DomainError("provider.probe_failed", ["driver": record.driver, "step": "usage"])
        }
        guard let current = await processor.read({ $0.instances[id] }), current.state.isRunnable,
              current.environmentRevision == record.environmentRevision, current.executablePath == record.executablePath else {
            throw DomainError("provider.probe_failed", ["driver": record.driver, "step": "usage"])
        }
        return .with {
            if let account { $0.account = VPMap.account(account) }
            $0.checkedAtMs = VPMap.millis(Date())
        }
    }

    /// Passive probing of every (or selected) agent instances; results update existing instance records.
    func probe(only: InstanceID? = nil, driver: String? = nil, excluding: InstanceID? = nil, startup: Bool = false) async throws {
        _ = try await probeAndCheck(only: only, driver: driver, excluding: excluding, checkUpdates: false, startup: startup)
    }

    func probeAndCheck(only: InstanceID?, driver: String? = nil, excluding: InstanceID? = nil, checkUpdates: Bool, startup: Bool = false) async throws -> [String] {
        let instances = await processor.read { Array($0.instances.values) }.filter {
            (only == nil || $0.id == only) && (driver == nil || $0.driver == driver) && (excluding == nil || $0.id != excluding)
        }
        // Never show a cached green check while revalidating a session-only login.
        // Ordinary background scans remain passive and cannot undo a signed-out verdict.
        let verifyLogin = startup || only != nil
        if only != nil {
            let checking = instances.compactMap { record -> InstanceRecord? in
                guard record.state.isRunnable, drivers[record.driver]?.descriptor.requiresSessionForLogin == true else { return nil }
                var pending = record
                pending.state = .checking
                pending.models = []
                pending.slashCommands = []
                pending.account = nil
                return pending
            }
            if !checking.isEmpty { try await processor.submit(.updateInstances(checking)) }
        }
        let results = await withTaskGroup(of: (InstanceID, ProbeResult)?.self) { group in
            for record in instances {
                guard let driver = drivers[record.driver] else { continue }
                group.addTask {
                    (record.id, await Self.isolatedProbe(driver, record, self.library, observer: self.observer))
                }
            }
            var pairs: [(InstanceID, ProbeResult)] = []
            for await pair in group { if let pair { pairs.append(pair) } }
            return pairs
        }
        guard !results.isEmpty else { return [] }
        let before = Dictionary(instances.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var failures = Set<String>()
        if checkUpdates {
            var targets = Set<AgentReleases.Target>()
            for (id, result) in results {
                guard let kind = before[id]?.driver, ReleaseSource.sources[kind] != nil,
                      result.state != .notInstalled else { continue }
                guard let target = AgentReleases.Target(kind, path: result.executablePath),
                      result.version.flatMap(SemanticVersion.init) != nil,
                      result.state.isRunnable || result.state == .notLoggedIn || result.state == .versionTooLow,
                      target.source.bundleID.map({ AgentReleases.appVersion(result.executablePath, bundleID: $0) != nil }) ?? true
                else { failures.insert(kind); continue }
                targets.insert(target)
            }
            failures.formUnion(await releases.refresh(targets))
        }
        let freshMap = await processor.read { $0.instances }
        var pending: [InstanceRecord] = []
        let updated: [InstanceRecord] = results.compactMap { id, probeResult in
            guard let current = freshMap[id] else { return nil }
            if current.state == .loggingIn || current.state == .installing { return nil }
            var merged = Self.applying(probeResult, to: current, entry: manifest.first { $0.driver == current.driver }, latest: releases.latest(current.driver, path: probeResult.executablePath))
            if drivers[current.driver]?.descriptor.requiresSessionForLogin == true, merged.state.isRunnable {
                if verifyLogin || current.state == .notInstalled || (current.state == .checking && current.checkedAt == nil) {
                    guard current.environmentRevision == before[id]?.environmentRevision,
                          current.checkedAt == before[id]?.checkedAt else { return nil }
                    merged.models = []
                    merged.slashCommands = []
                    merged.account = nil
                    pending.append(merged)
                    merged.state = .checking
                    return merged
                }
                if !current.state.isRunnable { return nil }
            }
            // Never resurrect a stale catalog if a newer harvest or config changed models while probing.
            if probeResult.models.isEmpty, let latest = freshMap[id], !latest.models.isEmpty, merged.state.isRunnable {
                merged.models = latest.models
            }
            if probeResult.slashCommands.isEmpty, let latest = freshMap[id], !latest.slashCommands.isEmpty, merged.state.isRunnable {
                merged.slashCommands = latest.slashCommands
            }
            return merged
        }.sorted { $0.id < $1.id }
        guard !updated.isEmpty else { return failures.sorted() }
        try await processor.submit(.updateInstances(updated))
        for record in updated { harvester.consider(updated: record, previous: freshMap[record.id] ?? before[record.id]) }
        // Publish unrelated instances immediately. A slow session must not block their UI.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for candidate in pending {
                group.addTask {
                    guard !Task.isCancelled, !(await self.setup.isRunning(candidate.id)) else { return }
                    let verified = await self.harvester.afterSetup(candidate)
                    guard !Task.isCancelled, !(await self.setup.isRunning(candidate.id)),
                          var current = await self.processor.read({ $0.instances[candidate.id] }),
                          current.state == .checking, current.checkedAt == candidate.checkedAt,
                          current.environmentRevision == candidate.environmentRevision else { return }
                    current.state = verified.state
                    current.error = verified.error
                    if verified.state.isRunnable {
                        current.models = verified.models
                        current.slashCommands = verified.slashCommands
                        if verified.models.isEmpty {
                            current.state = .error
                            current.error = DomainError(VPErrorCode.providerModelUnavailable, ["driver": current.driver])
                        }
                    }
                    try await self.processor.submit(.updateInstances([current]))
                }
            }
            try await group.waitForAll()
        }
        return failures.sorted()
    }
}

/// Coalesces concurrent host calls sharing the same `(op, command_id)` so a
/// retry arriving over another connection waits for the first execution instead
/// of racing past `host_receipt`.
final class InFlightCalls: Sendable {
    private struct Key: Hashable, Sendable {
        let op: String
        let commandID: String
    }

    private struct Entry: Sendable {
        let id: UUID
        let task: Task<[UInt8], any Error>
    }

    private let entries = OSAllocatedUnfairLock(initialState: [Key: Entry]())

    func run(op: String, commandID: String, _ work: @escaping @Sendable () async throws -> [UInt8]) async throws -> [UInt8] {
        let key = Key(op: op, commandID: commandID)
        let task = entries.withLock { map -> Task<[UInt8], any Error> in
            if let existing = map[key] { return existing.task }
            let id = UUID()
            let created = Task<[UInt8], any Error> {
                defer {
                    self.entries.withLock { current in
                        if current[key]?.id == id { current.removeValue(forKey: key) }
                    }
                }
                return try await work()
            }
            map[key] = Entry(id: id, task: created)
            return created
        }
        return try await task.value
    }
}

/// FIFO per-key async mutex for serializing host operations on a business key.
actor KeyedLock<Key: Hashable & Sendable> {
    private var active: Set<Key> = []
    private var queues: [Key: [CheckedContinuation<Void, Never>]] = [:]

    func withLock<T: Sendable>(key: Key, _ body: @Sendable () async throws -> T) async throws -> T {
        if active.contains(key) {
            await withCheckedContinuation { continuation in
                queues[key, default: []].append(continuation)
            }
        } else {
            active.insert(key)
        }
        defer { release(key) }
        return try await body()
    }

    private func release(_ key: Key) {
        if var queue = queues[key], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                queues.removeValue(forKey: key)
            } else {
                queues[key] = queue
            }
            next.resume()
        } else {
            active.remove(key)
        }
    }
}

/// Records a VP host receipt inside the caller's SQLite write transaction so a
/// crash after business commit cannot replay the mutation on retry.
struct AtomicHostReceipt<Value: Sendable>: Sendable {
    let op: VPOperation
    let commandID: String
    let encode: @Sendable (Value) throws -> [UInt8]

    init(op: VPOperation, commandID: String, encode: @escaping @Sendable (Value) throws -> [UInt8]) {
        self.op = op
        self.commandID = commandID
        self.encode = encode
    }

    func write(_ value: Value, in db: Database) throws {
        guard let valid = CommandID(validating: commandID) else { return }
        try EngineStore.saveHostReceipt(op: op.rawValue, commandID: valid.rawValue, response: try encode(value), in: db)
    }
}
