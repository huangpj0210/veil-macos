import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

extension HostContext {
    private static let historyProjectKey = "history.autoUpdate.projects"

    var historyProjects: Set<String> {
        (try? store.setting(Self.historyProjectKey, as: Set<String>.self)) ?? []
    }

    func configureHistory(_ request: VPHistoryImportConfigureRequest) async throws {
        let path = request.projectPath
        guard path.hasPrefix("/"), !path.contains("\0") else { throw DomainError(VPErrorCode.invalidArgument) }
        try await historyGate.withLock(key: "import") { [self] in
            var projects = historyProjects
            if request.enabled { projects.insert(path) } else { projects.remove(path) }
            try store.setSetting(Self.historyProjectKey, projects)
        }
    }

    /// Read-only with respect to agent directories. Opting in never imports
    /// a new session, resolves a conflict, creates a project or runs a turn.
    func runHistorySync() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            await syncHistoryProjects()
        }
    }

    func syncHistoryProjects(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) async {
        guard !historyProjects.isEmpty else { return }
        try? await historyGate.withLock(key: "import") { [self] in
            let projects = historyProjects
            guard !projects.isEmpty, await processor.read({ state in
                state.threads.values.contains { thread in
                    guard let link = thread.historyLink, !link.detached, projects.contains(link.projectPath) else { return false }
                    return thread.lifecycle == .active && !thread.historyBusy && !thread.continuedLocally
                }
            }) else { return }
            let plans = await historyPlans(home: homeDirectory)
            for plan in plans where plan.state == .update {
                try Task.checkCancellation()
                guard let path = plan.item.projectPath, projects.contains(path),
                      plan.item.messageCount > plan.offset, plan.previous?.historyLink?.projectPath == path else { continue }
                // One busy thread must not hold up other projects. Retry on the next tick.
                _ = try? await applyHistory(plan, createWith: nil)
            }
        }
    }

    func runHistoryImport(
        _ request: VPHistoryImportRunRequest,
        commandID: String,
        origin: Origin,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) async throws -> VPHistoryImportRunResponse {
        guard origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
        let ids = request.sessionIds
        let explicit = request.keepBoth || request.linkLegacy
        guard !ids.isEmpty, ids.count <= HistorySource.batchSize, Set(ids).count == ids.count,
              !explicit || (ids.count == 1 && request.keepBoth != request.linkLegacy) else {
            throw DomainError(VPErrorCode.invalidArgument)
        }
        return try await historyGate.withLock(key: "import") { [self] in
            let plans = await historyPlans(home: homeDirectory)
            let filter = request.source.trimmingCharacters(in: .whitespacesAndNewlines)
            let eligible = plans.filter { filter.isEmpty || $0.item.source.rawValue == filter }
            let available = await processor.read { state in
                state.instances.values.filter { $0.state.isRunnable }.sorted {
                    ($0.isDefault ? 0 : 1, $0.createdAt ?? .distantPast, $0.id)
                        < ($1.isDefault ? 0 : 1, $1.createdAt ?? .distantPast, $1.id)
                }
            }
            // Resolve all IDs and drivers before the first write. Old unqualified
            // IDs are accepted only when they identify one source unambiguously.
            var seen = Set<String>()
            // A vanished or changed selection must not prevent the rest of a
            // project from migrating. A nil operation counts as a safe skip.
            var operations: [(HistoryPlan, InstanceRecord?)?] = []
            for id in ids {
                let matches = eligible.filter {
                    $0.item.selectionID == id || $0.item.sessionID == id ||
                        $0.item.source.driver + ":" + $0.item.sessionID == id
                }
                if matches.isEmpty, request.expectedRevisions[id]?.isEmpty == false {
                    operations.append(nil)
                    continue
                }
                guard matches.count == 1, let plan = matches.first, seen.insert(plan.item.selectionID).inserted else {
                    throw DomainError(VPErrorCode.invalidArgument)
                }
                let expected = request.expectedRevisions[id]
                let stale = (explicit || !request.expectedRevisions.isEmpty) && expected != plan.revision
                let allowed: Bool
                if request.keepBoth { allowed = [.conflict, .rewritten].contains(plan.state) }
                else if request.linkLegacy { allowed = plan.state == .legacy }
                else { allowed = [.fresh, .update].contains(plan.state) }
                guard allowed && !stale else {
                    operations.append(nil)
                    continue
                }
                var instance: InstanceRecord?
                if plan.state == .fresh || request.keepBoth {
                    let driver = plan.item.source.driver
                    guard let target = available.first(where: { $0.driver == driver }) else {
                        throw DomainError(VPErrorCode.providerNotFound, ["driver": driver])
                    }
                    instance = target
                }
                operations.append((plan, instance))
            }

            var response = VPHistoryImportRunResponse()
            do {
                for operation in operations {
                    try Task.checkCancellation()
                    if let (plan, target) = operation {
                        let id = try await applyHistory(plan, createWith: target)
                        response.importedThreadIds.append(id.rawValue)
                        if target == nil { response.updatedCount += 1 }
                    } else {
                        response.skippedCount += 1
                    }
                    response.processedCount += 1
                }
            } catch {
                guard response.processedCount > 0 else { throw error }
                response.failure = VPMap.error(error as? DomainError ?? DomainError(VPErrorCode.hostInternal))
            }
            return response
        }
    }

    private func applyHistory(_ plan: HistoryPlan, createWith target: InstanceRecord?) async throws -> ThreadID {
        let item = plan.item
        var create: NewThread?
        var offset = plan.offset
        if let target {
            let projectID: ProjectID?
            if let previous = plan.previous { projectID = previous.projectID }
            else { projectID = await resolveOrCreateProject(for: item.projectPath, origin: .local) }
            var spec = NewThread(
                projectID: projectID, title: item.title, workspaceMode: projectID == nil ? .scratch : .main,
                selection: ModelSelection(instance: target.id, model: target.preferences.defaultModel),
                runtimeMode: target.preferences.defaultRuntimeMode ?? .supervised
            )
            if let previous = plan.previous, plan.state == .conflict {
                // Share exactly the imported prefix, never local turns. Materialize
                // a snapshot before the store's 32-segment lineage ceiling.
                let canFork = await processor.read { state in
                    var cursor: ThreadID? = previous.id
                    for _ in 0..<31 { cursor = cursor.flatMap { state.threads[$0]?.forkedFromThreadID } }
                    return cursor == nil
                }
                if canFork, previous.importedThroughOrdinal == UInt64(offset) {
                    spec.forkedFromThreadID = previous.id
                    spec.forkedUpToOrdinal = previous.importedThroughOrdinal
                } else { offset = 0 }
            }
            create = spec
        }
        let change = HistoryMutation(previous: plan.previous, create: create, link: plan.link,
                                     messages: Array(item.messages.dropFirst(offset)))
        let receipt = try await submit(.syncHistory(change), commandID: CommandID.make().rawValue, origin: .local)
        guard case let .thread(id, _) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return id
    }

    private func resolveOrCreateProject(for rawPath: String?, origin: Origin) async -> ProjectID? {
        guard let rawPath = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              let canonical = PathTools.canonical(rawPath) else {
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        if let existing = await processor.read({ state in
            state.projects.values.first { PathTools.canonical($0.rootPath) == canonical }?.id
        }) {
            return existing
        }

        let info = await workspace().inspect(canonical)
        let name = (canonical as NSString).lastPathComponent
        let git = GitInfo(
            isRepository: info.isRepository,
            defaultBranch: info.defaultBranch,
            currentBranch: info.currentBranch,
            remoteURL: info.remoteURL
        )
        let receipt = try? await submit(
            .addProject(rootPath: canonical, name: name, git: git),
            commandID: CommandID.make().rawValue,
            origin: origin
        )
        if case let .project(id, _) = receipt?.result {
            return id
        }
        return nil
    }
}
