import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("EngineModelCheckerTests")
struct EngineModelCheckerTests {
    private struct BFSNode {
        var state: EngineState
        var clock: TimeInterval
        var trace: [String]
        var maxItemOrdByThread: [ThreadID: UInt64]
        var maxTurnOrdByThread: [ThreadID: UInt32]
        var terminalTurns: [TurnID: (status: TurnStatus, itemCount: Int)]
        var resolvedRequests: Set<RequestID>
        var confirmedDelivery: Set<RequestID>
    }

    @Test("T2.1 / INV-01..09 & Suspect-6: Bounded BFS model check of Decider engine state machine")
    func boundedEngineStateMachineBFS() throws {
        let initialTime: TimeInterval = 1_760_000_000
        var baseState = EngineState(
            config: EngineConfig(
                worktreesRoot: "/tmp/mc-wt",
                scratchRoot: "/tmp/mc-scratch",
                globalConcurrency: 1,
                perProjectConcurrency: 1
            ),
            bootID: "mc-boot"
        )

        let instID = InstanceID("ins_mc_0")
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        caps.steer = true
        caps.resume = true
        caps.rollback = true
        caps.supervisedReadOnly = true

        func step(_ cmd: Command, origin: Origin = .local, clock: inout TimeInterval, state: inout EngineState) throws -> Decision {
            clock += 1
            let env = CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: clock), command: cmd)
            let d = try Decider.decide(env, state: state)
            state = d.state
            return d
        }

        var t0 = initialTime
        _ = try step(.upsertInstances([InstanceRecord(
            id: instID, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: caps, models: []
        )]), origin: .system, clock: &t0, state: &baseState)
        let projDec = try step(.addProject(rootPath: "/tmp/mc-app", name: "app", git: GitInfo(isRepository: true, defaultBranch: "main")), clock: &t0, state: &baseState)
        guard case let .project(projectID, _) = projDec.result else {
            Issue.record("Failed to initialize project")
            return
        }
        let threadDec = try step(.createThread(NewThread(
            projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: instID),
            runtimeMode: .auto, initialMessage: MessageInput(text: "init")
        )), clock: &t0, state: &baseState)
        guard case let .thread(rootThreadID, _) = threadDec.result else {
            Issue.record("Failed to initialize root thread")
            return
        }

        let startNode = BFSNode(
            state: baseState,
            clock: t0,
            trace: [],
            maxItemOrdByThread: [:],
            maxTurnOrdByThread: [:],
            terminalTurns: [:],
            resolvedRequests: [],
            confirmedDelivery: []
        )

        var queue: [BFSNode] = [startNode]
        var visited: Set<String> = [canonicalKey(baseState)]
        let maxStates = 1_200
        let maxDepth = 6
        var idx = 0
        var violationsByTag: [String: String] = [:]

        func recordViolation(_ v: String) {
            let tag = String(v.prefix(while: { $0 != ":" && $0 != " " && $0 != "[" }))
            if violationsByTag[tag] == nil {
                violationsByTag[tag] = v
            }
        }

        while idx < queue.count, visited.count < maxStates {
            let node = queue[idx]
            idx += 1

            if let violation = checkNodeInvariants(node) {
                recordViolation("Engine BFS invariant violation after trace [\(node.trace.joined(separator: " -> "))]: \(violation)")
                continue
            }
            guard node.trace.count < maxDepth else { continue }

            let candidates = enumeratedActions(state: node.state, projectID: projectID, instID: instID, rootThreadID: rootThreadID)
            for (actionLabel, origin, cmd) in candidates {
                let nextClock = node.clock + 1
                let env = CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: nextClock), command: cmd)
                let decision: Decision
                do {
                    decision = try Decider.decide(env, state: node.state)
                } catch {
                    // Domain rejections on invalid state transitions are expected
                    continue
                }

                let nextState = decision.state
                if let transitionErr = checkTransitionInvariants(prev: node, next: nextState, action: actionLabel, origin: origin) {
                    recordViolation("Engine transition invariant violation on \(actionLabel) after [\(node.trace.joined(separator: " -> "))]: \(transitionErr)")
                    continue
                }

                let key = canonicalKey(nextState)
                if visited.insert(key).inserted {
                    var nextNode = BFSNode(
                        state: nextState,
                        clock: nextClock,
                        trace: node.trace + [actionLabel],
                        maxItemOrdByThread: node.maxItemOrdByThread,
                        maxTurnOrdByThread: node.maxTurnOrdByThread,
                        terminalTurns: node.terminalTurns,
                        resolvedRequests: node.resolvedRequests,
                        confirmedDelivery: node.confirmedDelivery
                    )
                    for t in nextState.threads.values {
                        nextNode.maxTurnOrdByThread[t.id] = max(nextNode.maxTurnOrdByThread[t.id] ?? 0, t.nextTurnOrdinal)
                        nextNode.maxItemOrdByThread[t.id] = max(nextNode.maxItemOrdByThread[t.id] ?? 0, t.nextItemOrdinal)
                    }
                    for turn in nextState.turns.values where turn.status.isTerminal {
                        let count = nextState.items.values.filter { $0.turnID == turn.id }.count
                        nextNode.terminalTurns[turn.id] = (turn.status, count)
                    }
                    for req in nextState.requests.values {
                        if req.status != .open { nextNode.resolvedRequests.insert(req.id) }
                        if req.resolution?.delivery == .confirmed { nextNode.confirmedDelivery.insert(req.id) }
                    }
                    queue.append(nextNode)
                }
            }
        }
        if !violationsByTag.isEmpty {
            let joined = violationsByTag.sorted(by: { $0.key < $1.key }).map(\.value).joined(separator: "\n")
            Issue.record("Engine BFS detected \(violationsByTag.count) distinct violation class(es) over \(visited.count) states:\n\(joined)")
        }
        #expect(visited.count >= 100, "Expected meaningful state exploration (explored \(visited.count) states)")
    }

    @Test("INV-05 counterexample regression: late requestOpened on .done thread is auto-cancelled without waitingRequest")
    func lateRequestOpenedOnDoneThreadAutoCancels() throws {
        var state = EngineState(config: EngineConfig(worktreesRoot: "/tmp/inv05-wt", scratchRoot: "/tmp/inv05-scratch"), bootID: "b-inv05")
        let instID = InstanceID("ins_inv05")
        var clock: TimeInterval = 1_760_000_000
        func step(_ cmd: Command, origin: Origin = .local) throws -> Decision {
            clock += 1
            let d = try Decider.decide(CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: clock), command: cmd), state: state)
            state = d.state
            return d
        }
        _ = try step(.upsertInstances([InstanceRecord(id: instID, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])]), origin: .system)
        guard case let .project(projID, _) = try step(.addProject(rootPath: "/tmp/inv05-proj", name: "app", git: GitInfo(isRepository: false))).result,
              case let .thread(tid, turnID?) = try step(.createThread(NewThread(projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: instID), runtimeMode: .auto, initialMessage: MessageInput(text: "go")))).result,
              let sessID = state.turns[turnID]?.sessionID else {
            Issue.record("Setup failed"); return
        }
        _ = try step(.agentEvents([
            AgentEventEnvelope(threadID: tid, sessionID: sessID, turnID: turnID, event: .sessionReady(nativeSessionID: "ns")),
            AgentEventEnvelope(threadID: tid, sessionID: sessID, turnID: turnID, event: .turnStarted(nativeTurnID: "nt")),
        ]), origin: .system)
        _ = try step(.setLifecycle(threadID: tid, lifecycle: .done, pinned: nil))

        let lateDec = try step(.agentEvents([
            AgentEventEnvelope(threadID: tid, sessionID: sessID, turnID: turnID, event: .requestOpened(AgentRequest(nativeID: "r-late", kind: .commandApproval, command: "ls"))),
        ]), origin: .system)

        #expect(state.openRequests(presentedIn: tid).isEmpty)
        let cancelled = state.requests.values.first { $0.nativeID == "r-late" }
        #expect(cancelled?.status == .cancelled)
        #expect(cancelled?.cancelReason == "thread_done")
        let deliveredCancel = lateDec.outbox.contains {
            if case let .deliverDecision(_, _, nativeID, _, decision) = $0.effect {
                return nativeID == "r-late" && decision.kind == .cancel
            }
            return false
        }
        #expect(deliveredCancel)
    }

    // MARK: - Action Generator

    private func enumeratedActions(
        state: EngineState,
        projectID: ProjectID,
        instID: InstanceID,
        rootThreadID: ThreadID
    ) -> [(String, Origin, Command)] {
        var actions: [(String, Origin, Command)] = []
        let sortedThreads = state.threads.values.sorted { ($0.createdAt, $0.id.rawValue) < ($1.createdAt, $1.id.rawValue) }

        if sortedThreads.count < 2 {
            actions.append((
                "createThread(T1)",
                .local,
                .createThread(NewThread(
                    projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: instID),
                    runtimeMode: .auto, initialMessage: MessageInput(text: "work")
                ))
            ))
            if let root = sortedThreads.first(where: { $0.id == rootThreadID }),
               let parentTurn = root.activeTurnID,
               let turn = state.turns[parentTurn], turn.status == .running,
               root.delegation == nil {
                let role = RoleAssignment(
                    id: "worker", selection: ModelSelection(instance: instID),
                    ceiling: .supervised, readOnly: true, isolated: false,
                    instructions: "Read only", concurrent: 1, fallback: false
                )
                let del = Delegation(parent: root.id, source: parentTurn, role: role, maxSeconds: 60, maxTokens: 1000)
                var spec = NewThread(
                    projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: instID),
                    runtimeMode: .supervised, initialMessage: MessageInput(text: "subtask")
                )
                spec.delegation = del
                actions.append(("delegate(worker)", .agent(root.id), .delegate(spec, maxDepth: 2, maxFanout: 1)))
            }
        }

        for (idx, t) in sortedThreads.enumerated() {
            let tag = "T\(idx)"
            if t.queuedTurnIDs.count < 2 && t.lifecycle != .done && t.lifecycle != .archived {
                actions.append(("sendQueue(\(tag))", .local, .sendMessage(threadID: t.id, message: MessageInput(text: "q"), delivery: .queue, route: nil)))
            }
            if t.activeTurnID != nil {
                actions.append(("sendSteer(\(tag))", .local, .sendMessage(threadID: t.id, message: MessageInput(text: "steer"), delivery: .steer, route: nil)))
                actions.append(("interrupt(\(tag))", .local, .interruptTurn(threadID: t.id)))
            }
            if let headQ = t.queuedTurnIDs.first {
                actions.append(("cancelQueued(\(tag))", .local, .cancelQueuedTurn(threadID: t.id, turnID: headQ, steer: false)))
            }
            if let activeID = t.activeTurnID, let activeTurn = state.turns[activeID], let sessID = activeTurn.sessionID ?? t.activeSessionID {
                switch activeTurn.status {
                case .starting:
                    actions.append(("turnStarted(\(tag))", .system, .agentEvents([
                        AgentEventEnvelope(threadID: t.id, sessionID: sessID, turnID: activeID, event: .sessionReady(nativeSessionID: "ns-\(idx)")),
                        AgentEventEnvelope(threadID: t.id, sessionID: sessID, turnID: activeID, event: .turnStarted(nativeTurnID: "nt-\(idx)")),
                    ])))
                case .running:
                    actions.append(("reqOpen(\(tag))", .system, .agentEvents([
                        AgentEventEnvelope(threadID: t.id, sessionID: sessID, turnID: activeID, event: .requestOpened(AgentRequest(nativeID: "r-\(activeID.rawValue)", kind: .commandApproval, command: "ls"))),
                    ])))
                    actions.append(("turnDone(\(tag))", .system, .agentEvents([
                        AgentEventEnvelope(threadID: t.id, sessionID: sessID, turnID: activeID, event: .turnCompleted(.completed)),
                    ])))
                    actions.append(("turnInt(\(tag))", .system, .agentEvents([
                        AgentEventEnvelope(threadID: t.id, sessionID: sessID, turnID: activeID, event: .turnCompleted(.interrupted)),
                    ])))
                case .waitingRequest:
                    actions.append(("turnDone(\(tag))", .system, .agentEvents([
                        AgentEventEnvelope(threadID: t.id, sessionID: sessID, turnID: activeID, event: .turnCompleted(.completed)),
                    ])))
                default: break
                }
            }
            if let settlingID = t.settlingTurnID {
                actions.append(("cpAfter(\(tag))", .system, .checkpointCaptured(threadID: t.id, turnID: settlingID, phase: .after, ref: "cp", stats: nil)))
            }
            for openReq in state.openRequests(presentedIn: t.id) {
                actions.append(("acceptReq(\(tag))", .local, .respondToRequest(requestID: openReq.id, decision: RequestDecision(kind: .accept))))
                actions.append(("declineReq(\(tag))", .local, .respondToRequest(requestID: openReq.id, decision: RequestDecision(kind: .decline, feedback: "no"))))
            }
            if t.lifecycle == .active {
                actions.append(("setLater(\(tag))", .local, .setLifecycle(threadID: t.id, lifecycle: .later, pinned: nil)))
                actions.append(("setDone(\(tag))", .local, .setLifecycle(threadID: t.id, lifecycle: .done, pinned: nil)))
            } else if t.lifecycle == .later {
                actions.append(("setActive(\(tag))", .local, .setLifecycle(threadID: t.id, lifecycle: .active, pinned: nil)))
            }
            if t.delegation == nil {
                actions.append(("modeFull(\(tag))", .local, .setSelection(threadID: t.id, selection: nil, runtimeMode: .fullAccess, workMode: nil)))
            }
        }
        actions.append(("recover", .system, .recoverAfterRestart))
        return actions
    }

    // MARK: - Invariants (INV-01..09)

    private func checkNodeInvariants(_ node: BFSNode) -> String? {
        let s = node.state

        // INV-02: Concurrency bounds
        if s.activeTurnCount > s.config.globalConcurrency {
            return "INV-02: activeTurnCount \(s.activeTurnCount) > globalConcurrency \(s.config.globalConcurrency)"
        }
        let projectIDs = Set(s.projects.keys)
        for pid in projectIDs {
            let pActive = s.activeTurnCount(projectID: pid)
            if pActive > s.config.perProjectConcurrency {
                return "INV-02: project \(pid) active turns \(pActive) > perProjectConcurrency \(s.config.perProjectConcurrency)"
            }
        }

        // Thread-level invariants
        for t in s.threads.values {
            // INV-01: Single active turn & disjoint deduplicated queuedTurnIDs
            if let active = t.activeTurnID {
                guard let turn = s.turns[active] else {
                    return "INV-01: thread \(t.id) references missing activeTurnID \(active)"
                }
                if turn.status.isTerminal {
                    return "INV-01: thread \(t.id) activeTurnID \(active) is terminal (\(turn.status))"
                }
                if t.queuedTurnIDs.contains(active) {
                    return "INV-01: thread \(t.id) activeTurnID \(active) also in queuedTurnIDs"
                }
            }
            if Set(t.queuedTurnIDs).count != t.queuedTurnIDs.count {
                return "INV-01: duplicate queuedTurnIDs on thread \(t.id)"
            }
            for qID in t.queuedTurnIDs {
                if s.turns[qID]?.status != .queued {
                    return "INV-01: queued turn \(qID) has status \(String(describing: s.turns[qID]?.status))"
                }
            }

            // INV-03: Item ordinals unique per thread
            let threadItems = s.items.values.filter { $0.threadID == t.id }
            if Set(threadItems.map(\.ordinal)).count != threadItems.count {
                return "INV-03: duplicate item ordinal in thread \(t.id)"
            }

            // INV-05: Done/Archived thread quiescence
            if t.lifecycle == .done || t.lifecycle == .archived {
                if !t.queuedTurnIDs.isEmpty {
                    return "INV-05: \(t.lifecycle) thread \(t.id) kept queued turns"
                }
                if !s.openRequests(presentedIn: t.id).isEmpty {
                    return "INV-05: \(t.lifecycle) thread \(t.id) kept open requests"
                }
                if t.activeTurnID == nil && t.settlingTurnID == nil {
                    if s.browserPages.values.contains(where: { $0.threadID == t.id && $0.status == .open }) {
                        return "INV-05: settled \(t.lifecycle) thread \(t.id) kept open browser pages"
                    }
                }
            }

            // INV-07: No wedged runnable queued head when concurrency capacity is free
            if t.lifecycle != .done && t.lifecycle != .archived,
               t.workspace.isReady,
               t.activeTurnID == nil,
               t.settlingTurnID == nil,
               let headID = t.queuedTurnIDs.first,
               let headTurn = s.turns[headID],
               let inst = s.instances[headTurn.selection.instance], inst.state.isRunnable,
               s.activeTurnCount < s.config.globalConcurrency,
               (t.projectID.map { s.activeTurnCount(projectID: $0) < s.config.perProjectConcurrency } ?? true) {
                return "INV-07: queued turn \(headID) wedged on runnable thread \(t.id) with spare capacity"
            }

            // INV-09: Delegation privilege containment
            if let del = t.delegation, let parent = s.threads[del.parent] {
                if t.runtimeMode > min(parent.runtimeMode, del.role.ceiling) {
                    return "INV-09: child \(t.id) runtimeMode \(t.runtimeMode) exceeded parent \(parent.runtimeMode) / ceiling \(del.role.ceiling)"
                }
            }
        }

        // INV-08: evictCold() never drops reachable active/waiting/queued/last turns, open requests, or inProgress items
        var evicted = s
        evicted.evictCold()
        for t in s.threads.values {
            if let a = t.activeTurnID, evicted.turns[a] == nil { return "INV-08: evictCold dropped activeTurnID" }
            if let st = t.settlingTurnID, evicted.turns[st] == nil { return "INV-08: evictCold dropped settlingTurnID" }
            for q in t.queuedTurnIDs where evicted.turns[q] == nil { return "INV-08: evictCold dropped queuedTurnID" }
            if t.lifecycle != .done && t.lifecycle != .archived, let l = t.lastTurnID, s.turns[l] != nil, evicted.turns[l] == nil {
                return "INV-08: evictCold dropped lastTurnID of non-done thread"
            }
        }
        for req in s.requests.values where req.status == .open && evicted.requests[req.id] == nil {
            return "INV-08: evictCold dropped open request"
        }
        for item in s.items.values where item.status == .inProgress && evicted.items[item.id] == nil {
            return "INV-08: evictCold dropped inProgress item"
        }
        return nil
    }

    private func checkTransitionInvariants(prev: BFSNode, next: EngineState, action: String, origin: Origin) -> String? {
        // INV-03: Monotonic ordinals
        for (tid, prevTurnOrd) in prev.maxTurnOrdByThread {
            if let t = next.threads[tid], t.nextTurnOrdinal < prevTurnOrd {
                return "INV-03: nextTurnOrdinal regressed on \(tid)"
            }
        }
        for (tid, prevItemOrd) in prev.maxItemOrdByThread {
            if let t = next.threads[tid], t.nextItemOrdinal < prevItemOrd {
                return "INV-03: nextItemOrdinal regressed on \(tid)"
            }
        }
        // INV-04: Terminal turns stay immutable
        for (turnID, snapshot) in prev.terminalTurns {
            if let cur = next.turns[turnID] {
                if !cur.status.isTerminal || cur.status != snapshot.status {
                    return "INV-04: terminal turn \(turnID) changed from \(snapshot.status) to \(cur.status)"
                }
                let newCount = next.items.values.filter { $0.turnID == turnID }.count
                if newCount > snapshot.itemCount {
                    return "INV-04: terminal turn \(turnID) gained items (\(snapshot.itemCount) -> \(newCount))"
                }
            }
        }
        // INV-06: Resolved requests never reopen & confirmed never downgrades
        for reqID in prev.resolvedRequests {
            if next.requests[reqID]?.status == .open {
                return "INV-06: resolved request \(reqID) reopened"
            }
        }
        for reqID in prev.confirmedDelivery {
            if let cur = next.requests[reqID], cur.resolution?.delivery != .confirmed {
                return "INV-06: confirmed delivery downgraded on \(reqID)"
            }
        }
        // INV-07 recover post-condition:
        // Previously-active turns must be settled (.interrupted), no .running/.waitingRequest turns survive,
        // and no open requests remain (pre-existing .queued turns may be promoted to .starting per recover() scheduleAfterSettlement).
        if action == "recover" {
            for (tid, turn) in prev.state.turns where turn.status.isActive {
                if next.turns[tid]?.status.isActive == true {
                    return "INV-07: recoverAfterRestart left previously-active turn \(tid) active (\(next.turns[tid]!.status))"
                }
            }
            if next.turns.values.contains(where: { $0.status == .running || $0.status == .waitingRequest }) {
                return "INV-07: recoverAfterRestart left running or waitingRequest turn"
            }
            if next.requests.values.contains(where: { $0.status == .open }) {
                return "INV-07: recoverAfterRestart left open request"
            }
        }
        _ = origin
        return nil
    }

    // MARK: - Canonical State Fingerprint (modulo fresh TypeIDs & timestamps)

    private func canonicalKey(_ s: EngineState) -> String {
        let threads = s.threads.values.sorted { ($0.createdAt, $0.id.rawValue) < ($1.createdAt, $1.id.rawValue) }
        let tMap = Dictionary(uniqueKeysWithValues: threads.enumerated().map { ($0.element.id, "T\($0.offset)") })
        var turnMap: [TurnID: String] = [:]
        for t in threads {
            let tTurns = s.turns.values.filter { $0.threadID == t.id }.sorted { $0.ordinal < $1.ordinal }
            for (i, u) in tTurns.enumerated() { turnMap[u.id] = "\(tMap[t.id]!)U\(i)" }
        }
        let parts = threads.map { t -> String in
            let tid = tMap[t.id]!
            let a = t.activeTurnID.flatMap { turnMap[$0] } ?? "-"
            let st = t.settlingTurnID.flatMap { turnMap[$0] } ?? "-"
            let q = t.queuedTurnIDs.compactMap { turnMap[$0] }.joined(separator: ",")
            let aStat = t.activeTurnID.flatMap { s.turns[$0]?.status.rawValue } ?? "-"
            let openReqs = s.openRequests(presentedIn: t.id).count
            let del = t.delegation == nil ? "root" : "del"
            return "\(tid):\(t.lifecycle.rawValue):\(t.runtimeMode.rawValue):\(del):\(a)(\(aStat)):\(st):[\(q)]:r\(openReqs)"
        }
        return parts.joined(separator: "|")
    }
}
