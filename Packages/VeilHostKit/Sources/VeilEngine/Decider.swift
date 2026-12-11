import Foundation
import VeilProtocol

/// The outcome of deciding one command: what to record, what to do next, and
/// the projections afterwards. Committed atomically by the processor.
public struct Decision: Sendable {
    public var events: [EventPayload]
    public var outbox: [OutboxEntry]
    public var result: CommandResult
    public var state: EngineState
}

/// Pure decision logic (§6.1): reads the projections, does no I/O, and the same
/// envelope against the same state always yields the same decision. "Now" is
/// the envelope's timestamp and new ids are minted from its command id.
public enum Decider {
    public static func decide(_ envelope: CommandEnvelope, state: EngineState) throws -> Decision {
        var context = DecisionContext(state: state, envelope: envelope)
        try context.handle(envelope.command)
        return context.finish()
    }
}

struct DecisionContext {
    enum Key: Hashable {
        case project(ProjectID), projectDeleted(ProjectID), instance(InstanceID), instanceDeleted(InstanceID), session(SessionID), thread(ThreadID)
        case turn(TurnID), item(ItemID), request(RequestID)
        case browserSpace(ThreadID), browserPage(SurfaceID)
    }

    var state: EngineState
    let envelope: CommandEnvelope
    var mint: IDMint
    var order: [Key] = []
    var dirty: Set<Key> = []
    var textOps: [TextOp] = []
    var subagentOps: [EventPayload] = []
    var outbox: [OutboxEntry] = []
    var result: CommandResult = .none
    /// Settle the entire event batch (including a possible session exit)
    /// before assigning the next queued turn to a session.
    var scheduleAfterSettlement = false
    /// Threads whose sidebar row changed meaningfully (not just streamed text).
    var bumped: Set<ThreadID> = []

    init(state: EngineState, envelope: CommandEnvelope) {
        self.state = state
        self.envelope = envelope
        mint = IDMint(envelope: envelope)
    }

    var now: Date { envelope.issuedAt }
    var config: EngineConfig { state.config }

    // MARK: Bookkeeping

    mutating func touch(_ key: Key) {
        if dirty.insert(key).inserted { order.append(key) }
    }

    mutating func put(_ record: ThreadRecord, bump: Bool = true) {
        state.threads[record.id] = record
        touch(.thread(record.id))
        if bump { bumped.insert(record.id) }
    }

    mutating func put(_ record: TurnRecord) {
        state.turns[record.id] = record
        touch(.turn(record.id))
        bumped.insert(record.threadID)
    }

    mutating func put(_ record: ItemRecord, bump: Bool = true) {
        state.put(item: record)
        touch(.item(record.id))
        if bump { bumped.insert(record.threadID) }
    }

    mutating func put(_ record: RequestRecord) {
        state.requests[record.id] = record
        touch(.request(record.id))
        bumped.insert(record.threadID)
        bumped.insert(record.presentThreadID)
    }

    mutating func put(_ record: SessionRecord) {
        state.sessions[record.id] = record
        touch(.session(record.id))
    }

    mutating func enqueue(_ effect: Effect, lane threadID: ThreadID) {
        outbox.append(OutboxEntry(id: mint.next(), lane: "thread:\(threadID.rawValue)", effect: effect, bootID: state.bootID, createdAt: now))
    }

    func thread(_ id: ThreadID) throws -> ThreadRecord {
        guard let record = state.threads[id] else { throw DomainError(VPErrorCode.threadNotFound, ["thread": id.rawValue]) }
        return record
    }

    /// An instance a thread may select: it exists and this host has an adapter for it.
    func selectableInstance(_ id: InstanceID) throws {
        guard let instance = state.instances[id] else { throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue]) }
        guard instance.state != .unsupported else { throw DomainError(VPErrorCode.providerUnsupported, ["driver": instance.driver]) }
    }

    mutating func appendText(_ item: inout ItemRecord, _ text: String) {
        guard !text.isEmpty else { return }
        item.textLength += text.utf8.count
        textOps.append(TextOp(itemID: item.id, threadID: item.threadID, text: text, replace: false))
    }

    mutating func replaceText(_ item: inout ItemRecord, _ text: String) {
        item.textLength = text.utf8.count
        textOps.append(TextOp(itemID: item.id, threadID: item.threadID, text: text, replace: true))
    }

    mutating func newItem(thread threadID: ThreadID, turn: TurnID?, kind: ItemKind, status: ItemStatus, nativeID: String? = nil) -> ItemRecord {
        var thread = state.threads[threadID]!
        let item = ItemRecord(id: mint.next(), threadID: threadID, turnID: turn, ordinal: thread.nextItemOrdinal, kind: kind, status: status,
                              nativeID: nativeID, textLength: 0, createdAt: now, updatedAt: now)
        thread.nextItemOrdinal += 1
        put(thread)
        return item
    }

    // MARK: Dispatch

    mutating func handle(_ command: Command) throws {
        switch command {
        case let .addProject(rootPath, name, git, guardrails, defaults):
            addProject(rootPath: rootPath, name: name, git: git, guardrails: guardrails, defaults: defaults)
        case let .updateProject(id, name):
            try updateProject(id: id, name: name)
        case let .deleteProject(id):
            try deleteProject(id: id)
        case let .createThread(spec):
            try createThread(spec)
        case let .sendMessage(threadID, message, delivery, route):
            let sent = try send(threadID, message, delivery: delivery, route: route)
            result = .sent(turn: sent.turn, item: sent.item, queued: sent.queued)
        case let .interruptTurn(threadID):
            try interrupt(threadID)
        case let .cancelQueuedTurn(threadID, turnID, steer):
            try cancelQueuedTurn(threadID, turnID: turnID, steer: steer)
        case let .respondToRequest(requestID, decision, signatureVerified):
            try respond(requestID, decision, signatureVerified: signatureVerified)
        case let .setLifecycle(threadID, lifecycle, pinned):
            var thread = try thread(threadID)
            if let lifecycle { thread.lifecycle = lifecycle }
            if lifecycle == .done || lifecycle == .archived {
                thread.unreviewedTurnID = nil
                finishBrowserForHost(threadID)
                // Cancel open requests and queued turns on archived/done threads so they cannot
                // invisibly hold concurrency slots or stay stuck in waitingRequest.
                for var request in state.requests.values.filter({ $0.threadID == threadID && $0.status == .open }).sorted(by: { $0.id < $1.id }) {
                    request.status = .cancelled
                    request.cancelReason = lifecycle == .archived ? "thread_archived" : "thread_done"
                    put(request)
                }
                if thread.activeTurnID != nil {
                    try? interrupt(threadID)
                    thread = state.threads[threadID] ?? thread
                    if let lifecycle { thread.lifecycle = lifecycle }
                    thread.unreviewedTurnID = nil
                }
                for turnID in thread.queuedTurnIDs {
                    guard var queued = state.turns[turnID] else { continue }
                    queued.status = .interrupted
                    queued.completedAt = now
                    queued.pendingInput = []
                    put(queued)
                    for itemID in queued.inputItemIDs {
                        if var item = state.items[itemID], item.status == .inProgress {
                            item.status = .interrupted
                            item.updatedAt = now
                            put(item)
                        }
                    }
                    if let handoffID = queued.handoffItemID, var handoff = state.items[handoffID], handoff.status == .inProgress {
                        handoff.status = .interrupted
                        handoff.updatedAt = now
                        put(handoff)
                    }
                }
                thread.queuedTurnIDs = []
            }
            if let pinned { thread.pinned = pinned }
            put(thread)
            settleInactiveThread(threadID)
        case let .promoteScratch(threadID, name, git, defaults):
            try promote(threadID, name: name, git: git, defaults: defaults)
        case let .markReviewed(threadID):
            var thread = try thread(threadID)
            var clearedInterrupted = false
            if let lastID = thread.lastTurnID, var last = state.turns[lastID],
               last.status == .interrupted, last.error?.code == VPErrorCode.turnInterruptedByRestart {
                last.error = nil
                put(last)
                clearedInterrupted = true
            }
            guard thread.unreviewedTurnID != nil || clearedInterrupted else { return }
            thread.unreviewedTurnID = nil
            put(thread)
        case let .setSelection(threadID, selection, runtimeMode, workMode):
            var thread = try thread(threadID)
            let previousMode = thread.runtimeMode
            if let selection {
                try selectableInstance(selection.instance)
                thread.selection = selection
            }
            if let runtimeMode { thread.runtimeMode = runtimeMode }
            if let workMode { thread.workMode = workMode }
            if thread != state.threads[threadID] { put(thread) }
            if runtimeMode != nil, thread.runtimeMode != previousMode {
                let activeTurnSessionID: SessionID? = thread.activeTurnID.flatMap { turnID in
                    guard let turn = state.turns[turnID], turn.status.isActive,
                          let sessionID = turn.sessionID else { return nil }
                    if selection == nil || state.sessions[sessionID]?.instanceID == thread.selection.instance {
                        return sessionID
                    }
                    return nil
                }
                let liveSessionID: SessionID? = thread.activeSessionID.flatMap { sessionID in
                    guard state.liveSessions.contains(sessionID),
                          state.sessions[sessionID]?.instanceID == thread.selection.instance else { return nil }
                    return sessionID
                }
                let targetSessionID = activeTurnSessionID ?? liveSessionID
                let sessionInstanceID = targetSessionID.flatMap { state.sessions[$0]?.instanceID } ?? thread.selection.instance
                let effectiveMode = state.instances[sessionInstanceID]?.capabilities.effectiveMode(thread.runtimeMode)
                    ?? thread.runtimeMode
                if let targetSessionID,
                   state.liveSessions.contains(targetSessionID) || activeTurnSessionID != nil {
                    enqueue(.setRuntimeMode(sessionID: targetSessionID, runtimeMode: effectiveMode), lane: threadID)
                }
                let openRequests = state.requests.values
                    .filter { $0.threadID == threadID && $0.status == .open }
                    .sorted { $0.id < $1.id }
                for var request in openRequests {
                    guard let sessionID = request.sessionID else { continue }
                    let reqMode = state.sessions[sessionID]
                        .flatMap { state.instances[$0.instanceID]?.capabilities.effectiveMode(thread.runtimeMode) }
                        ?? effectiveMode
                    let eligible = (reqMode == .fullAccess && request.autoApproveAfterGuardrails)
                        || (reqMode != .supervised && request.builtinVeilMCP)
                    guard eligible, let decision = autoApprovalDecision(for: request) else { continue }
                    request.status = .resolved
                    request.resolution = Resolution(decision: decision, deviceID: envelope.origin.deviceID, resolvedAt: now)
                    put(request)
                    resolvedBrowserRequest(request, decision)
                    enqueue(.deliverDecision(sessionID: sessionID, requestID: request.id, nativeRequestID: request.nativeID,
                                             kind: request.kind, decision: decision), lane: threadID)
                    resumeIfUnblocked(request.turnID)
                }
            }
        case let .updateLimits(global, perProject):
            guard EngineConfig.limitRange.contains(global), EngineConfig.limitRange.contains(perProject) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "concurrency"])
            }
            state.config.globalConcurrency = global
            state.config.perProjectConcurrency = perProject
            // A higher limit may let queued turns start right away.
            schedule()
        case let .updateReplyLanguage(language):
            state.config.replyLanguage = language
        case let .updateHostSettings(global, perProject, replyLanguage):
            if let global, let perProject {
                guard EngineConfig.limitRange.contains(global), EngineConfig.limitRange.contains(perProject) else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "concurrency"])
                }
                state.config.globalConcurrency = global
                state.config.perProjectConcurrency = perProject
                schedule()
            }
            if let replyLanguage {
                state.config.replyLanguage = replyLanguage
            }
        case let .updateGuardrails(global, projects):
            state.config.globalGuardrails = global
            for id in projects.keys.sorted() {
                guard var project = state.projects[id], let policy = projects[id], project.guardrails != policy else { continue }
                project.guardrails = policy
                state.projects[id] = project
                touch(.project(id))
            }
        case let .updateProjectDefaults(projects):
            for id in projects.keys.sorted() {
                guard var project = state.projects[id], let nextDefaults = projects[id], project.defaults != nextDefaults else { continue }
                project.defaults = nextDefaults
                state.projects[id] = project
                touch(.project(id))
            }
        case .recoverAfterRestart:
            recover()
        case let .environmentRevisions(revisions):
            for id in revisions.keys.sorted() {
                guard let value = revisions[id], (state.instances[id]?.environmentRevision ?? 0) < value else { continue }
                state.instances[id]?.environmentRevision = value
                touch(.instance(id))
            }
        case let .upsertInstances(records):
            for var record in records {
                // A slow probe or catalog harvest must not undo a settings change.
                record.environmentRevision = state.instances[record.id]?.environmentRevision ?? record.environmentRevision
                state.instances[record.id] = record
                touch(.instance(record.id))
            }
            schedule()
        case let .updateInstances(records):
            for var record in records {
                guard let existing = state.instances[record.id] else { continue }
                // Runtime probes and harvests never resurrect deleted instances
                // or overwrite user-owned metadata.
                record.displayName = existing.displayName
                record.isDefault = existing.isDefault
                record.createdAt = existing.createdAt
                record.environmentRevision = existing.environmentRevision ?? record.environmentRevision
                record.preferences = existing.preferences
                state.instances[record.id] = record
                touch(.instance(record.id))
            }
            schedule()
        case let .createInstance(driver, displayName):
            try createInstance(driver: driver, displayName: displayName)
        case let .updateInstance(id, displayName, isDefault, preferences):
            try updateInstance(id: id, displayName: displayName, isDefault: isDefault, preferences: preferences)
        case let .setInstanceAuthMode(id, authMode):
            guard var record = state.instances[id] else { throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue]) }
            if record.authMode != authMode {
                record.authMode = authMode
                state.instances[id] = record
                touch(.instance(id))
            }
            result = .instance(id)
        case let .deleteInstance(id):
            try deleteInstance(id: id)
        case let .reapIdleSessions(activeCutoff, parkedCutoff):
            for id in state.liveSessions.sorted() {
                guard let session = state.sessions[id], let thread = state.threads[session.threadID] else {
                    state.liveSessions.remove(id)
                    state.sessionLastActivity.removeValue(forKey: id)
                    continue
                }
                guard thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty else { continue }
                guard !state.requests.values.contains(where: { $0.threadID == thread.id && $0.status == .open }) else { continue }
                guard !state.items.values.contains(where: { $0.threadID == thread.id && $0.status == .inProgress }) else { continue }
                let cutoff = session.status == .parked ? parkedCutoff : activeCutoff
                let lastActive = state.sessionLastActivity[id] ?? session.createdAt
                if lastActive <= cutoff {
                    markDisconnected(session)
                    enqueue(.closeSession(sessionID: id), lane: session.threadID)
                }
            }
        case let .workspacePrepared(threadID, outcome):
            try workspacePrepared(threadID, outcome)
        case let .worktreeRecoveryPreserved(threadID, ref):
            if let ref, state.threads[threadID] != nil {
                var item = newItem(thread: threadID, turn: nil, kind: .notice, status: .completed)
                item.notice = NoticeRecord(code: "workspace.recovery_saved", args: ["ref": ref])
                put(item)
            }
        case let .checkpointCaptured(threadID, turnID, phase, ref, stats, turnStats, branch, head):
            try checkpointCaptured(threadID, turnID, phase: phase, ref: ref, stats: stats, turnStats: turnStats, branch: branch, head: head)
        case let .updateLiveChangeStats(threadID, turnID, stats):
            updateLiveChangeStats(threadID, turnID, stats: stats)
        case let .attributeChangedPaths(threadID, turnID, paths):
            attributeChangedPaths(threadID, turnID, paths: paths)
        case let .handoffDelivered(itemID, manifest, text):
            guard var item = state.items[itemID], item.kind == .agentSwitch else { return }
            item.notice?.args.merge(manifest) { $1 }
            replaceText(&item, text)
            item.status = .completed
            item.updatedAt = now
            put(item)
        case let .turnStartFailed(turnID, error, sessionIsLive):
            guard let turn = state.turns[turnID], !turn.status.isTerminal else { return }
            if let id = turn.sessionID, let session = state.sessions[id] {
                if sessionIsLive {
                    state.liveSessions.insert(id)
                    state.sessionLastActivity[id] = now
                } else {
                    markDisconnected(session)
                }
            }
            complete(turnID, .failed(error), startFailed: true)
        case .effectCompleted:
            break
        case let .browser(command):
            try handle(command)
        case let .openHostRequest(threadID, nativeID, kind, command, cwd, reason, paths):
            var thread = try thread(threadID)
            let risk = RiskClassifier.classify(kind: kind, command: command, paths: paths, workspace: thread.workspace.path)
            let record = RequestRecord(
                id: mint.next(), threadID: threadID, presentThreadID: presentingThread(for: threadID),
                turnID: thread.activeTurnID, itemID: nil, sessionID: nil, nativeID: nativeID,
                kind: kind, risk: risk, status: .open, command: command, cwd: cwd, reason: reason,
                paths: paths, options: [], questions: [], createdAt: now
            )
            put(record)
            wake(&thread)
            put(thread)
            if record.presentThreadID != thread.id, var presenter = state.threads[record.presentThreadID] {
                wake(&presenter)
                put(presenter)
            }
            result = .request(record.id)
        case let .recordRollback(threadID, targetTurnID, restoredCheckpoint, safetyCheckpoint, rolledBackTurns):
            try recordRollback(threadID: threadID, targetTurnID: targetTurnID, restoredCheckpoint: restoredCheckpoint,
                               safetyCheckpoint: safetyCheckpoint, rolledBackTurns: rolledBackTurns)
        case let .agentEvents(batch):
            for envelope in batch { apply(envelope) }
        }
    }

    // MARK: Instances

    static func cleanInstanceName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 64,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "display_name"])
        }
        return trimmed
    }

    mutating func createInstance(driver: String, displayName: String?) throws {
        guard !driver.isEmpty,
              !state.instances.values.contains(where: { $0.driver == driver && ($0.state == .unsupported || $0.capabilities.isSynthetic) }) else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": driver])
        }
        let trimmed = try Self.cleanInstanceName(displayName ?? "")
        let siblings = state.instances.values.filter { $0.driver == driver }
        if trimmed.isEmpty, !siblings.isEmpty {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "display_name"])
        }
        if !trimmed.isEmpty, siblings.contains(where: { ($0.displayName ?? "").lowercased() == trimmed.lowercased() }) {
            throw DomainError(VPErrorCode.providerInstanceNameTaken, ["name": trimmed])
        }
        let id: InstanceID = mint.next()
        let record = InstanceRecord(id: id, driver: driver, displayName: trimmed.isEmpty ? nil : trimmed,
                                    authMode: .vendorCLI, state: .checking, capabilities: Capabilities(),
                                    models: [], isDefault: siblings.isEmpty, createdAt: now)
        state.instances[id] = record
        touch(.instance(id))
        result = .instance(id)
    }

    private static func cleanPreferenceValue(_ raw: String?, field: String) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count <= 256,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": field])
        }
        return trimmed
    }

    mutating func updateInstance(id: InstanceID, displayName: String??, isDefault: Bool?, preferences: InstancePreferences?) throws {
        guard var record = state.instances[id] else { throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue]) }
        guard !record.capabilities.isSynthetic, record.state != .unsupported else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        if isDefault == false, record.isDefault {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "is_default"])
        }
        let willBeDefault = isDefault ?? record.isDefault
        if case let .some(rawName) = displayName {
            let trimmed = try Self.cleanInstanceName(rawName ?? "")
            if trimmed.isEmpty {
                guard willBeDefault else { throw DomainError(VPErrorCode.invalidArgument, ["field": "display_name"]) }
                let unnamedSibling = state.instances.values.contains {
                    $0.driver == record.driver && $0.id != id && ($0.displayName ?? "").isEmpty
                }
                if unnamedSibling { throw DomainError(VPErrorCode.providerInstanceNameTaken, ["name": record.driver]) }
                record.displayName = nil
            } else {
                let collision = state.instances.values.contains {
                    $0.driver == record.driver && $0.id != id && ($0.displayName ?? "").lowercased() == trimmed.lowercased()
                }
                if collision { throw DomainError(VPErrorCode.providerInstanceNameTaken, ["name": trimmed]) }
                record.displayName = trimmed
            }
        }
        if isDefault == true, !record.isDefault {
            for var other in state.instances.values.filter({ $0.driver == record.driver && $0.id != id && $0.isDefault }).sorted(by: { $0.id < $1.id }) {
                other.isDefault = false
                state.instances[other.id] = other
                touch(.instance(other.id))
            }
            record.isDefault = true
        }
        if var prefs = preferences {
            prefs.defaultModel = try Self.cleanPreferenceValue(prefs.defaultModel, field: "default_model")
            prefs.defaultEffort = try Self.cleanPreferenceValue(prefs.defaultEffort, field: "default_effort")
            prefs.defaultServiceTier = try Self.cleanPreferenceValue(prefs.defaultServiceTier, field: "default_service_tier")
            if let mode = prefs.defaultRuntimeMode, !record.capabilities.permissionModes.isEmpty,
               !record.capabilities.permissionModes.contains(mode) {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "default_runtime_mode"])
            }
            record.preferences = prefs
        }
        state.instances[id] = record
        touch(.instance(id))
        result = .instance(id)
    }

    mutating func deleteInstance(id: InstanceID) throws {
        guard let record = state.instances[id] else { throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue]) }
        guard !record.capabilities.isSynthetic, record.state != .unsupported else {
            throw DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        let siblings = state.instances.values
            .filter { $0.driver == record.driver && $0.id != id }
            .sorted { ($0.isDefault ? 0 : 1, $0.createdAt ?? .distantPast, $0.id) < ($1.isDefault ? 0 : 1, $1.createdAt ?? .distantPast, $1.id) }
        guard let fallback = siblings.first else {
            throw DomainError(VPErrorCode.providerCannotDeleteLast, ["driver": record.driver])
        }
        let inUse = state.threads.values.contains { thread in
            if let active = thread.activeTurnID, state.turns[active]?.selection.instance == id { return true }
            if let settling = thread.settlingTurnID, state.turns[settling]?.selection.instance == id { return true }
            return thread.queuedTurnIDs.contains { state.turns[$0]?.selection.instance == id }
        } || state.turns.values.contains { !$0.status.isTerminal && $0.selection.instance == id }
        if inUse {
            throw DomainError(VPErrorCode.providerInstanceInUse, ["instance": id.rawValue])
        }
        if record.isDefault {
            var promoted = fallback
            promoted.isDefault = true
            state.instances[promoted.id] = promoted
            touch(.instance(promoted.id))
        }
        for var session in state.sessions.values.filter({ $0.instanceID == id && $0.status != .closed }).sorted(by: { $0.id < $1.id }) {
            session.status = .closed
            state.liveSessions.remove(session.id)
            state.sessionLastActivity.removeValue(forKey: session.id)
            put(session)
        }
        for var thread in state.threads.values.sorted(by: { $0.id < $1.id }) {
            var changed = false
            if thread.selection.instance == id {
                thread.selection = ModelSelection(instance: fallback.id)
                changed = true
            }
            if let sid = thread.activeSessionID, state.sessions[sid]?.instanceID == id {
                thread.activeSessionID = nil
                changed = true
            }
            if changed { put(thread, bump: false) }
        }
        state.instances[id] = nil
        touch(.instanceDeleted(id))
        result = .instance(fallback.id)
    }

    // MARK: Projects and threads

    mutating func addProject(rootPath: String, name: String, git: GitInfo, guardrails: GuardrailPolicy? = nil, defaults: ProjectDefaults? = nil) {
        if var existing = state.projects.values.first(where: { $0.rootPath == rootPath }) {
            if existing.defaults != defaults {
                existing.defaults = defaults
                state.projects[existing.id] = existing
                touch(.project(existing.id))
            }
            result = .project(existing.id, alreadyExisted: true)
            return
        }
        let id: ProjectID = mint.next()
        state.projects[id] = ProjectRecord(id: id, name: name, rootPath: rootPath, status: .ready, git: git, error: nil,
                                           guardrails: guardrails, defaults: defaults, createdAt: now)
        touch(.project(id))
        result = .project(id, alreadyExisted: false)
    }

    static func cleanProjectName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "name"])
        }
        return trimmed
    }

    mutating func updateProject(id: ProjectID, name: String?) throws {
        guard var project = state.projects[id] else {
            throw DomainError(VPErrorCode.projectNotFound, ["project": id.rawValue])
        }
        if let rawName = name {
            let cleaned = try Self.cleanProjectName(rawName)
            if project.name != cleaned {
                project.name = cleaned
                state.projects[id] = project
                touch(.project(id))
            }
        }
        result = .project(id, alreadyExisted: true)
    }

    mutating func deleteProject(id: ProjectID) throws {
        guard state.projects[id] != nil else { throw DomainError(VPErrorCode.projectNotFound, ["project": id.rawValue]) }
        let projectThreads = state.threads.values.filter { $0.projectID == id }.sorted { $0.id < $1.id }
        let inUse = projectThreads.contains { thread in
            if thread.activeTurnID != nil || thread.settlingTurnID != nil || !thread.queuedTurnIDs.isEmpty {
                return true
            }
            if case .preparing = thread.workspace { return true }
            return false
        } || state.turns.values.contains { turn in
            !turn.status.isTerminal && state.threads[turn.threadID]?.projectID == id
        }
        if inUse {
            throw DomainError(VPErrorCode.projectInUse, ["project": id.rawValue])
        }
        for var thread in projectThreads {
            thread.projectID = nil
            thread.pinned = false
            if thread.lifecycle != .archived {
                thread.lifecycle = .archived
                thread.unreviewedTurnID = nil
                finishBrowserForHost(thread.id)
                for var request in state.requests.values.filter({ $0.threadID == thread.id && $0.status == .open }).sorted(by: { $0.id < $1.id }) {
                    request.status = .cancelled
                    request.cancelReason = "project_deleted"
                    put(request)
                }
                put(thread, bump: false)
                settleInactiveThread(thread.id)
            } else {
                put(thread, bump: false)
            }
        }
        state.projects[id] = nil
        touch(.projectDeleted(id))
    }

    mutating func createThread(_ spec: NewThread) throws {
        let project = try spec.projectID.map { id -> ProjectRecord in
            guard let project = state.projects[id] else { throw DomainError(VPErrorCode.projectNotFound, ["project": id.rawValue]) }
            return project
        }
        try selectableInstance(spec.selection.instance)
        let threadID: ThreadID = mint.next()
        let title = spec.title.flatMap(Self.cleanTitle) ?? spec.initialMessage.flatMap { Self.cleanTitle($0.text) }
        let short = String(threadID.rawValue.suffix(6))
        let slug = Slug.make(title)

        let mode: WorkspaceMode
        let workspace: WorkspaceState
        var preparation: PrepareWorkspaceEffect?
        switch (project, spec.workspaceMode) {
        case (nil, _):
            mode = .scratch
            workspace = .preparing
            preparation = PrepareWorkspaceEffect(threadID: threadID, mode: .scratch, projectRoot: nil,
                                                 path: (config.scratchRoot as NSString).appendingPathComponent("\(slug)-\(short)"), branch: nil)
        case let (project?, .worktree):
            guard project.git?.isRepository == true else {
                throw DomainError(VPErrorCode.workspaceNotGitRepo, ["path": project.rootPath])
            }
            mode = .worktree
            workspace = .preparing
            let directory = ((config.worktreesRoot as NSString).appendingPathComponent(Slug.make(project.name, fallback: "project")) as NSString)
                .appendingPathComponent("\(slug)-\(short)")
            preparation = PrepareWorkspaceEffect(threadID: threadID, mode: .worktree, projectRoot: project.rootPath, path: directory,
                                                 branch: "veil/\(slug)-\(short)")
        case let (project?, _):
            mode = .main
            workspace = .ready(path: project.rootPath, branch: project.git?.currentBranch, isGit: project.git?.isRepository ?? false)
        }

        var forkedUpToOrdinal = spec.forkedUpToOrdinal
        var nextItemOrdinal: UInt64 = 1
        if let sourceID = spec.forkedFromThreadID {
            let sourceMax = state.threads[sourceID].map { $0.nextItemOrdinal > 1 ? $0.nextItemOrdinal - 1 : 0 }
            if forkedUpToOrdinal == nil, let sourceMax, sourceMax > 0 {
                forkedUpToOrdinal = sourceMax
            }
            let cutoff = forkedUpToOrdinal ?? sourceMax ?? 0
            nextItemOrdinal = cutoff < UInt64.max ? cutoff + 1 : UInt64.max
        }

        let record = ThreadRecord(id: threadID, projectID: project?.id, title: title, lifecycle: .active, pinned: false, workMode: spec.workMode,
                                  workspaceMode: mode, workspace: workspace, selection: spec.selection, runtimeMode: spec.runtimeMode,
                                  parentThreadID: nil, forkedFromThreadID: spec.forkedFromThreadID, forkedUpToOrdinal: forkedUpToOrdinal,
                                  createdAt: now, updatedAt: now, nextItemOrdinal: nextItemOrdinal)
        put(record)
        if let preparation { enqueue(.prepareWorkspace(preparation), lane: threadID) }
        var turnID: TurnID?
        if let message = spec.initialMessage { turnID = try send(threadID, message, delivery: .queue, route: nil).turn }
        result = .thread(threadID, turn: turnID)
    }

    mutating func promote(_ threadID: ThreadID, name: String, git: GitInfo, defaults: ProjectDefaults? = nil) throws {
        var thread = try thread(threadID)
        guard thread.workspaceMode == .scratch, thread.projectID == nil, case let .ready(path, _, _) = thread.workspace else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
        }
        addProject(rootPath: path, name: name, git: git, defaults: defaults)
        guard case let .project(projectID, _) = result else { return }
        thread.projectID = projectID
        thread.workspaceMode = .main
        thread.workspace = .ready(path: path, branch: git.currentBranch, isGit: git.isRepository)
        put(thread)
    }

    static func cleanTitle(_ text: String) -> String? {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 80 ? String(trimmed.prefix(79)) + "…" : trimmed
    }
}
