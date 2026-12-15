import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("BrowserModelCheckerTests")
struct BrowserModelCheckerTests {
    private struct BFSNode {
        var state: EngineState
        var clock: TimeInterval
        var trace: [String]
    }

    @Test("T2.2 / INV-10..15 & Suspect-1..3: Bounded BFS model check of BrowserDecider control & lifecycle state machine")
    func boundedBrowserDeciderBFS() throws {
        let initialTime: TimeInterval = 1_760_000_000
        var baseState = EngineState(config: EngineConfig(worktreesRoot: "/tmp/bmc-wt", scratchRoot: "/tmp/bmc-scratch"), bootID: "bmc-boot")

        let instID = InstanceID("ins_bmc_0")
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        caps.steer = true
        caps.resume = true

        var t0 = initialTime
        func seed(_ cmd: Command, origin: Origin = .local) throws -> Decision {
            t0 += 1
            let env = CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: t0), command: cmd)
            let d = try Decider.decide(env, state: baseState)
            baseState = d.state
            return d
        }

        _ = try seed(.upsertInstances([InstanceRecord(
            id: instID, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: caps, models: []
        )]), origin: .system)
        let projDec = try seed(.addProject(
            rootPath: "/Users/me/src/app",
            name: "app",
            git: GitInfo(isRepository: false, defaultBranch: nil, currentBranch: nil)
        ))
        guard case let .project(projID, _) = projDec.result else {
            Issue.record("Failed to seed project")
            return
        }
        let threadDec = try seed(.createThread(NewThread(
            projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: instID),
            runtimeMode: .auto, initialMessage: MessageInput(text: "browse")
        )))
        guard case let .thread(threadID, firstTurnOpt) = threadDec.result,
              let firstTurn = firstTurnOpt else {
            Issue.record("Failed to seed thread")
            return
        }
        let agentPage = SurfaceID("srf_agent_0")
        let userPage = SurfaceID("srf_user_0")
        _ = try seed(.browser(.pageOpened(BrowserPageSeed(
            id: agentPage, threadID: threadID, origin: .agent, url: "https://example.com/a", ephemeral: true
        ))), origin: .agent(threadID))
        _ = try seed(.browser(.pageOpened(BrowserPageSeed(
            id: userPage, threadID: threadID, origin: .user, url: "https://example.com/u"
        ))), origin: .local)

        var runningBase = baseState
        if let sess = runningBase.turns[firstTurn]?.sessionID {
            t0 += 1
            runningBase = try Decider.decide(
                CommandEnvelope(id: CommandID.make(), origin: .system, issuedAt: Date(timeIntervalSince1970: t0), command: .agentEvents([
                    AgentEventEnvelope(threadID: threadID, sessionID: sess, turnID: firstTurn, event: .sessionReady(nativeSessionID: "ns")),
                    AgentEventEnvelope(threadID: threadID, sessionID: sess, turnID: firstTurn, event: .turnStarted(nativeTurnID: "nt")),
                ])),
                state: runningBase
            ).state
        }

        // Seed BFS from BOTH `.starting` active turn (to explore Suspect-2) and `.running` active turn
        let startNodes = [
            BFSNode(state: baseState, clock: t0, trace: ["seed(starting)"]),
            BFSNode(state: runningBase, clock: t0 + 1, trace: ["seed(running)"]),
        ]

        var queue = startNodes
        var visited: Set<String> = Set(startNodes.map { canonicalKey($0.state, threadID: threadID) })
        let maxStates = 1_500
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

            if let v = checkStateInvariants(node.state, threadID: threadID, trace: node.trace) {
                recordViolation(v)
            }
            guard node.trace.count < maxDepth else { continue }

            let candidates = enumeratedBrowserActions(
                state: node.state,
                threadID: threadID,
                agentPage: agentPage,
                userPage: userPage,
                instID: instID
            )
            for (label, origin, cmd) in candidates {
                let nextClock = node.clock + 1
                let env = CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: nextClock), command: cmd)
                let prevSpace = node.state.browserSpaces[threadID]
                let prevThread = node.state.threads[threadID]
                let prevPages = node.state.browserPages

                let decision: Decision
                do {
                    decision = try Decider.decide(env, state: node.state)
                } catch {
                    // Assert INV-10 rejects while waitingHandback / explicit human hold cleanly
                    continue
                }

                let nextState = decision.state
                if let tv = checkTransition(
                    prev: node.state,
                    prevSpace: prevSpace,
                    prevThread: prevThread,
                    prevPages: prevPages,
                    next: nextState,
                    threadID: threadID,
                    action: label
                ) {
                    recordViolation("[\((node.trace + [label]).joined(separator: " -> "))] \(tv)")
                }

                let key = canonicalKey(nextState, threadID: threadID)
                if visited.insert(key).inserted {
                    queue.append(BFSNode(state: nextState, clock: nextClock, trace: node.trace + [label]))
                }
            }
        }

        if !violationsByTag.isEmpty {
            let joined = violationsByTag.sorted(by: { $0.key < $1.key }).map(\.value).joined(separator: "\n")
            Issue.record("Browser BFS detected \(violationsByTag.count) distinct violation class(es) over \(visited.count) states:\n\(joined)")
        }
        #expect(visited.count >= 80, "Expected meaningful browser BFS coverage (explored \(visited.count) states)")
    }

    private func enumeratedBrowserActions(
        state: EngineState,
        threadID: ThreadID,
        agentPage: SurfaceID,
        userPage: SurfaceID,
        instID: InstanceID
    ) -> [(String, Origin, Command)] {
        var out: [(String, Origin, Command)] = []
        let t = state.threads[threadID]

        // Agent browser commands
        out.append(("acquire", .agent(threadID), .browser(.acquire(thread: threadID))))
        out.append(("markDeliverable", .agent(threadID), .browser(.markPage(page: agentPage, mark: .deliverable, ephemeral: false))))
        out.append(("handoff", .agent(threadID), .browser(.handoff(thread: threadID, reason: "2FA", note: nil))))
        out.append(("finish", .agent(threadID), .browser(.finish(thread: threadID, keep: [], outcome: "ok", note: nil))))
        out.append(("requestSite", .agent(threadID), .browser(.requestSite(thread: threadID, site: "docs.example.com"))))
        out.append(("refused", .system, .browser(.refused(thread: threadID, code: "browser.control_taken"))))

        // Human viewer commands
        out.append(("takeover", .local, .browser(.takeover(thread: threadID))))
        out.append(("handBack", .local, .browser(.handBack(thread: threadID, activePage: userPage))))
        out.append(("end", .local, .browser(.end(thread: threadID))))
        out.append(("viewerGone", .system, .browser(.viewerGone(thread: threadID))))
        out.append(("humanInput", .local, .browser(.humanInput(page: userPage))))
        out.append(("humanIdle", .system, .browser(.humanIdle(thread: threadID))))

        // Request resolution & thread lifecycle / turn events
        for req in state.openRequests(presentedIn: threadID) {
            out.append(("acceptReq", .local, .respondToRequest(requestID: req.id, decision: RequestDecision(kind: .accept))))
            out.append(("declineReq", .local, .respondToRequest(requestID: req.id, decision: RequestDecision(kind: .decline))))
        }
        if let activeID = t?.activeTurnID, let activeTurn = state.turns[activeID], let sessID = activeTurn.sessionID ?? t?.activeSessionID {
            if activeTurn.status == .starting {
                out.append(("turnStarted", .system, .agentEvents([
                    AgentEventEnvelope(threadID: threadID, sessionID: sessID, turnID: activeID, event: .sessionReady(nativeSessionID: "ns")),
                    AgentEventEnvelope(threadID: threadID, sessionID: sessID, turnID: activeID, event: .turnStarted(nativeTurnID: "nt")),
                ])))
            } else if !activeTurn.status.isTerminal {
                out.append(("turnCompleted", .system, .agentEvents([
                    AgentEventEnvelope(threadID: threadID, sessionID: sessID, turnID: activeID, event: .turnCompleted(.completed)),
                ])))
            }
        } else if t?.lifecycle != .done && t?.lifecycle != .archived {
            out.append(("sendMessage", .local, .sendMessage(threadID: threadID, message: MessageInput(text: "next"), delivery: .queue, route: nil)))
        }

        if t?.lifecycle == .active {
            out.append(("setLater", .local, .setLifecycle(threadID: threadID, lifecycle: .later, pinned: nil)))
            out.append(("setDone", .local, .setLifecycle(threadID: threadID, lifecycle: .done, pinned: nil)))
        } else if t?.lifecycle == .later {
            out.append(("setActive", .local, .setLifecycle(threadID: threadID, lifecycle: .active, pinned: nil)))
        }
        _ = instID
        return out
    }

    private func checkStateInvariants(_ s: EngineState, threadID: ThreadID, trace: [String]) -> String? {
        guard let thread = s.threads[threadID], let space = s.browserSpaces[threadID] else { return nil }

        // Suspect-1b: A `.done`/`.archived` thread's space must stay `.ended`
        if (thread.lifecycle == .done || thread.lifecycle == .archived) && space.lifecycle != .ended {
            return "Suspect-1b [\(trace.joined(separator: " -> "))]: \(thread.lifecycle) thread has active browser space \(space.lifecycle)"
        }

        // Suspect-2: Single active/resumed turn invariant — handBack never duplicates surface.returned queued turns or schedules them on .done/.archived
        let returnQueued = thread.queuedTurnIDs.filter { tid in
            let itemIDs = s.turns[tid]?.inputItemIDs ?? []
            return itemIDs.contains { s.items[$0]?.notice?.code == "surface.returned" }
        }
        if returnQueued.count > 1 {
            return "Suspect-2 [\(trace.joined(separator: " -> "))]: duplicate queued surface.returned turns (\(returnQueued.count))"
        }
        let hasReturnedNotice = (thread.activeTurnID.flatMap { s.turns[$0]?.inputItemIDs } ?? [])
            .contains { s.items[$0]?.notice?.code == "surface.returned" }
            || thread.queuedTurnIDs.contains { tid in
                (s.turns[tid]?.inputItemIDs ?? []).contains { s.items[$0]?.notice?.code == "surface.returned" }
            }
        if (thread.lifecycle == .done || thread.lifecycle == .archived) && hasReturnedNotice {
            return "Suspect-2 [\(trace.joined(separator: " -> "))]: surface.returned scheduled on \(thread.lifecycle) thread"
        }

        // Suspect-3: No cancelled request dangling inside space.siteRequests / accessRequests
        for (_, reqID) in space.siteRequests {
            if let req = s.requests[reqID], req.status == .cancelled {
                return "Suspect-3 [\(trace.joined(separator: " -> "))]: cancelled request \(reqID) still dangling in space.siteRequests"
            }
        }
        if let hReq = space.handoffRequestID, let req = s.requests[hReq], req.status == .cancelled {
            return "Suspect-3 [\(trace.joined(separator: " -> "))]: cancelled request \(hReq) still dangling in space.handoffRequestID"
        }
        return nil
    }

    private func checkTransition(
        prev: EngineState,
        prevSpace: BrowserSpaceRecord?,
        prevThread: ThreadRecord?,
        prevPages: [SurfaceID: BrowserPageRecord],
        next: EngineState,
        threadID: ThreadID,
        action: String
    ) -> String? {
        guard let nextSpace = next.browserSpaces[threadID] else { return nil }

        // Suspect-1a (transition): handBack emitting surface.returned (resumeTurn or steerTurn) must wake a .later thread to .active
        if action == "handBack", let nt = next.threads[threadID], nt.lifecycle == .later {
            let prevReturnedCount = prev.items.values.count(where: { $0.threadID == threadID && $0.notice?.code == "surface.returned" })
            let nextReturnedCount = next.items.values.count(where: { $0.threadID == threadID && $0.notice?.code == "surface.returned" })
            if nextReturnedCount > prevReturnedCount {
                return "Suspect-1: handBack emitted surface.returned on .later thread without waking"
            }
        }

        // INV-10: Agent control ops must NOT succeed when prevSpace was explicit human or waitingHandback
        if let ps = prevSpace, ps.controller.isExplicitHuman || ps.waitingHandback {
            if ["acquire", "markDeliverable", "handoff", "finish"].contains(action) {
                return "INV-10: agent command '\(action)' succeeded during explicit human hold / waitingHandback"
            }
        }

        // INV-11: Epoch monotonicity across explicit human transitions
        if let ps = prevSpace {
            if nextSpace.epoch < ps.epoch {
                return "INV-11: epoch decreased from \(ps.epoch) to \(nextSpace.epoch)"
            }
            let enteredOrLeftExplicitHuman = ps.controller.isExplicitHuman != nextSpace.controller.isExplicitHuman
            if enteredOrLeftExplicitHuman && nextSpace.epoch <= ps.epoch {
                return "INV-11: controller changed between \(ps.controller) and \(nextSpace.controller) without incrementing epoch (\(ps.epoch) -> \(nextSpace.epoch))"
            }
        }

        // INV-15: Completing an active turn releases `.agent` control and preserves `.user` / `.deliverable` pages
        if action == "turnCompleted" {
            if case .agent = nextSpace.controller {
                return "INV-15: turnCompleted left space controller as .agent"
            }
            for (pid, pPrev) in prevPages where pPrev.threadID == threadID && pPrev.status == .open {
                if (pPrev.origin == .user || pPrev.lifecycleMark == .deliverable),
                   next.browserPages[pid]?.status == .closed {
                    return "INV-15: turnCompleted closed .user / .deliverable page \(pid)"
                }
            }
        }
        _ = prev; _ = prevThread
        return nil
    }

    private func canonicalKey(_ s: EngineState, threadID: ThreadID) -> String {
        guard let t = s.threads[threadID], let sp = s.browserSpaces[threadID] else { return "empty" }
        let activeStat = t.activeTurnID.flatMap { s.turns[$0]?.status.rawValue } ?? "-"
        let pages = s.browserPages.values.sorted { $0.id.rawValue < $1.id.rawValue }.map {
            "\($0.origin.rawValue):\($0.status.rawValue):\($0.lifecycleMark?.rawValue ?? "-"):\($0.humanTouched)"
        }.joined(separator: ",")
        let reqs = s.openRequests(presentedIn: threadID).map(\.kind.rawValue).sorted().joined(separator: ",")
        let ctrl: String = switch sp.controller {
        case .none: "none"
        case .agent: "agent"
        case .human(.implicit): "h_imp"
        case .human(.takeover): "h_take"
        case .human(.handoff): "h_hand"
        }
        return "\(t.lifecycle.rawValue)|\(ctrl)|\(sp.lifecycle.rawValue)|wh:\(sp.waitingHandback)|ref:\(sp.refusals)|t:\(activeStat)|q:\(t.queuedTurnIDs.count)|sr:\(sp.siteRequests.count)|reqs:[\(reqs)]|p:[\(pages)]"
    }

    @Test("Suspect-1a/1b & Suspect-3 explicit counterexample regressions")
    func browserCounterexampleRegressions() throws {
        var clock: TimeInterval = 1_760_000_000
        var state = EngineState(config: EngineConfig(worktreesRoot: "/tmp/br-wt", scratchRoot: "/tmp/br-scratch"), bootID: "b-reg")
        let instID = InstanceID("ins_br_reg")
        func step(_ cmd: Command, origin: Origin = .local) throws -> Decision {
            clock += 1
            let d = try Decider.decide(CommandEnvelope(id: CommandID.make(), origin: origin, issuedAt: Date(timeIntervalSince1970: clock), command: cmd), state: state)
            state = d.state
            return d
        }
        _ = try step(.upsertInstances([InstanceRecord(id: instID, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: Capabilities(), models: [])]), origin: .system)
        guard case let .project(projID, _) = try step(.addProject(rootPath: "/tmp/br-proj", name: "app", git: GitInfo(isRepository: false))).result else {
            Issue.record("Missing project"); return
        }

        // 1) Suspect-1b & Suspect-3 via setDone: done thread rejects acquire and clears siteRequests
        guard case let .thread(tid1, turn1?) = try step(.createThread(NewThread(projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: instID), runtimeMode: .auto, initialMessage: MessageInput(text: "b1")))).result else {
            Issue.record("Missing tid1"); return
        }
        _ = try step(.browser(.requestSite(thread: tid1, site: "docs.example.com")), origin: .agent(tid1))
        #expect(state.browserSpaces[tid1]?.siteRequests["docs.example.com"] != nil)
        _ = try step(.setLifecycle(threadID: tid1, lifecycle: .done, pinned: nil))
        #expect(state.browserSpaces[tid1]?.siteRequests["docs.example.com"] == nil)
        #expect(state.browserSpaces[tid1]?.lifecycle == .ended)
        do {
            _ = try step(.browser(.acquire(thread: tid1)), origin: .agent(tid1))
            Issue.record("Expected acquire on .done thread to throw browser.space_ended")
        } catch let err as DomainError {
            #expect(err.code == "browser.space_ended")
        }
        _ = turn1

        // 2) Suspect-3 via turnCompleted: ending a turn clears dangling siteRequests
        guard case let .thread(tid2, turn2?) = try step(.createThread(NewThread(projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: instID), runtimeMode: .auto, initialMessage: MessageInput(text: "b2")))).result,
              let sess2 = state.turns[turn2]?.sessionID else {
            Issue.record("Missing tid2"); return
        }
        _ = try step(.browser(.requestSite(thread: tid2, site: "api.example.com")), origin: .agent(tid2))
        #expect(state.browserSpaces[tid2]?.siteRequests["api.example.com"] != nil)
        _ = try step(.agentEvents([
            AgentEventEnvelope(threadID: tid2, sessionID: sess2, turnID: turn2, event: .sessionReady(nativeSessionID: "ns")),
            AgentEventEnvelope(threadID: tid2, sessionID: sess2, turnID: turn2, event: .turnCompleted(.completed)),
        ]), origin: .system)
        #expect(state.browserSpaces[tid2]?.siteRequests["api.example.com"] == nil)

        // 3) Suspect-1a: takeover -> refused(browser.control_taken) -> setLater -> handBack wakes thread to .active
        guard case let .thread(tid3, turn3?) = try step(.createThread(NewThread(projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: instID), runtimeMode: .auto, initialMessage: MessageInput(text: "b3")))).result,
              let sess3 = state.turns[turn3]?.sessionID else {
            Issue.record("Missing tid3"); return
        }
        let userPage = SurfaceID("srf_u3")
        _ = try step(.browser(.pageOpened(BrowserPageSeed(id: userPage, threadID: tid3, origin: .user, url: "https://example.com"))), origin: .local)
        _ = try step(.agentEvents([
            AgentEventEnvelope(threadID: tid3, sessionID: sess3, turnID: turn3, event: .sessionReady(nativeSessionID: "ns3")),
            AgentEventEnvelope(threadID: tid3, sessionID: sess3, turnID: turn3, event: .turnStarted(nativeTurnID: "nt3")),
        ]), origin: .system)
        _ = try step(.browser(.takeover(thread: tid3)), origin: .local)
        _ = try step(.browser(.refused(thread: tid3, code: "browser.control_taken")), origin: .system)
        _ = try step(.agentEvents([
            AgentEventEnvelope(threadID: tid3, sessionID: sess3, turnID: turn3, event: .turnCompleted(.completed)),
        ]), origin: .system)
        _ = try step(.setLifecycle(threadID: tid3, lifecycle: .later, pinned: nil))
        #expect(state.threads[tid3]?.lifecycle == .later)
        #expect(state.browserSpaces[tid3]?.waitingHandback == true)

        _ = try step(.browser(.handBack(thread: tid3, activePage: userPage)), origin: .local)
        #expect(state.threads[tid3]?.lifecycle == .active)
        let hasReturned = state.items.values.contains { $0.threadID == tid3 && $0.notice?.code == "surface.returned" }
        #expect(hasReturned)

        // 4) Suspect-1a via steerTurn: seed(running) -> finish -> setLater -> handBack wakes thread to .active and emits .steerTurn
        let steerInst = InstanceID("ins_br_steer")
        var steerCaps = Capabilities()
        steerCaps.steer = true
        _ = try step(.upsertInstances([InstanceRecord(id: steerInst, driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: steerCaps, models: [])]), origin: .system)
        guard case let .thread(tid4, turn4?) = try step(.createThread(NewThread(projectID: projID, workspaceMode: .main, selection: ModelSelection(instance: steerInst), runtimeMode: .auto, initialMessage: MessageInput(text: "b4")))).result,
              let sess4 = state.turns[turn4]?.sessionID else {
            Issue.record("Missing tid4"); return
        }
        _ = try step(.agentEvents([
            AgentEventEnvelope(threadID: tid4, sessionID: sess4, turnID: turn4, event: .sessionReady(nativeSessionID: "ns4")),
            AgentEventEnvelope(threadID: tid4, sessionID: sess4, turnID: turn4, event: .turnStarted(nativeTurnID: "nt4")),
        ]), origin: .system)
        _ = try step(.browser(.finish(thread: tid4, keep: [], outcome: "ok", note: nil)), origin: .agent(tid4))
        _ = try step(.setLifecycle(threadID: tid4, lifecycle: .later, pinned: nil))
        #expect(state.threads[tid4]?.lifecycle == .later)
        let hbSteer = try step(.browser(.handBack(thread: tid4, activePage: nil)), origin: .local)
        #expect(state.threads[tid4]?.lifecycle == .active)
        let emittedSteer = hbSteer.outbox.contains {
            if case let .steerTurn(_, tid, _) = $0.effect { return tid == turn4 }
            return false
        }
        #expect(emittedSteer)
    }
}
