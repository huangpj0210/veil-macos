import Foundation
import VeilProtocol

extension DecisionContext {
    // MARK: Turns

    mutating func send(_ threadID: ThreadID, _ message: MessageInput, delivery: Delivery, route: ModelSelection?) throws -> (turn: TurnID, item: ItemID, queued: Bool) {
        var thread = try thread(threadID)
        var message = message
        if thread.pipeline != nil { throw DomainError(VPErrorCode.threadCannotRun) }
        if thread.delegation != nil, (route != nil || message.role != nil) {
            throw DomainError(VPErrorCode.notAuthorized)
        }
        if thread.delegation?.limitRequest != nil { throw DomainError(VPErrorCode.threadBusy) }
        if (message.role != nil || route != nil), delivery == .steer { throw DomainError(VPErrorCode.turnSteerUnsupported) }
        var seen: Set<ThreadID> = []
        message.threadRefs = message.threadRefs.filter { $0 != threadID && seen.insert($0).inserted }
        for ref in message.threadRefs where state.threads[ref] == nil {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": ref.rawValue])
        }
        if delivery == .steer {
            guard let activeID = thread.activeTurnID, let turn = state.turns[activeID], turn.status == .running || turn.status == .waitingRequest,
                  let sessionID = turn.sessionID, let session = state.sessions[sessionID]
            else { throw DomainError(VPErrorCode.threadNotRunning, ["thread": threadID.rawValue]) }
            guard state.instances[session.instanceID]?.capabilities.steer == true, !turn.compaction else {
                throw DomainError(VPErrorCode.turnSteerUnsupported, ["driver": session.driver])
            }
            var item = newItem(thread: threadID, turn: activeID, kind: .userMessage, status: .completed)
            item.clientMessageID = message.clientMessageID
            item.attachments = message.attachments.isEmpty ? nil : message.attachments
            item.threadRefs = message.threadRefs.isEmpty ? nil : message.threadRefs
            replaceText(&item, message.text)
            put(item)
            if var space = state.browserSpaces[threadID], space.lifecycle == .ended {
                reactivate(&space)
                put(space)
            }
            enqueue(.steerTurn(sessionID: sessionID, turnID: activeID, input: TurnInput(itemID: item.id, text: message.text, attachments: message.attachments, threadRefs: message.threadRefs)), lane: threadID)
            return (activeID, item.id, false)
        }

        // In a team chat every turn belongs to a member (MA-50).
        let speaker = try speaker(in: thread, for: message, route: route)
        let routed = route != nil || speaker != nil
        let role = speaker ?? thread.delegation?.role
        var selection = role?.selection ?? route ?? thread.selection
        if let role, let instance = state.instances[selection.instance] {
            _ = try role.allowedMode(on: instance, parent: thread.runtimeMode)
        }
        try selectableInstance(selection.instance)
        if let instance = state.instances[selection.instance] { Self.bindDefault(&selection, on: instance) }
        // THR-13: a bare `/compact` is a maintenance turn against the agent's own
        // compaction, not a message. With arguments or attachments it stays a
        // normal turn (the command passes through as text where the agent takes it).
        let compaction = message.text.trimmingCharacters(in: .whitespacesAndNewlines) == "/compact"
            && message.attachments.isEmpty && message.threadRefs.isEmpty
        if compaction {
            guard let instance = state.instances[selection.instance], instance.capabilities.compaction else {
                throw DomainError(VPErrorCode.turnCompactionUnsupported, ["driver": state.instances[selection.instance]?.driver ?? selection.instance.rawValue])
            }
            // Compacting a session with no native conversation summarizes air.
            // The session must also be the one this turn would run on: after an
            // agent switch or model-bound change, a different session starts empty.
            let binding = Self.binding(selection, on: instance)
            let hasContent = state.sessions.values.contains { session in
                Self.matches(session, thread: thread.id, instance: instance, binding: binding)
                    && (role?.member.map { Self.owns(session, $0) } ?? true)
                    && session.nativeSessionID != nil
                    && (session.id == thread.activeSessionID || state.liveSessions.contains(session.id) || instance.capabilities.resume)
                    && (session.lastSyncedTurnOrdinal > 0
                        || session.lastSyncedOrdinal > 0
                        || state.turns.values.contains { $0.sessionID == session.id && $0.startedAt != nil })
            }
            guard hasContent else { throw DomainError(VPErrorCode.turnNothingToCompact, [:]) }
        }
        if thread.releasedWorktree != nil {
            try restoreReleasedWorktree(&thread)
            put(thread)
        }
        if thread.lifecycle != .active {
            thread.lifecycle = .active
            put(thread)
        }
        let turnID: TurnID = mint.next()
        // A message for another agent or model than the last one: mark the
        // switch before the message, naming both sides. Actual context
        // coverage is determined separately when the turn starts (MA-21, MA-24).
        let targetInstance = state.instances[selection.instance]
        let slashCommand = Self.isSlashCommand(message.text)
        let idleRecoveryNeeded: Bool = {
            guard let to = targetInstance, thread.nextTurnOrdinal > 1,
                  thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty,
                  !compaction, !slashCommand else { return false }
            let seen = thread.seenTurns(existingSession(for: thread, instance: to, selection: selection, role: role, routed: routed))
            return seen < thread.nextTurnOrdinal - 1
        }()
        var switchItemID: ItemID?
        if !compaction, !slashCommand, route == nil, let previous = previousSelection(thread), let from = state.instances[previous.instance],
           let to = targetInstance {
            let fromModel = Self.model(previous, on: from), toModel = Self.model(selection, on: to)
            let agentChanged = previous.instance != selection.instance
            let oldBinding = Self.binding(previous, on: from), newBinding = Self.binding(selection, on: to)
            let needsHandoff = agentChanged || oldBinding != newBinding
            if needsHandoff || (fromModel != nil && toModel != nil && fromModel?.id != toModel?.id) {
                let markerNeedsHandoff = needsHandoff || idleRecoveryNeeded
                var marker = newItem(thread: threadID, turn: turnID, kind: .agentSwitch, status: markerNeedsHandoff ? .inProgress : .completed)
                var args = ["from": from.driver, "to": to.driver]
                if let name = from.displayName, !name.isEmpty { args["from_name"] = name }
                if let name = to.displayName, !name.isEmpty { args["to_name"] = name }
                for (side, model) in [("from", fromModel), ("to", toModel)] {
                    guard let model else { continue }
                    args["\(side)_model"] = model.id
                    if let name = model.name { args["\(side)_model_name"] = name }
                }
                if !agentChanged, fromModel?.id == toModel?.id {
                    args["from_effort"] = oldBinding?.effort
                    args["to_effort"] = newBinding?.effort
                }
                marker.notice = NoticeRecord(code: agentChanged ? "agent.switched" : "model.switched", args: args)
                put(marker)
                if markerNeedsHandoff { switchItemID = marker.id }
            }
        }
        let forkContextSynced = state.sessions.values.contains { $0.threadID == threadID && $0.lastSyncedTurnOrdinal > 0 }
        if switchItemID == nil, let sourceID = thread.forkedFromThreadID, !forkContextSynced,
           !compaction, !slashCommand, let to = targetInstance {
            let sourceDriver = state.threads[sourceID].flatMap { state.instances[$0.selection.instance]?.driver } ?? to.driver
            var marker = newItem(thread: threadID, turn: turnID, kind: .agentSwitch, status: .inProgress)
            marker.notice = NoticeRecord(code: "context.sync", args: ["from": sourceDriver, "to": to.driver])
            put(marker)
            switchItemID = marker.id
        } else if switchItemID == nil, idleRecoveryNeeded, let to = targetInstance {
            let previousTurn = thread.lastTurnID.flatMap { state.turns[$0] }
            let previousDriver = previousTurn.flatMap { $0.sessionID.flatMap { state.sessions[$0]?.driver } ?? $0.driver }
            let previousInstance = previousTurn.flatMap { state.instances[$0.selection.instance] }
            var recovery = newItem(thread: threadID, turn: turnID, kind: .agentSwitch, status: .inProgress)
            var args = ["from": previousDriver ?? to.driver, "to": to.driver]
            if let name = previousInstance?.displayName, !name.isEmpty { args["from_name"] = name }
            if let name = to.displayName, !name.isEmpty { args["to_name"] = name }
            recovery.notice = NoticeRecord(code: "context.sync", args: args)
            put(recovery)
            switchItemID = recovery.id
        }
        // Clients show who a member's turn belongs to from the turn itself.
        if let role, role.member == nil {
            var marker = newItem(thread: threadID, turn: turnID, kind: .notice, status: .completed)
            let label = state.instances[selection.instance]?.displayName ?? state.instances[selection.instance]?.driver ?? ""
            marker.notice = NoticeRecord(code: role.fallback ? "role.fallback" : "role.selected",
                                         args: ["role": role.id, "agent": label, "model": selection.model ?? ""])
            put(marker)
        }
        var item = newItem(thread: threadID, turn: turnID, kind: message.notice == nil ? .userMessage : .notice, status: .completed)
        item.notice = message.notice
        item.clientMessageID = message.clientMessageID
        item.attachments = message.attachments.isEmpty ? nil : message.attachments
        item.threadRefs = message.threadRefs.isEmpty ? nil : message.threadRefs
        if message.notice == nil { replaceText(&item, message.text) }
        put(item)

        thread = state.threads[threadID]!
        var turn = TurnRecord(id: turnID, threadID: threadID, ordinal: thread.nextTurnOrdinal, status: .queued, selection: selection,
                              isRouted: routed, role: role, inputItemIDs: [item.id], queuedAt: now,
                              pendingInput: [TurnInput(itemID: item.id, text: message.text, attachments: message.attachments, threadRefs: message.threadRefs)])
        turn.handoffItemID = switchItemID
        turn.compaction = compaction
        turn.cause = message.cause
        thread.nextTurnOrdinal += 1
        thread.queuedTurnIDs.append(turnID)
        put(thread)
        put(turn)
        schedule()
        return (turnID, item.id, state.turns[turnID]?.status == .queued)
    }

    /// What the thread's previous message went to: the last queued turn's
    /// choice, else the last turn that ran on the active session, else just
    /// that session's agent. Routed turns do not count (MA-23).
    func previousSelection(_ thread: ThreadRecord) -> ModelSelection? {
        if let queued = thread.queuedTurnIDs.reversed().lazy.compactMap({ state.turns[$0] }).first(where: { !$0.isRouted }) {
            return queued.selection
        }
        if let previous = thread.lastUnroutedSelection { return previous }
        // Threads saved before lastUnroutedSelection was tracked.
        guard let session = thread.activeSessionID.flatMap({ state.sessions[$0] }) else { return nil }
        if let last = thread.lastTurnID.flatMap({ state.turns[$0] }), !last.isRouted, last.sessionID == session.id { return last.selection }
        return ModelSelection(instance: session.instanceID)
    }

    /// The model a selection runs: the named one, else the agent's published
    /// default, with the agent's name for it.
    static func model(_ selection: ModelSelection, on instance: InstanceRecord) -> (id: String, name: String?)? {
        guard let id = selection.model ?? instance.models.first(where: \.isDefault)?.id else { return nil }
        return (id, instance.models.first { $0.id == id }?.displayName)
    }

    /// Only bind what the CLI cannot change on resume. Interactive models
    /// continue to share a session across model and effort changes.
    struct PromptBinding: Equatable {
        let modelID: String
        let effort: String?
        let defaultEffort: String?
    }

    static func binding(_ selection: ModelSelection, on instance: InstanceRecord) -> PromptBinding? {
        guard let model = instance.models.first(where: { $0.id == selection.model && $0.sessionBinding != .shared }) else { return nil }
        let level = selection.options[VPSelectionOption.effort].flatMap { $0.isEmpty ? nil : $0 }
        let bindsEffort = model.sessionBinding == .perModelAndEffort
        return PromptBinding(modelID: model.id, effort: bindsEffort ? level ?? model.defaultEffort : nil,
                             defaultEffort: bindsEffort ? model.defaultEffort : nil)
    }

    static func bindDefault(_ selection: inout ModelSelection, on instance: InstanceRecord) {
        if selection.model == nil, let model = instance.models.first(where: { $0.isDefault && $0.sessionBinding != .shared }) {
            selection.model = model.id
        }
    }

    /// Starts queued turns, oldest first, within the concurrency limits (MA-01).
    mutating func schedule() {
        // THR-13 / §8.7: queued user messages take priority over an unstarted
        // compaction turn ahead of them — drop leading compaction turns so
        // the real message starts without wasting a maintenance round.
        for threadID in state.threads.keys.sorted() {
            guard var thread = state.threads[threadID],
                  !thread.queuedTurnIDs.isEmpty,
                  thread.activeTurnID == nil,
                  thread.settlingTurnID == nil,
                  thread.workspace.isReady,
                  thread.queuedTurnIDs.contains(where: { state.turns[$0]?.compaction == false }) else { continue }
            var changed = false
            while let firstID = thread.queuedTurnIDs.first,
                  var firstTurn = state.turns[firstID],
                  firstTurn.compaction {
                thread.queuedTurnIDs.removeFirst()
                firstTurn.status = .interrupted
                firstTurn.completedAt = now
                firstTurn.pendingInput = []
                put(firstTurn)
                if let handoffID = firstTurn.handoffItemID, var item = state.items[handoffID], item.status == .inProgress {
                    item.status = .interrupted
                    item.updatedAt = now
                    put(item)
                }
                changed = true
            }
            if changed { put(thread) }
        }
        let candidates = state.threads.values
            .filter { $0.lifecycle != .archived && $0.lifecycle != .done && !$0.queuedTurnIDs.isEmpty && $0.activeTurnID == nil && $0.settlingTurnID == nil && $0.workspace.isReady }
            .compactMap { thread in state.turns[thread.queuedTurnIDs[0]].map { (thread.id, $0) } }
            .sorted { ($0.1.queuedAt, $0.1.id) < ($1.1.queuedAt, $1.1.id) }
        for (threadID, turn) in candidates {
            guard state.activeTurnCount < config.globalConcurrency else { break }
            if let projectID = state.threads[threadID]?.projectID, state.activeTurnCount(projectID: projectID) >= config.perProjectConcurrency { continue }
            guard roleSlotAvailable(turn) else { continue }
            start(threadID, turn.id)
        }
    }

    mutating func start(_ threadID: ThreadID, _ turnID: TurnID) {
        guard var thread = state.threads[threadID], var turn = state.turns[turnID], case let .ready(path, _, isGit) = thread.workspace else { return }
        guard let instance = state.instances[turn.selection.instance] else {
            block(&turn, DomainError(VPErrorCode.providerNotFound, ["instance": turn.selection.instance.rawValue]))
            return
        }
        guard instance.state.isRunnable else {
            let code = switch instance.state {
            case .notInstalled: VPErrorCode.providerNotInstalled
            case .notLoggedIn, .loggingIn: VPErrorCode.providerNotLoggedIn
            case .versionTooLow: VPErrorCode.providerVersionTooLow
            case .unsupported: VPErrorCode.providerUnsupported
            default: VPErrorCode.threadCannotRun
            }
            // Setup cannot help an agent this host has no adapter for.
            let recovery: [DomainError.Recovery] = instance.state == .unsupported ? [] : [.runSetup(instance: instance.id, driver: instance.driver)]
            block(&turn, DomainError(code, ["driver": instance.driver], recovery: recovery))
            return
        }

        let effectiveMode: RuntimeMode
        do {
            effectiveMode = try instance.executionMode(thread.runtimeMode, role: turn.role)
        } catch {
            block(&turn, DomainError(VPErrorCode.providerUnsupportedMode, ["driver": instance.driver]))
            return
        }
        // A queued turn may predate the first catalog published after login.
        Self.bindDefault(&turn.selection, on: instance)
        let session = sessionFor(thread: thread, instance: instance, selection: turn.selection, routed: turn.isRouted, role: turn.role)
        let previousTurn = thread.lastTurnID.flatMap { state.turns[$0] }
        let previousDriver = previousTurn.flatMap { $0.sessionID.flatMap { state.sessions[$0]?.driver } ?? $0.driver }
        let previousInstance = previousTurn.flatMap { state.instances[$0.selection.instance] }
        if let previousTurn, previousTurn.status == .failed, !previousTurn.isRouted, !turn.isRouted,
           previousTurn.selection.instance == turn.selection.instance {
            turn.priorFailures = min(previousTurn.priorFailures ?? 0, Int.max - 2) + 1
        }
        if !turn.isRouted {
            thread.lastUnroutedSelection = turn.selection
            if let previousID = thread.activeSessionID, previousID != session.id, var previous = state.sessions[previousID], previous.status == .active {
                previous.status = .parked
                put(previous)
            }
            thread.activeSessionID = session.id
        }

        turn.status = .starting
        turn.driver = instance.driver
        turn.blockedBy = nil
        turn.sessionID = session.id
        turn.startedAt = now
        let input = turn.pendingInput
        turn.pendingInput = []
        thread.queuedTurnIDs.removeFirst()
        thread.activeTurnID = turnID
        thread.lastTurnID = turnID
        thread.completionSummary = nil
        thread.limitResetAt = nil
        thread.resumeAfterResetAt = nil
        thread.lastRunDriver = instance.driver
        thread.lastMemberID = turn.role?.member?.id
        if thread.workspaceMode == .main, isGit {
            if thread.attributedPaths == nil { thread.attributedPaths = [] }
            if turn.attributedPaths == nil { turn.attributedPaths = [] }
        }
        put(thread)
        if var space = state.browserSpaces[threadID], space.lifecycle == .ended, space.endedTurnID != turnID {
            reactivate(&space)
            put(space)
        }

        // MA-21/22/23: the divider describes a selection, not a receipt. A
        // failed open, a cold replacement or a one-off route can all leave a
        // gap without changing the selected agent. Decide at dequeue time.
        var handoff: HandoffSpec?
        let seen = thread.seenTurns(session)
        let forkContextSynced = state.sessions.values.contains { $0.threadID == threadID && $0.lastSyncedTurnOrdinal > 0 }
        if let sourceID = thread.forkedFromThreadID, !forkContextSynced, thread.importedThroughOrdinal == nil {
            if turn.compaction || Self.isSlashCommand(input.first?.text ?? "") {
                turn.handoffDeferred = true
            } else {
                let sourceDriver = state.threads[sourceID].flatMap { state.instances[$0.selection.instance]?.driver } ?? instance.driver
                let marker: ItemRecord
                if let existing = turn.handoffItemID.flatMap({ state.items[$0] }) {
                    marker = existing
                } else {
                    var created = newItem(thread: threadID, turn: turnID, kind: .agentSwitch, status: .inProgress)
                    created.notice = NoticeRecord(code: "context.sync", args: ["from": sourceDriver, "to": instance.driver])
                    put(created)
                    marker = created
                    turn.handoffItemID = marker.id
                }
                let cutoff = thread.forkedUpToOrdinal.map { $0 == UInt64.max ? UInt64.max : $0 + 1 } ?? UInt64(Int64.max)
                handoff = HandoffSpec(itemID: marker.id, afterOrdinal: 0, beforeOrdinal: cutoff,
                                      fromDriver: marker.notice?.args["from"] ?? sourceDriver, toDriver: instance.driver,
                                      resumed: false, sourceThreadID: sourceID)
            }
        } else if (turn.ordinal > 1 && seen < turn.ordinal - 1) || (seen == 0 && thread.importedThroughOrdinal != nil) {
            if turn.compaction || Self.isSlashCommand(input.first?.text ?? "") {
                turn.handoffDeferred = true
            } else {
                let marker: ItemRecord
                if let existing = turn.handoffItemID.flatMap({ state.items[$0] }) {
                    marker = existing
                } else {
                    var recovery = newItem(thread: threadID, turn: turnID, kind: .agentSwitch, status: .inProgress)
                    var args = ["from": previousDriver ?? instance.driver, "to": instance.driver]
                    if let name = previousInstance?.displayName, !name.isEmpty { args["from_name"] = name }
                    if let name = instance.displayName, !name.isEmpty { args["to_name"] = name }
                    recovery.notice = NoticeRecord(code: "context.sync", args: args)
                    put(recovery)
                    marker = recovery
                    turn.handoffItemID = marker.id
                }
                handoff = HandoffSpec(itemID: marker.id, afterOrdinal: thread.seenItems(session), beforeOrdinal: thread.nextItemOrdinal,
                                      fromDriver: marker.notice?.args["from"] ?? instance.driver, toDriver: instance.driver,
                                      resumed: session.lastSyncedTurnOrdinal > 0, afterTurnOrdinal: seen)
            }
        }
        put(turn)

        if turn.compaction {
            // The timeline row of the compaction itself; it settles with the turn
            // like every in-progress item does (§8.7).
            let beforeTokens = session.context?.usage.usedTokens
            let windowTokens = session.context?.usage.windowTokens
            if let beforeTokens {
                turn.compactionBeforeTokens = beforeTokens
                turn.compactionWindowTokens = windowTokens
                put(turn)
            }
            var args: [String: String] = [:]
            if let beforeTokens { args["before"] = String(beforeTokens) }
            if let windowTokens { args["window"] = String(windowTokens) }
            var marker = newItem(thread: threadID, turn: turnID, kind: .notice, status: .inProgress)
            marker.notice = NoticeRecord(code: "compaction", args: args)
            put(marker)
        }
        if isGit {
            enqueue(.captureCheckpoint(CaptureCheckpointEffect(threadID: threadID, turnID: turnID, phase: .before, workspacePath: path,
                                                               ref: Self.checkpointRef(threadID, turn.ordinal, .before), parent: thread.lastCheckpoint,
                                                               statsBase: nil)), lane: threadID)
        }
        // WS-01: a shared checkout is everybody's workspace, so the session
        // hears the branch rule directly where the agent has a channel for it.
        // I18N-08: also include the host reply language preference when configured.
        // A member's own instructions are read by the host when it opens the session (MA-50).
        let instructionParts: [String] = [
            thread.workspaceMode == .main && isGit ? BranchGuard.instructions : nil,
            config.replyLanguage.systemInstruction,
            turn.role?.instructions ?? (thread.workMode == .orchestrated && !turn.isRouted ? thread.orchestrationPrompt : nil),
        ].compactMap { $0 }.filter { !$0.isEmpty }
        let instructions = instructionParts.isEmpty ? nil : instructionParts.joined(separator: "\n\n")
        if state.liveSessions.contains(session.id) { state.sessionLastActivity[session.id] = now }
        var launch = StartTurnEffect(threadID: threadID, turnID: turnID, sessionID: session.id, instanceID: instance.id, driver: instance.driver,
                                           selection: turn.selection, runtimeMode: effectiveMode,
                                           workspacePath: path, resumeNativeSessionID: session.nativeSessionID, input: input, handoff: handoff,
                                           systemInstructions: instructions, compaction: turn.compaction, projectID: thread.projectID)
        launch.readOnlyRole = turn.role?.readOnly
        launch.member = turn.role?.member
        launch.stageReport = thread.delegation?.managed == true && thread.delegation?.returned == false
        enqueue(.startTurn(launch), lane: threadID)
    }

    mutating func block(_ turn: inout TurnRecord, _ error: DomainError) {
        guard turn.blockedBy != error else { return }
        turn.blockedBy = error
        put(turn)
    }

    mutating func recordRollback(threadID: ThreadID, targetTurnID: TurnID, restoredCheckpoint: String?,
                                 safetyCheckpoint: String?, rolledBackTurns: Int = 0) throws {
        var thread = try thread(threadID)
        // Each member has a session of its own; one rollback cannot rewind them all.
        try requireOrdinaryThread(thread)
        guard thread.activeTurnID == nil, thread.settlingTurnID == nil, thread.queuedTurnIDs.isEmpty else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }
        guard let target = state.turns[targetTurnID], target.threadID == threadID else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "target_turn_id"])
        }
        var affectedCount = 0
        let affectedTurns = state.turns.values
            .filter { $0.threadID == threadID && $0.ordinal >= target.ordinal }
            .sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
        for var updated in affectedTurns {
            if !updated.status.isTerminal || updated.status == .completed {
                updated.status = .interrupted
                updated.completedAt = updated.completedAt ?? now
            }
            updated.pendingInput = []
            if restoredCheckpoint != nil {
                updated.checkpointAfter = nil
                updated.attributedPaths = nil
                updated.changeStats = nil
            }
            put(updated)
            affectedCount += 1
        }
        let threadSessions = state.sessions.values
            .filter { $0.threadID == threadID && $0.context != nil && ($0.context?.turnOrdinal ?? 0) >= target.ordinal }
            .sorted { $0.id < $1.id }
        for var session in threadSessions {
            session.context = nil
            put(session)
        }
        if let restoredCheckpoint {
            thread.lastCheckpoint = restoredCheckpoint
            thread.checkpointPaths = nil
            thread.overlapScanPartial = nil
            thread.changeStats = ChangeStats()
        }
        put(thread)
        handleTaskRollback(threadID: threadID)
        let count = max(1, rolledBackTurns > 0 ? rolledBackTurns : affectedCount)
        var notice = newItem(thread: threadID, turn: nil, kind: .notice, status: .completed)
        var args = ["turns": String(count), "restored": restoredCheckpoint != nil ? "1" : "0"]
        if let safetyCheckpoint { args["safety"] = String(safetyCheckpoint.prefix(7)) }
        notice.notice = NoticeRecord(code: "thread.rolled_back", args: args)
        put(notice)
        result = .rolledBack(restoredCheckpoint: restoredCheckpoint, safetyCheckpoint: safetyCheckpoint, rolledBackTurns: count)
    }

    static func isSlashCommand(_ text: String) -> Bool {
        let token = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first ?? ""
        return token.hasPrefix("/") && token.count > 1 && !token.dropFirst().contains("/")
    }

    /// Use the same binding rules when choosing a session and showing its window.
    static func matches(_ session: SessionRecord, thread: ThreadID, instance: InstanceRecord, binding: PromptBinding?) -> Bool {
        session.threadID == thread && session.instanceID == instance.id && session.driver == instance.driver
            && session.status != .closed && session.boundModelID == binding?.modelID
            && (session.boundEffort ?? binding?.defaultEffort) == binding?.effort
            && (instance.capabilities.resume || session.environmentRevision == instance.environmentRevision)
    }

    func existingSession(for thread: ThreadRecord, instance: InstanceRecord, selection: ModelSelection, role: RoleAssignment? = nil, routed: Bool = false) -> SessionRecord? {
        let binding = Self.binding(selection, on: instance)
        func matches(_ session: SessionRecord) -> Bool {
            guard Self.matches(session, thread: thread.id, instance: instance, binding: binding) else { return false }
            if let member = role?.member { return Self.owns(session, member) }
            return session.memberID == nil && session.roleBinding == role
                && session.orchestrationPrompt == (thread.workMode == .orchestrated && !routed ? thread.orchestrationPrompt : nil)
        }
        if let id = thread.activeSessionID, let current = state.sessions[id], matches(current),
           current.status == .active || state.liveSessions.contains(id) || (instance.capabilities.resume && current.nativeSessionID != nil) {
            return current
        }
        let candidates = state.sessions.values.filter { $0.status == .parked && matches($0) }
        let live = candidates.filter { state.liveSessions.contains($0.id) }.max { $0.id < $1.id }
        return live ?? candidates.filter { instance.capabilities.resume && $0.nativeSessionID != nil }.max { $0.id < $1.id }
    }

    /// MA-20/22/23: model, effort and runtime mode belong to the turn. A
    /// one-off route borrows a session without taking the default's place.
    mutating func sessionFor(thread: ThreadRecord, instance: InstanceRecord, selection: ModelSelection, routed: Bool, role: RoleAssignment? = nil) -> SessionRecord {
        if var existing = existingSession(for: thread, instance: instance, selection: selection, role: role, routed: routed) {
            let target: SessionStatus = existing.id == thread.activeSessionID ? .active : (routed ? .parked : .active)
            // A member's session keeps the member's current ceiling for its approvals.
            let rebound = role?.member != nil && existing.roleBinding != role
            if existing.status != target || rebound {
                existing.status = target
                if rebound { existing.roleBinding = role }
                put(existing)
            }
            return existing
        }
        let binding = Self.binding(selection, on: instance)
        let target: SessionStatus = routed ? .parked : .active
        var session = SessionRecord(roleBinding: role, orchestrationPrompt: thread.workMode == .orchestrated && !routed ? thread.orchestrationPrompt : nil,
                                    id: mint.next(), threadID: thread.id, instanceID: instance.id, driver: instance.driver, nativeSessionID: nil,
                                    boundModelID: binding?.modelID, boundEffort: binding?.effort, status: target, lastSyncedOrdinal: 0,
                                    lastSyncedTurnOrdinal: 0, environmentRevision: instance.environmentRevision, createdAt: now)
        session.memberID = role?.member?.id
        session.memberRevision = role?.member?.revision
        if let member = role?.member { retireSessions(before: member, in: thread.id) }
        put(session)
        return session
    }

    static func checkpointRef(_ threadID: ThreadID, _ ordinal: UInt32, _ phase: CheckpointPhase) -> String {
        "refs/veil/checkpoints/\(threadID.rawValue)/\(String(format: "%04u", ordinal))-\(phase.rawValue)"
    }

    static func recoveryRef(_ threadID: ThreadID, at date: Date) -> String {
        "refs/veil/recovery/\(threadID.rawValue)/\(Int64(date.timeIntervalSince1970))"
    }

    mutating func interrupt(_ threadID: ThreadID) throws {
        var thread = try thread(threadID)
        if let activeID = thread.activeTurnID, var turn = state.turns[activeID] {
            if turn.status == .starting {
                // Cancelling before the agent registered the input can be lost (§7.10).
                turn.interruptRequested = true
                put(turn)
            } else if let sessionID = turn.sessionID {
                enqueue(.interruptTurn(threadID: threadID, sessionID: sessionID, turnID: activeID), lane: threadID)
            }
            return
        }
        guard !thread.queuedTurnIDs.isEmpty else { return }
        for turnID in thread.queuedTurnIDs {
            guard var turn = state.turns[turnID] else { continue }
            turn.status = .interrupted
            turn.completedAt = now
            turn.pendingInput = []
            put(turn)
            if let handoffID = turn.handoffItemID, var item = state.items[handoffID], item.status == .inProgress {
                item.status = .interrupted
                item.updatedAt = now
                put(item)
            }
        }
        if thread.settlingTurnID == nil {
            thread.lastTurnID = thread.queuedTurnIDs.last ?? thread.lastTurnID
        }
        thread.queuedTurnIDs = []
        put(thread)
    }

    mutating func cancelQueuedTurn(_ threadID: ThreadID, turnID: TurnID, steer: Bool) throws {
        var thread = try thread(threadID)
        guard var turn = state.turns[turnID], turn.threadID == threadID else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "turn_id"])
        }
        if !steer, turn.status == .interrupted, !thread.queuedTurnIDs.contains(turnID) {
            return
        }
        guard turn.status == .queued, let queueIndex = thread.queuedTurnIDs.firstIndex(of: turnID) else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }
        var steerTarget: (activeID: TurnID, sessionID: SessionID)?
        if steer {
            guard !turn.compaction, !turn.isRouted, !turn.pendingInput.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "turn_id"])
            }
            guard let activeID = thread.activeTurnID,
                  let activeTurn = state.turns[activeID],
                  activeTurn.status == .running || activeTurn.status == .waitingRequest,
                  let sessionID = activeTurn.sessionID,
                  let session = state.sessions[sessionID] else {
                throw DomainError(VPErrorCode.threadNotRunning, ["thread": threadID.rawValue])
            }
            guard state.instances[session.instanceID]?.capabilities.steer == true, !activeTurn.compaction else {
                throw DomainError(VPErrorCode.turnSteerUnsupported, ["driver": session.driver])
            }
            steerTarget = (activeID, sessionID)
        }

        thread.queuedTurnIDs.remove(at: queueIndex)
        let pendingInputs = turn.pendingInput
        turn.status = .interrupted
        turn.completedAt = now
        turn.pendingInput = []
        put(turn)

        for itemID in turn.inputItemIDs {
            if var item = state.items[itemID] {
                item.status = .interrupted
                item.updatedAt = now
                put(item)
            }
        }
        if let handoffID = turn.handoffItemID, var handoff = state.items[handoffID], handoff.status == .inProgress {
            handoff.status = .interrupted
            handoff.updatedAt = now
            put(handoff)
        }
        put(thread)

        if let target = steerTarget {
            if var space = state.browserSpaces[threadID], space.lifecycle == .ended {
                reactivate(&space)
                put(space)
            }
            for input in pendingInputs {
                var item = newItem(thread: threadID, turn: target.activeID, kind: .userMessage, status: .completed)
                item.attachments = input.attachments.isEmpty ? nil : input.attachments
                item.threadRefs = input.threadRefs.isEmpty ? nil : input.threadRefs
                replaceText(&item, input.text)
                put(item)
                enqueue(.steerTurn(
                    sessionID: target.sessionID,
                    turnID: target.activeID,
                    input: TurnInput(itemID: item.id, text: input.text, attachments: input.attachments, threadRefs: input.threadRefs)
                ), lane: threadID)
            }
        } else {
            schedule()
        }
    }

    /// Ends a turn and settles everything still open on it (§5.2): items,
    /// requests, the concurrency slot, and the post-turn checkpoint.
    mutating func complete(_ turnID: TurnID, _ outcome: TurnOutcome, requestCancelReason: String = "turn_ended", interruptionError: DomainError? = nil,
                           startFailed: Bool = false) {
        guard var turn = state.turns[turnID], !turn.status.isTerminal, var thread = state.threads[turn.threadID] else { return }
        let acknowledged = turn.status == .running || turn.status == .waitingRequest
        let itemStatus: ItemStatus
        switch outcome {
        case .completed:
            turn.status = .completed
            itemStatus = .completed
        case .interrupted:
            turn.status = .interrupted
            turn.error = interruptionError
            itemStatus = .interrupted
        case let .failed(error):
            turn.status = .failed
            turn.error = error
            itemStatus = .failed
        case let .limited(resetAt):
            turn.status = .limited
            turn.limitResetAt = resetAt
            turn.error = DomainError(VPErrorCode.providerRateLimited)
            itemStatus = .interrupted
            thread.limitResetAt = resetAt
        }
        turn.completedAt = now
        turn.pendingInput = []
        turn.interruptRequested = false
        put(turn)
        releaseBrowser(after: turn)

        for var item in state.items.values.filter({ $0.turnID == turnID && $0.status == .inProgress }).sorted(by: { $0.id < $1.id }) {
            item.status = itemStatus
            item.updatedAt = now
            put(item)
        }
        for var request in state.requests.values.filter({ $0.turnID == turnID && $0.status == .open }).sorted(by: { $0.id < $1.id }) {
            request.status = .cancelled
            request.cancelReason = requestCancelReason
            put(request)
            resolvedBrowserRequest(request, RequestDecision(kind: .cancel))
        }
        if case .failed = outcome { wake(&thread) }
        if case .limited = outcome { wake(&thread) }

        if thread.activeTurnID == turnID { thread.activeTurnID = nil }
        // An ACP agent can report the new size during /compact or afterwards.
        // A successful command alone tells us nothing about the new token count.
        if turn.compaction, turn.status == .completed, let id = turn.sessionID,
           var session = state.sessions[id], let context = session.context {
            if context.turnOrdinal == turn.ordinal,
               var marker = state.items.values.first(where: { $0.turnID == turnID && $0.kind == .notice && $0.notice?.code == "compaction" }) {
                var args = marker.notice?.args ?? [:]
                if let before = turn.compactionBeforeTokens, args["before"] == nil { args["before"] = String(before) }
                args["after"] = String(context.usage.usedTokens)
                if let window = context.usage.windowTokens ?? turn.compactionWindowTokens { args["window"] = String(window) }
                marker.notice = NoticeRecord(code: "compaction", args: args)
                marker.updatedAt = now
                put(marker)
            } else if context.turnOrdinal < turn.ordinal {
                session.context = nil
                put(session)
            }
        }
        // Scheduling a turn (startedAt) or opening a session does not mean
        // the provider accepted its input. Never consume a failed handoff.
        if !startFailed, acknowledged || turn.status == .completed, turn.handoffDeferred != true,
           let sessionID = turn.sessionID, var session = state.sessions[sessionID] {
            session.lastSyncedTurnOrdinal = turn.ordinal
            session.lastSyncedOrdinal = max(session.lastSyncedOrdinal, thread.nextItemOrdinal - 1)
            put(session)
        }
        if let sessionID = turn.sessionID, state.liveSessions.contains(sessionID) {
            state.sessionLastActivity[sessionID] = now
        }
        if config.summaryEffects, turn.status == .completed, !turn.compaction, thread.delegation == nil,
           thread.queuedTurnIDs.isEmpty, state.instances[turn.selection.instance]?.capabilities.isSynthetic == false {
            outbox.append(OutboxEntry(id: mint.next(), lane: "utility", effect: .summarize(thread.id, turn.id),
                                      bootID: state.bootID, createdAt: now))
        }
        if case let .ready(path, _, true) = thread.workspace, turn.startedAt != nil {
            thread.settlingTurnID = turnID
            let driver = turn.sessionID.flatMap { state.sessions[$0]?.driver } ?? state.instances[turn.selection.instance]?.driver
            let model = state.instances[turn.selection.instance].flatMap { Self.model(turn.selection, on: $0)?.id } ?? turn.selection.model
            enqueue(.captureCheckpoint(CaptureCheckpointEffect(threadID: thread.id, turnID: turnID, phase: .after, workspacePath: path,
                                                               ref: Self.checkpointRef(thread.id, turn.ordinal, .after),
                                                               parent: thread.lastCheckpoint, statsBase: thread.baseCheckpoint,
                                                               turnBase: turn.checkpointBefore, headBefore: turn.headBefore,
                                                               driver: driver, model: model, promptItemID: turn.inputItemIDs.first)),
                    lane: thread.id)
        }
        evaluateSwitchPolicy(thread: &thread, completedTurn: turn)
        put(thread)
        if thread.settlingTurnID == nil {
            settleInactiveThread(thread.id)
        }
        scheduleAfterSettlement = true
    }

    mutating func settleInactiveThread(_ threadID: ThreadID) {
        guard let thread = state.threads[threadID],
              thread.lifecycle == .done || thread.lifecycle == .archived,
              thread.activeTurnID == nil, thread.settlingTurnID == nil else { return }
        if !state.requests.values.contains(where: { $0.threadID == threadID && $0.status == .open }),
           !state.items.values.contains(where: { $0.threadID == threadID && $0.status == .inProgress }) {
            closeLiveSessions(for: threadID)
        }
        if thread.lifecycle == .archived, thread.workspaceMode == .worktree,
           case let .ready(path, _, true) = thread.workspace {
            enqueue(.preserveWorktreeRecovery(PreserveWorktreeRecoveryEffect(
                threadID: threadID, workspacePath: path, ref: Self.recoveryRef(threadID, at: now))), lane: threadID)
        }
    }

    /// "Later" threads wake up on approvals, questions and failures (THR-06).
    mutating func wake(_ thread: inout ThreadRecord) {
        if thread.lifecycle == .later { thread.lifecycle = .active }
    }

    mutating func workspacePrepared(_ threadID: ThreadID, _ outcome: Result<PreparedWorkspace, DomainError>) throws {
        var thread = try thread(threadID)
        switch outcome {
        case let .success(prepared):
            thread.releasedWorktree = nil
            thread.workspace = .ready(path: prepared.path, branch: prepared.branch, isGit: prepared.isGit)
            if let base = prepared.baseCheckpoint {
                thread.baseCheckpoint = thread.baseCheckpoint ?? base
                thread.lastCheckpoint = base
            }
            put(thread)
            schedule()
        case let .failure(error):
            thread.workspace = .failed(error)
            for turnID in thread.queuedTurnIDs {
                guard var turn = state.turns[turnID] else { continue }
                turn.status = .failed
                turn.error = error
                turn.completedAt = now
                turn.pendingInput = []
                put(turn)
                if let handoffID = turn.handoffItemID, var item = state.items[handoffID], item.status == .inProgress {
                    item.status = .failed
                    item.updatedAt = now
                    put(item)
                }
            }
            if thread.settlingTurnID == nil {
                thread.lastTurnID = thread.queuedTurnIDs.last ?? thread.lastTurnID
            }
            thread.queuedTurnIDs = []
            put(thread)
        }
    }

    mutating func checkpointCaptured(_ threadID: ThreadID, _ turnID: TurnID, phase: CheckpointPhase, ref: String?, stats: ChangeStats?,
                                     turnStats: ChangeStats?, branch: String? = nil, head: String? = nil, paths: [String]? = nil) throws {
        var thread = try thread(threadID)
        // WS-01's detective layer: the branch of a shared checkout is read back
        // with every checkpoint. A drift the approval interception could not
        // see (higher permission modes, the user's own terminal) becomes a
        // visible notice, and the record tracks reality from then on.
        if thread.workspaceMode == .main, let branch, case let .ready(path, recorded, isGit) = thread.workspace,
           let recorded, branch != recorded {
            thread.workspace = .ready(path: path, branch: branch, isGit: isGit)
            put(thread)
            var item = newItem(thread: threadID, turn: thread.activeTurnID ?? turnID, kind: .notice, status: .completed)
            item.notice = NoticeRecord(code: "workspace.branch_changed", args: ["from": recorded, "to": branch])
            put(item)
            thread = state.threads[threadID]!
        }
        if var turn = state.turns[turnID] {
            switch phase {
            case .before:
                turn.checkpointBefore = ref
                turn.headBefore = head ?? turn.headBefore
            case .after:
                turn.checkpointAfter = ref
                turn.changeStats = turnStats
            }
            put(turn)
        }
        if let ref {
            thread.lastCheckpoint = ref
            if thread.baseCheckpoint == nil { thread.baseCheckpoint = ref }
        }
        if let stats { thread.changeStats = stats }
        if phase == .after, let paths {
            var bytes = 0
            let bounded = paths.prefix(2048).prefix { path in
                bytes += path.utf8.count
                return bytes <= 65_536
            }
            thread.checkpointPaths = Array(bounded)
            thread.overlapScanPartial = bounded.count < paths.count
        }
        if phase == .after, thread.settlingTurnID == turnID { thread.settlingTurnID = nil }
        put(thread)
        if thread.settlingTurnID == nil {
            settleInactiveThread(threadID)
        }
        schedule()
    }

    mutating func updateLiveChangeStats(_ threadID: ThreadID, _ turnID: TurnID, stats: ChangeStats) {
        guard var thread = state.threads[threadID],
              thread.activeTurnID == turnID,
              thread.settlingTurnID == nil,
              thread.changeStats != stats else { return }
        thread.changeStats = stats
        put(thread)
    }

    mutating func attributeChangedPaths(_ threadID: ThreadID, _ turnID: TurnID, paths: [String]) {
        guard var thread = state.threads[threadID],
              thread.workspaceMode == .main,
              thread.activeTurnID == turnID || thread.settlingTurnID == turnID,
              case let .ready(workspacePath, _, true) = thread.workspace else { return }
        let normalized = paths.compactMap { WorkspacePathNormalizer.relativePath($0, workspace: workspacePath) }
        guard !normalized.isEmpty else { return }
        var threadSet = Set(thread.attributedPaths ?? [])
        let beforeThreadCount = threadSet.count
        threadSet.formUnion(normalized)
        if thread.attributedPaths == nil || threadSet.count != beforeThreadCount {
            thread.attributedPaths = threadSet.sorted()
            put(thread)
        }
        if var turn = state.turns[turnID] {
            var turnSet = Set(turn.attributedPaths ?? [])
            let beforeTurnCount = turnSet.count
            turnSet.formUnion(normalized)
            if turn.attributedPaths == nil || turnSet.count != beforeTurnCount {
                turn.attributedPaths = turnSet.sorted()
                put(turn)
            }
        }
    }
}
