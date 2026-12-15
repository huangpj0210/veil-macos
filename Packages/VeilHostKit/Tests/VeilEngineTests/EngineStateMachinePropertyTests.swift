import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("EngineStateMachinePropertyTests")
struct EngineStateMachinePropertyTests {
    private enum LateEvent { case textDelta, cmdDelta, itemStarted, planUpdated, requestOpened, contextUpdated }
    private enum DeliveryOp { case delivered(DecisionDelivery), confirmed, recover }

    private struct TerminalSample {
        var outcome: TurnOutcome
        var seq: [LateEvent]
    }

    private struct RecoverSample {
        var includeHostReq: Bool
        var markFirstDone: Bool
        var openBrowserPage: Bool
        var callDismissRestartInterruption: Bool
    }

    private struct ForkSample {
        var preForkMsgs: Int
        var postForkParentMsgs: Int
        var childMsgs: Int
    }

    private struct EvictionSample {
        var completedThreads: Int
        var queuedCount: Int
    }

    private struct LifecycleSample {
        var steerSupport: Bool
        var cancelInsteadOfDecline: Bool
        var feedback: String
    }

    // MARK: - BUG-02 / INV-04: Terminal Turn Item Freeze

    @Test("BUG-02 / INV-04: Post-terminal events never add items or open requests while contextUpdated may land")
    func terminalTurnFreezesItems() throws {
        try PropCheck.forAll("BUG-02.terminalTurnFreeze", iterations: 60) { rng -> TerminalSample in
            let outcome: TurnOutcome = rng.pick([.completed, .interrupted, .failed(DomainError("provider.failed"))])
            let count = rng.nextInt(in: 2...8)
            let seq: [LateEvent] = (0..<count).map { _ in
                rng.pick([.textDelta, .cmdDelta, .itemStarted, .planUpdated, .requestOpened, .contextUpdated])
            }
            return TerminalSample(outcome: outcome, seq: seq)
        } check: { sample in
            var h = Harness()
            let project = try h.addProject()
            let (thread, turnOpt) = try h.createThread(project: project)
            guard let turn = turnOpt else { return "Missing turn" }
            try h.agent(thread, turn,
                        .sessionReady(nativeSessionID: "s1"),
                        .turnStarted(nativeTurnID: "t1"),
                        .itemStarted(AgentItem(nativeID: "m1", kind: .assistantMessage, text: "done")),
                        .itemCompleted(AgentItem(nativeID: "m1", kind: .assistantMessage, text: "done")),
                        .turnCompleted(sample.outcome))

            let countBefore = h.state.items.values.filter { $0.threadID == thread }.count
            let statusBefore = h.turn(turn).status

            for (idx, ev) in sample.seq.enumerated() {
                let mapped: AgentEvent = switch ev {
                case .textDelta: .textDelta(nativeItemID: "late-\(idx)", kind: .assistantMessage, text: "leak")
                case .cmdDelta: .commandOutputDelta(nativeItemID: "cmd-\(idx)", chunk: "out")
                case .itemStarted: .itemStarted(AgentItem(nativeID: "item-\(idx)", kind: .command, command: CommandDetails(command: "ls")))
                case .planUpdated: .planUpdated(PlanDetails(steps: [PlanDetails.Step(text: "x", status: .inProgress)]))
                case .requestOpened: .requestOpened(AgentRequest(nativeID: "req-\(idx)", kind: .commandApproval, command: "rm"))
                case .contextUpdated: .contextUpdated(ContextUsage(usedTokens: UInt64(100 + idx), windowTokens: 1000))
                }
                try h.agent(thread, turn, mapped)
            }

            let itemsNow = h.state.items.values.filter { $0.threadID == thread }
            if itemsNow.count != countBefore {
                return "Terminal turn grew items from \(countBefore) to \(itemsNow.count)"
            }
            if itemsNow.contains(where: { $0.turnID == turn && $0.status == .inProgress }) {
                return "Terminal turn gained inProgress items"
            }
            if !h.state.openRequests(presentedIn: thread).isEmpty {
                return "Terminal turn opened new requests"
            }
            if h.turn(turn).status != statusBefore {
                return "Terminal turn status mutated after completion"
            }
            return nil
        }
    }

    // MARK: - BUG-03 & BUG-04: Recovery Completeness & Review Dismissal

    @Test("BUG-03 & BUG-04: recoverAfterRestart clears active turns, inProgress items, open requests, done pages; dismissRestartInterruption clears restart error")
    func recoveryCompletenessAndReviewDismissal() throws {
        try PropCheck.forAll("BUG-03_04.recover", iterations: 50) { rng -> RecoverSample in
            RecoverSample(
                includeHostReq: rng.nextBool(),
                markFirstDone: rng.nextBool(),
                openBrowserPage: rng.nextBool(),
                callDismissRestartInterruption: rng.nextBool()
            )
        } check: { sample in
            var h = Harness()
            let project = try h.addProject()
            let (t1, turn1Opt) = try h.createThread(project: project)
            let (t2, turn2Opt) = try h.createThread(project: project, message: "Second")
            guard let turn1 = turn1Opt, let turn2 = turn2Opt else { return "Missing turns" }

            try h.agent(t1, turn1,
                        .sessionReady(nativeSessionID: "s1"),
                        .turnStarted(nativeTurnID: "nt1"),
                        .itemStarted(AgentItem(nativeID: "reason1", kind: .reasoning, text: "thinking")),
                        .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "ls")))
            try h.agent(t2, turn2,
                        .sessionReady(nativeSessionID: "s2"),
                        .turnStarted(nativeTurnID: "nt2"),
                        .itemStarted(AgentItem(nativeID: "msg2", kind: .assistantMessage, text: "partial")))
            if sample.includeHostReq {
                try h.run(.openHostRequest(threadID: t1, nativeID: "host-r", kind: .question, command: nil, cwd: nil, reason: "ask", paths: []), origin: .system)
            }
            if sample.openBrowserPage {
                try h.run(.browser(.pageOpened(BrowserPageSeed(id: SurfaceID.make(), threadID: t1, origin: .agent, url: "https://example.com"))))
            }
            if sample.markFirstDone {
                try h.run(.setLifecycle(threadID: t1, lifecycle: .done, pinned: nil))
            }

            try h.run(.recoverAfterRestart, origin: .system)

            if h.state.turns.values.contains(where: { $0.status.isActive }) {
                return "Active turn remained after recoverAfterRestart"
            }
            if h.state.items.values.contains(where: { $0.status == .inProgress }) {
                return "inProgress item remained after recoverAfterRestart"
            }
            if h.state.requests.values.contains(where: { $0.status == .open }) {
                return "Open request remained after recoverAfterRestart"
            }
            if sample.markFirstDone && h.state.browserPages.values.contains(where: { $0.threadID == t1 && $0.status == .open }) {
                return "Open page remained on done thread after recoverAfterRestart"
            }

            if sample.callDismissRestartInterruption {
                if h.turn(turn2).error?.code != VPErrorCode.turnInterruptedByRestart {
                    return "Expected turnInterruptedByRestart error on recovered t2"
                }
                try h.run(.dismissRestartInterruption(threadID: t2))
                if h.turn(turn2).error != nil {
                    return "dismissRestartInterruption failed to clear turnInterruptedByRestart error"
                }
            }
            return nil
        }
    }

    // MARK: - BUG-05: Fork Cutoff & Timeline Monotonicity

    @Test("BUG-05: Forked threads see parent items strictly <= forkedUpToOrdinal across snapshot, page, and search")
    func forkCutoffAndOrdinalMonotonicity() throws {
        try PropCheck.forAll("BUG-05.forkCutoff", iterations: 30) { rng -> ForkSample in
            ForkSample(
                preForkMsgs: rng.nextInt(in: 1...3),
                postForkParentMsgs: rng.nextInt(in: 1...3),
                childMsgs: rng.nextInt(in: 1...3)
            )
        } check: { sample in
            let dir = NSTemporaryDirectory() + "veil-prop-fork-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: dir) }

            let store = try EngineStore(path: dir + "/host.sqlite")
            let cfg = EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch")
            var state = try store.load(config: cfg, bootID: "boot-fork").state

            func apply(_ cmd: Command, now: TimeInterval) throws -> (Decision, CommandReceipt) {
                let env = CommandEnvelope(id: CommandID.make(), origin: .local, issuedAt: Date(timeIntervalSince1970: now), command: cmd)
                let d = try Decider.decide(env, state: state)
                let committed = try store.commit(envelope: env, decision: d)
                state = d.state
                return (d, committed.receipt)
            }

            let inst = InstanceID.make()
            var forkCaps = Capabilities(permissionModes: [.supervised, .auto])
            forkCaps.fork = true
            _ = try apply(.upsertInstances([InstanceRecord(
                id: inst, driver: "replay", authMode: .vendorCLI, state: .ready,
                capabilities: forkCaps, models: []
            )]), now: 1)
            let (_, projRec) = try apply(.addProject(rootPath: dir + "/app", name: "app", git: GitInfo(isRepository: false)), now: 2)
            guard case let .project(projectID, _) = projRec.result else { return "Missing project" }

            let (_, thRec) = try apply(.createThread(NewThread(
                projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: inst),
                runtimeMode: .auto, initialMessage: MessageInput(text: "pre-0")
            )), now: 3)
            guard case let .thread(parentID, _) = thRec.result else { return "Missing parent thread" }

            var now = 4.0
            for i in 1..<sample.preForkMsgs {
                now += 1
                _ = try apply(.sendMessage(threadID: parentID, message: MessageInput(text: "pre-\(i)"), delivery: .queue, route: nil), now: now)
            }
            let cutoffOrdinal = state.items.values.filter { $0.threadID == parentID }.map(\.ordinal).max() ?? 0

            now += 1
            let (_, forkRec) = try apply(.createThread(NewThread(
                projectID: projectID, workspaceMode: .main, selection: ModelSelection(instance: inst),
                runtimeMode: .auto, forkedFromThreadID: parentID, forkedUpToOrdinal: cutoffOrdinal
            )), now: now)
            guard case let .thread(childID, _) = forkRec.result else { return "Missing child thread" }

            for i in 0..<sample.postForkParentMsgs {
                now += 1
                _ = try apply(.sendMessage(threadID: parentID, message: MessageInput(text: "POSTPARENT-\(i)"), delivery: .queue, route: nil), now: now)
            }
            for i in 0..<sample.childMsgs {
                now += 1
                _ = try apply(.sendMessage(threadID: childID, message: MessageInput(text: "CHILD-\(i)"), delivery: .queue, route: nil), now: now)
            }

            guard let snap = try store.threadSnapshot(childID, window: 100, maxTextBytes: 16_384) else {
                return "Child snapshot returned nil"
            }
            let page = try store.items(in: childID, before: nil, limit: 100, maxTextBytes: 16_384)
            let search = try store.readTimeline(in: childID, query: "POSTPARENT", limit: 100, maxTextBytes: 16_384)

            if !search.items.isEmpty {
                return "readTimeline on child leaked post-fork parent items: \(search.items.count)"
            }
            for items in [snap.items, page.items] {
                var prevOrdinal: UInt64 = 0
                for entry in items {
                    if entry.item.threadID == parentID && entry.item.ordinal > cutoffOrdinal {
                        return "Child saw parent item \(entry.item.ordinal) > cutoff \(cutoffOrdinal)"
                    }
                    if entry.text.contains("POSTPARENT") {
                        return "Child item text leaked POSTPARENT: \(entry.text)"
                    }
                    if entry.item.ordinal <= prevOrdinal {
                        return "Non-monotonic item ordinals in child: \(prevOrdinal) then \(entry.item.ordinal)"
                    }
                    prevOrdinal = entry.item.ordinal
                }
            }
            return nil
        }
    }

    // MARK: - BUG-06, BUG-07, BUG-08, BUG-10, BUG-11, BUG-12, BUG-13, BUG-14

    @Test("BUG-07: Secret QuestionRecord answers never persist plaintext in RequestRecord but travel in deliverDecision")
    func secretQuestionRedaction() throws {
        try PropCheck.forAll("BUG-07.secretRedaction", iterations: 80) { rng -> String in
            "sk-secret-\(rng.nextString(lengthRange: 6...16, alphabet: Array("abcdefghijklmnopqrstuvwxyz0123456789")))"
        } check: { secretValue in
            var h = Harness()
            let project = try h.addProject()
            let (thread, turnOpt) = try h.createThread(project: project)
            guard let turn = turnOpt else { return "Missing turn" }
            let q = QuestionRecord(id: "api_key", header: "Key", text: "Enter API key", options: [], allowOther: true, secret: true)
            try h.agent(thread, turn,
                        .sessionReady(nativeSessionID: "s"),
                        .turnStarted(nativeTurnID: "t"),
                        .requestOpened(AgentRequest(nativeID: "q1", kind: .question, questions: [q])))
            guard let reqID = h.state.requests.values.first(where: { $0.threadID == thread && $0.status == .open })?.id else {
                return "Question request not opened"
            }
            let decision = RequestDecision(
                kind: .answer,
                answers: [RequestDecision.Answer(questionID: "api_key", values: [secretValue])]
            )
            let res = try h.run(.respondToRequest(requestID: reqID, decision: decision))
            let storedValues = res.state.requests[reqID]?.resolution?.decision.answers.flatMap(\.values) ?? ["unexpected"]
            if !storedValues.isEmpty {
                return "Secret answer persisted in RequestRecord.resolution: \(storedValues)"
            }
            let outboxHasSecret = res.outbox.contains { entry in
                if case let .deliverDecision(_, deliveredID, _, _, deliveredDecision) = entry.effect, deliveredID == reqID {
                    return deliveredDecision.answers.contains { $0.values == [secretValue] }
                }
                return false
            }
            if !outboxHasSecret {
                return "deliverDecision outbox did not carry raw secret value"
            }
            return nil
        }
    }

    @Test("BUG-10 / INV-06: Request delivery transitions never downgrade or reopen resolved requests")
    func requestDeliveryMonotonicity() throws {
        let deliveries: [DecisionDelivery] = [.pending, .sent, .failed, .uncertain, .confirmed]

        try PropCheck.forAll("BUG-10.deliveryDAG", iterations: 100) { rng -> [DeliveryOp] in
            (0..<rng.nextInt(in: 2...8)).map { _ in
                switch rng.nextInt(in: 0...2) {
                case 0: .delivered(rng.pick(deliveries))
                case 1: .confirmed
                default: .recover
                }
            }
        } check: { ops in
            var h = Harness()
            let project = try h.addProject()
            let (thread, turnOpt) = try h.createThread(project: project)
            guard let turn = turnOpt else { return "Missing turn" }
            try h.agent(thread, turn,
                        .sessionReady(nativeSessionID: "s"),
                        .turnStarted(nativeTurnID: "t"),
                        .requestOpened(AgentRequest(nativeID: "r1", kind: .commandApproval, command: "ls")))
            guard let reqID = h.state.requests.values.first(where: { $0.threadID == thread && $0.status == .open })?.id else {
                return "Missing request"
            }
            try h.run(.respondToRequest(requestID: reqID, decision: RequestDecision(kind: .accept)))

            var seenConfirmed = false
            for op in ops {
                switch op {
                case let .delivered(d):
                    try h.run(.decisionDelivered(requestID: reqID, delivery: d), origin: .system)
                case .confirmed:
                    try h.agent(thread, turn, .decisionConfirmed(reqID))
                case .recover:
                    try h.run(.recoverAfterRestart, origin: .system)
                }
                guard let req = h.state.requests[reqID] else { return "Request vanished" }
                if req.status != .resolved {
                    return "Resolved request reopened to \(req.status)"
                }
                let currentDelivery = req.resolution?.delivery
                if currentDelivery == .confirmed {
                    seenConfirmed = true
                } else if seenConfirmed {
                    return "Confirmed delivery downgraded to \(String(describing: currentDelivery))"
                }
            }
            return nil
        }
    }

    @Test("BUG-11 / INV-08: evictCold preserves reachable turns/requests/items and survives late events")
    func evictionPreservesReachableState() throws {
        try PropCheck.forAll("BUG-11.evictCold", iterations: 50) { rng -> EvictionSample in
            EvictionSample(
                completedThreads: rng.nextInt(in: 1...3),
                queuedCount: rng.nextInt(in: 0...3)
            )
        } check: { sample in
            var h = Harness(globalConcurrency: 1, perProject: 1)
            let project = try h.addProject()
            var completedTurns: [(ThreadID, TurnID)] = []
            for _ in 0..<sample.completedThreads {
                let (t, turnOpt) = try h.createThread(project: project, message: "c")
                guard let turn = turnOpt else { return "Missing turn" }
                try h.agent(t, turn, .sessionReady(nativeSessionID: "s-\(t)"), .turnStarted(nativeTurnID: "n"), .turnCompleted(.completed))
                completedTurns.append((t, turn))
            }

            let (busyThread, firstTurnOpt) = try h.createThread(project: project, message: "head")
            guard let firstTurn = firstTurnOpt else { return "Missing head turn" }
            try h.agent(busyThread, firstTurn,
                        .sessionReady(nativeSessionID: "s-busy"),
                        .turnStarted(nativeTurnID: "nb"),
                        .itemStarted(AgentItem(nativeID: "m1", kind: .assistantMessage, text: "wip")),
                        .requestOpened(AgentRequest(nativeID: "rb", kind: .commandApproval, command: "ls")))
            for i in 0..<sample.queuedCount {
                try h.run(.sendMessage(threadID: busyThread, message: MessageInput(text: "q-\(i)"), delivery: .queue, route: nil))
            }

            h.state.evictCold()

            if h.state.turns[firstTurn] == nil { return "Active turn evicted" }
            for qID in h.thread(busyThread).queuedTurnIDs where h.state.turns[qID] == nil {
                return "Queued turn evicted"
            }
            if !h.state.openRequests(presentedIn: busyThread).contains(where: { $0.status == .open }) {
                return "Open request evicted"
            }
            if !h.state.items.values.contains(where: { $0.turnID == firstTurn && $0.status == .inProgress }) {
                return "inProgress item evicted"
            }

            for (t, completedTurn) in completedTurns {
                _ = try h.run(.checkpointCaptured(threadID: t, turnID: completedTurn, phase: .after, ref: "ref", stats: nil, turnStats: nil), origin: .system)
            }
            return nil
        }
    }

    @Test("BUG-12 & BUG-13: Non-native decline feedback is never dropped and recordRollback is atomic")
    func declineFeedbackAndRollbackProperties() throws {
        try PropCheck.forAll("BUG-12_13.declineAndRollback", iterations: 40) { rng -> LifecycleSample in
            LifecycleSample(
                steerSupport: rng.nextBool(),
                cancelInsteadOfDecline: rng.nextBool(),
                feedback: "fix-" + rng.nextString(lengthRange: 3...8, alphabet: Array("abcdef"))
            )
        } check: { sample in
            var h = Harness(globalConcurrency: 2, perProject: 2)
            let inst = InstanceID.make()
            var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .auto, .fullAccess])
            caps.steer = sample.steerSupport
            caps.resume = true
            caps.rollback = true
            caps.declineFeedbackInApproval = false
            try h.run(.upsertInstances([InstanceRecord(
                id: inst, driver: "acp-prop", authMode: .vendorCLI, state: .ready, capabilities: caps, models: []
            )]), origin: .system)

            let project = try h.addProject()
            let (t, turn1Opt) = try h.createThread(project: project, mode: .main, message: "Start", instance: inst)
            guard let turn1 = turn1Opt else { return "Missing turn1" }
            try h.run(.checkpointCaptured(threadID: t, turnID: turn1, phase: .before, ref: "cp-before", stats: nil), origin: .system)
            try h.agent(t, turn1,
                        .sessionReady(nativeSessionID: "s1"),
                        .turnStarted(nativeTurnID: "nt1"),
                        .requestOpened(AgentRequest(nativeID: "req1", kind: .commandApproval, command: "npm test")))
            guard let reqID = h.state.openRequests(presentedIn: t).first?.id else { return "Missing open request" }

            // BUG-13: rollback rejected while busy
            do {
                try h.run(.recordRollback(threadID: t, targetTurnID: turn1, restoredCheckpoint: "cp0", safetyCheckpoint: nil, rolledBackTurns: 1), origin: .system)
                return "recordRollback succeeded while thread had active turn"
            } catch {}

            // BUG-12: non-native driver decline/cancel feedback must emit steer or queue follow-up
            let kind: DecisionKind = sample.cancelInsteadOfDecline ? .cancel : .decline
            let declineDec = try h.run(.respondToRequest(requestID: reqID, decision: RequestDecision(kind: kind, feedback: sample.feedback)))
            let emittedSteer = declineDec.outbox.contains { entry in
                if case .steerTurn = entry.effect { return true }
                return false
            }
            let queuedCount = declineDec.state.threads[t]?.queuedTurnIDs.count ?? 0
            if sample.steerSupport && !sample.cancelInsteadOfDecline {
                if !emittedSteer && queuedCount == 0 {
                    return "Feedback dropped on steerable non-native driver decline"
                }
            } else if queuedCount == 0 && !emittedSteer {
                return "Feedback dropped on cancel / non-steerable decline"
            }

            try h.agent(t, turn1, .turnCompleted(.completed))
            for qID in h.thread(t).queuedTurnIDs {
                try h.run(.cancelQueuedTurn(threadID: t, turnID: qID, steer: false))
            }
            if let activeAfter = h.thread(t).activeTurnID {
                try h.agent(t, activeAfter, .turnStarted(nativeTurnID: "nt2"), .turnCompleted(.completed))
            }
            try h.run(.checkpointCaptured(threadID: t, turnID: turn1, phase: .after, ref: "cp-after", stats: ChangeStats(files: 2, additions: 5, deletions: 1)), origin: .system)
            try h.run(.attributeChangedPaths(threadID: t, turnID: turn1, paths: ["Sources/a.swift"]), origin: .system)

            try h.run(.recordRollback(threadID: t, targetTurnID: turn1, restoredCheckpoint: "cp0", safetyCheckpoint: "scp", rolledBackTurns: 1), origin: .system)
            if h.turn(turn1).checkpointAfter != nil || h.turn(turn1).changeStats != nil || h.turn(turn1).attributedPaths != nil {
                return "recordRollback did not clear checkpointAfter/changeStats/attributedPaths"
            }
            return nil
        }
    }

    @Test("BUG-08, BUG-14, BUG-06: Queue promotion on head interrupt, single restart resume, lifecycle page closure & late refused guard")
    func queueResumeAndLifecyclePageProperties() throws {
        try PropCheck.forAll("BUG-06_08_14.queueResumeLifecycle", iterations: 30) { rng -> Bool in
            rng.nextBool()
        } check: { useDoneLifecycle in
            var h = Harness(globalConcurrency: 2, perProject: 2)
            let project = try h.addProject()

            // BUG-08: Cancelling blocked head promotes queued turn
            let tQ: ThreadID
            let qHead: TurnID
            do {
                let (th, qHeadOpt) = try h.createThread(project: project, mode: .main, message: "Blocked")
                guard let head = qHeadOpt else { return "Missing qHead" }
                tQ = th
                qHead = head
                try h.run(.sendMessage(threadID: tQ, message: MessageInput(text: "SecondQueued"), delivery: .queue, route: nil))
                try h.run(.interruptTurn(threadID: tQ))
                try h.agent(tQ, qHead, .turnCompleted(.interrupted))
                try h.run(.checkpointCaptured(threadID: tQ, turnID: qHead, phase: .after, ref: "cp-q", stats: nil), origin: .system)
            } catch {
                return "BUG-08 setup threw: \(error)"
            }
            let newActive = h.thread(tQ).activeTurnID
            if newActive == nil || newActive == qHead {
                return "Cancelling blocked head turn did not promote queued turn"
            }
            if let second = newActive {
                do {
                    try h.agent(tQ, second, .turnCompleted(.completed))
                    try h.run(.checkpointCaptured(threadID: tQ, turnID: second, phase: .after, ref: "cp-q2", stats: nil), origin: .system)
                } catch {
                    return "BUG-08 settle second threw: \(error)"
                }
            }

            // BUG-14: Single resumeAfterRestart
            do {
                let (tRes, resTurnOpt) = try h.createThread(project: project, mode: .main, message: "RestartMe")
                guard let resTurn = resTurnOpt else { return "Missing resTurn" }
                try h.agent(tRes, resTurn, .sessionReady(nativeSessionID: "sr"), .turnStarted(nativeTurnID: "ntr"))
                try h.run(.recoverAfterRestart, origin: .system)
                try h.run(.checkpointCaptured(threadID: tRes, turnID: resTurn, phase: .after, ref: "cp-res", stats: nil), origin: .system)
                try h.run(.resumeAfterRestart(tRes, resTurn, "continue"), origin: .local)
                do {
                    try h.run(.resumeAfterRestart(tRes, resTurn, "continue again"), origin: .local)
                    return "resumeAfterRestart allowed a second resume on same interrupted turn"
                } catch {}
            } catch {
                return "BUG-14 resumeAfterRestart threw: \(error)"
            }

            // BUG-06: setLifecycle(.done/.archived) closes browser pages owned by thread & late refused emits no notice
            do {
                let pageID = SurfaceID.make()
                try h.run(.browser(.pageOpened(BrowserPageSeed(id: pageID, threadID: tQ, origin: .user, url: "https://example.com"))))
                try h.run(.setLifecycle(threadID: tQ, lifecycle: useDoneLifecycle ? .done : .archived, pinned: nil))
                if h.state.browserPages[pageID]?.status != .closed {
                    return "setLifecycle failed to close browser page owned by thread"
                }
                let itemCountBeforeRefuse = h.state.items.values.filter { $0.threadID == tQ }.count
                try h.run(.browser(.refused(thread: tQ, code: "space_ended")), origin: .system)
                let itemCountAfterRefuse = h.state.items.values.filter { $0.threadID == tQ }.count
                if itemCountAfterRefuse != itemCountBeforeRefuse {
                    return "Late browser.refused(space_ended) emitted unexpected notice item"
                }
            } catch {
                return "BUG-06 lifecycle threw: \(error)"
            }
            return nil
        }
    }
}
