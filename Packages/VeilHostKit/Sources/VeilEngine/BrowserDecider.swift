import Foundation
import VeilProtocol

/// Browser control (design §4.5.3, §4.5.10): reads the projected control state,
/// decides, and records events. Timers, gesture wind-down and closing pages are
/// done by the control layer after commit.
extension DecisionContext {
    mutating func put(_ record: BrowserSpaceRecord) {
        state.browserSpaces[record.threadID] = record
        touch(.browserSpace(record.threadID))
    }

    mutating func put(_ record: BrowserPageRecord) {
        state.browserPages[record.id] = record.incognito && record.status == .closed ? record.retiredIncognitoPage : record
        touch(.browserPage(record.id))
    }

    func space(_ threadID: ThreadID) -> BrowserSpaceRecord {
        state.browserSpaces[threadID] ?? BrowserSpaceRecord(threadID: threadID, now: now)
    }

    func page(_ id: SurfaceID) throws -> BrowserPageRecord {
        guard let page = state.browserPages[id], page.status == .open else { throw DomainError("browser.page_closed", ["page": id.rawValue]) }
        return page
    }

    static func hardStop(_ space: BrowserSpaceRecord) -> DomainError? {
        guard case let .human(hold) = space.controller, hold != .implicit else { return nil }
        return DomainError("browser.control_taken", ["hold": hold.rawValue, "since": String(Int(space.since.timeIntervalSince1970))])
    }

    mutating func handle(_ command: BrowserCommand) throws {
        switch command {
        case let .acquire(threadID, pageID):
            let thread = try thread(threadID)
            var space = space(threadID)
            try ensureActiveForTurn(&space, thread: thread)
            if let stop = Self.hardStop(space) { throw stop }
            if let pageID {
                let target = try page(pageID)
                guard target.threadID == threadID else { throw DomainError("browser.page_closed") }
                space.activeLabel = target.label
            }
            switch space.controller {
            case .none:
                space.controller = .agent(threadID)
                space.since = now
                space.waitingHandback = false
                put(space)
            case .agent:
                if state.browserSpaces[threadID] == nil || space != state.browserSpaces[threadID] { put(space) }
            case .human:
                throw DomainError("browser.human_active")
            }

        case let .refused(threadID, code):
            let thread = try thread(threadID)
            var space = space(threadID)
            if code == "browser.control_taken" {
                guard space.controller.isExplicitHuman || space.waitingHandback else { return }
            } else {
                guard thread.activeTurnID != nil else { return }
            }
            if let activeTurnID = thread.activeTurnID {
                if space.refusalTurnID != activeTurnID { space.refusals = 0 }
                space.refusals += 1
                space.refusalTurnID = activeTurnID
            }
            if code == "browser.control_taken", space.controller.isExplicitHuman { space.waitingHandback = true }
            put(space)
            if thread.activeTurnID != nil {
                if code == "browser.control_taken", space.refusals == 1 {
                    notice(threadID, code: "surface.agent_waiting")
                }
                if space.refusals == 3 {
                    // Three refusals in one turn: stop the turn before it spins or works around the stop (§4.5.6).
                    notice(threadID, code: "surface.turn_stopped")
                    try interrupt(threadID)
                }
            }

        case let .pageOpened(seed):
            guard state.browserPages[seed.id] == nil else { return }
            var record = BrowserPageRecord(id: seed.id, threadID: seed.threadID, origin: seed.origin, openedBy: seed.openedBy, url: seed.url,
                                           title: seed.title, ephemeral: seed.ephemeral, incognito: seed.incognito, profile: seed.profile,
                                           createdAt: now, updatedAt: now)
            if let threadID = seed.threadID {
                let thread = try thread(threadID)
                var space = space(threadID)
                record.label = "p\(space.nextLabel)"
                record.createdInTurnID = thread.activeTurnID
                space.nextLabel += 1
                // A page that appears while a person holds the space is theirs (§4.5.8).
                if space.controller.isExplicitHuman { record.origin = .user }
                if record.origin == .agent {
                    if record.openedBy == nil { space.activeLabel = record.label }
                    if let mark = seed.lifecycleMark {
                        record.lifecycleMark = mark
                        record.markTurnID = thread.activeTurnID
                    }
                }
                put(space)
            }
            put(record)

        case let .pageUpdated(id, url, title):
            guard var record = state.browserPages[id], record.status == .open else { return }
            let before = record
            if let url { record.url = url }
            if let title { record.title = title }
            guard record != before else { return }
            record.updatedAt = now
            put(record)

        case let .pageClosed(id):
            guard var record = state.browserPages[id], record.status == .open else { return }
            record.status = .closed
            record.updatedAt = now
            put(record)

        case let .closePages(threadID, ids, keeping):
            var space = space(threadID)
            guard space.lifecycle == .active else { throw DomainError("browser.space_ended") }
            guard space.controller == .agent(threadID), !space.waitingHandback else { throw DomainError("browser.control_taken") }
            // Recheck the retained page, too. A viewer may have closed it in the meantime.
            if let keeping {
                let retained = try page(keeping)
                guard retained.threadID == threadID else { throw DomainError("browser.page_closed") }
                space.activeLabel = retained.label
            }
            for id in ids {
                let record = try page(id)
                guard record.threadID == threadID, record.agentMayClose, id != keeping,
                      keeping == nil || record.lifecycleMark == nil else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "close"])
                }
            }
            if space != state.browserSpaces[threadID] { put(space) }
            for id in ids { try handle(.pageClosed(page: id)) }

        case let .markPage(id, mark, ephemeral):
            let initial = try page(id)
            guard let threadID = initial.threadID else { throw DomainError(VPErrorCode.invalidArgument, ["field": "page"]) }
            let thread = try thread(threadID)
            var space = space(threadID)
            let wasEnded = space.lifecycle == .ended
            try ensureActiveForTurn(&space, thread: thread)
            if let stop = Self.hardStop(space) { throw stop }
            if wasEnded { put(space) }
            var record = try page(id)
            record.lifecycleMark = mark
            record.markTurnID = mark != nil ? thread.activeTurnID : nil
            if let ephemeral { record.ephemeral = ephemeral }
            record.updatedAt = now
            put(record)

        case let .handoff(threadID, reason, note):
            var thread = try thread(threadID)
            var space = space(threadID)
            try ensureActiveForTurn(&space, thread: thread)
            if let stop = Self.hardStop(space) { throw stop }
            let request = RequestRecord(id: mint.next(), threadID: threadID, presentThreadID: presentingThread(for: threadID), turnID: thread.activeTurnID,
                                        itemID: nil, sessionID: nil, nativeID: "browser-handoff", kind: .browserHandoff, risk: .medium, status: .open,
                                        command: nil, cwd: nil, reason: note ?? reason, paths: [reason],
                                        options: [DecisionOption(id: "done", kind: .accept), DecisionOption(id: "skip", kind: .decline)],
                                        questions: [], createdAt: now)
            put(request)
            space.controller = .human(hold: .handoff)
            space.epoch += 1
            space.since = now
            space.handoffRequestID = request.id
            put(space)
            if let turnID = thread.activeTurnID, var turn = state.turns[turnID], turn.status == .running || turn.status == .starting {
                turn.status = .waitingRequest
                put(turn)
            }
            wake(&thread)
            put(thread)

        case let .finish(threadID, keep, outcome, note):
            let thread = try thread(threadID)
            var space = space(threadID)
            try ensureActiveForTurn(&space, thread: thread)
            if let stop = Self.hardStop(space) { throw stop }
            for id in keep {
                guard let page = state.browserPages[id], page.threadID == threadID, page.status == .open else {
                    throw DomainError("browser.page_closed", ["page": id.rawValue])
                }
            }
            for var page in state.browserPages.values.filter({ $0.threadID == threadID && $0.status == .open }).sorted(by: { $0.id < $1.id })
                where page.agentMayClose {
                if keep.contains(page.id) {
                    // A later open must not silently navigate away from an explicit delivery.
                    guard page.lifecycleMark == nil else { continue }
                    page.lifecycleMark = .deliverable
                    page.markTurnID = thread.activeTurnID
                } else {
                    page.status = .closed
                }
                page.updatedAt = now
                put(page)
            }
            end(&space, by: "agent", turn: thread.activeTurnID)
            space.outcome = outcome
            space.note = note
            put(space)

        case let .takeover(threadID):
            let thread = try thread(threadID)
            guard thread.lifecycle != .done && thread.lifecycle != .archived else {
                throw DomainError("browser.space_ended", ["by": space(threadID).endedBy ?? "host"])
            }
            var space = space(threadID)
            if space.lifecycle == .ended { reactivate(&space) }
            let wasHuman = space.controller.isExplicitHuman
            space.controller = .human(hold: .takeover)
            if !wasHuman { space.epoch += 1 }
            space.since = now
            put(space)

        case let .handBack(threadID, activePage):
            try handBack(threadID, activePage: activePage, accepted: true)

        case let .end(threadID):
            let thread = try thread(threadID)
            var space = space(threadID)
            guard space.lifecycle == .active else { return }
            if let requestID = space.handoffRequestID { settleHandoff(requestID, kind: .decline) }
            end(&space, by: "user", turn: thread.activeTurnID)
            put(space)

        case let .viewerGone(threadID):
            var space = space(threadID)
            // T10: only a takeover is released; a handoff waits for "hand back".
            guard case .human(.takeover) = space.controller else { return }
            if let requestID = space.handoffRequestID, state.requests[requestID]?.status == .open {
                space.controller = .human(hold: .handoff)
            } else {
                space.controller = .none
                space.epoch += 1
                space.waitingHandback = false
                space.refusals = 0
            }
            space.since = now
            put(space)

        case let .humanInput(pageID):
            var page = try page(pageID)
            guard let threadID = page.threadID else { return }
            var space = space(threadID)
            switch space.controller {
            case .agent:
                return
            case .none:
                space.controller = .human(hold: .implicit)
                space.epoch += 1
                space.since = now
                put(space)
            case .human:
                break
            }
            if !page.humanTouched {
                page.humanTouched = true
                put(page)
            }

        case let .humanIdle(threadID):
            var space = space(threadID)
            guard case .human(.implicit) = space.controller else { return }
            space.controller = .none
            space.epoch += 1
            space.since = now
            put(space)

        case let .adopt(pageID, threadID):
            _ = try thread(threadID)
            var page = try page(pageID)
            guard page.threadID == nil else { throw DomainError(VPErrorCode.invalidArgument, ["field": "surface_id"]) }
            var space = space(threadID)
            page.threadID = threadID
            page.origin = .user
            page.label = "p\(space.nextLabel)"
            page.humanTouched = false
            page.updatedAt = now
            space.nextLabel += 1
            put(space)
            put(page)

        case let .requestSite(threadID, site):
            var thread = try thread(threadID)
            guard thread.lifecycle != .done && thread.lifecycle != .archived else {
                throw DomainError("browser.space_ended", ["by": "host"])
            }
            var space = space(threadID)
            guard !space.allowedSites.contains(site), space.siteRequests[site].flatMap({ state.requests[$0]?.status == .open ? $0 : nil }) == nil else { return }
            let request = RequestRecord(id: mint.next(), threadID: threadID, presentThreadID: presentingThread(for: threadID), turnID: thread.activeTurnID,
                                        itemID: nil, sessionID: nil, nativeID: "browser-site", kind: .browserSite, risk: .medium, status: .open,
                                        command: nil, cwd: nil, reason: site, paths: [],
                                        options: [DecisionOption(id: "allow", kind: .accept), DecisionOption(id: "deny", kind: .decline)],
                                        questions: [], createdAt: now)
            put(request)
            space.siteRequests[site] = request.id
            put(space)
            if let turnID = thread.activeTurnID, var turn = state.turns[turnID], turn.status == .starting || turn.status == .running {
                turn.status = .waitingRequest
                put(turn)
            }
            wake(&thread)
            put(thread)

        case let .requestAccess(threadID, kind, scope):
            var thread = try thread(threadID)
            guard thread.lifecycle != .done && thread.lifecycle != .archived else {
                throw DomainError("browser.space_ended", ["by": "host"])
            }
            let nativeID = "surface-access:\(kind.rawValue):\(scope)"
            guard !state.requests.values.contains(where: { $0.nativeID == nativeID && $0.status == .open }) else { return }
            let request = RequestRecord(id: mint.next(), threadID: threadID, presentThreadID: presentingThread(for: threadID), turnID: thread.activeTurnID,
                                        itemID: nil, sessionID: nil, nativeID: nativeID, kind: .surfaceAccess, risk: .medium, status: .open,
                                        command: nil, cwd: nil, reason: kind.rawValue, paths: [],
                                        options: [DecisionOption(id: "allow", kind: .accept), DecisionOption(id: "deny", kind: .decline)],
                                        questions: [], createdAt: now)
            put(request)
            if let turnID = thread.activeTurnID, var turn = state.turns[turnID], turn.status == .running || turn.status == .starting {
                turn.status = .waitingRequest
                put(turn)
            }
            wake(&thread)
            put(thread)

        case let .requestPermission(pageID, prompt, origin, permissions):
            let page = try page(pageID)
            guard let threadID = page.threadID else { return }
            var thread = try thread(threadID)
            guard thread.lifecycle != .done && thread.lifecycle != .archived else {
                throw DomainError("browser.space_ended", ["by": "host"])
            }
            let request = RequestRecord(id: mint.next(), threadID: threadID, presentThreadID: presentingThread(for: threadID), turnID: thread.activeTurnID,
                                        itemID: nil, sessionID: nil, nativeID: "browser-permission:\(pageID.rawValue):\(prompt)", kind: .browserPermission,
                                        risk: .medium, status: .open, command: nil, cwd: nil, reason: origin, paths: permissions,
                                        options: [DecisionOption(id: "allow", kind: .accept), DecisionOption(id: "deny", kind: .decline)],
                                        questions: [], createdAt: now)
            put(request)
            wake(&thread)
            put(thread)
        }
    }

    mutating func ensureActiveForTurn(_ space: inout BrowserSpaceRecord, thread: ThreadRecord) throws {
        if thread.lifecycle == .done || thread.lifecycle == .archived {
            throw DomainError("browser.space_ended", ["by": space.endedBy ?? "host"])
        }
        guard space.lifecycle == .ended else { return }
        if let ended = space.endedTurnID, ended == thread.activeTurnID {
            throw DomainError("browser.space_ended", ["by": space.endedBy ?? "agent"])
        }
        reactivate(&space)
    }

    /// A later turn (or explicit return/steer) starts the task again. Pages a person touched become
    /// `.user`-owned so they stay visible and usable in the thread without auto-closing (§4.5.7).
    mutating func reactivate(_ space: inout BrowserSpaceRecord) {
        space.lifecycle = .active
        space.endedBy = nil
        space.endedTurnID = nil
        space.outcome = nil
        space.note = nil
        space.refusals = 0
        space.refusalTurnID = nil
        for var page in state.browserPages.values.filter({ $0.threadID == space.threadID && $0.status == .open && $0.humanTouched }).sorted(by: { $0.id < $1.id }) {
            if page.origin != .user || page.ephemeral {
                page.origin = .user
                page.ephemeral = false
                page.updatedAt = now
                put(page)
            }
        }
    }

    mutating func end(_ space: inout BrowserSpaceRecord, by actor: String, turn: TurnID?) {
        space.lifecycle = .ended
        space.endedBy = actor
        space.endedTurnID = turn
        space.controller = .none
        space.epoch += 1
        space.since = now
        space.handoffRequestID = nil
        space.waitingHandback = false
        space.refusals = 0
    }

    mutating func settleHandoff(_ requestID: RequestID, kind: DecisionKind) {
        guard var request = state.requests[requestID], request.status == .open else { return }
        request.status = .resolved
        request.resolution = Resolution(decision: RequestDecision(kind: kind, optionID: kind == .accept ? "done" : "skip"), resolvedAt: now)
        put(request)
        resumeIfUnblocked(request.turnID)
    }

    /// T9: control returns to no one; a waiting thread resumes (§4.5.6).
    mutating func handBack(_ threadID: ThreadID, activePage: SurfaceID?, accepted: Bool) throws {
        let thread = try thread(threadID)
        var space = space(threadID)
        if let requestID = space.handoffRequestID { settleHandoff(requestID, kind: accepted ? .accept : .decline) }
        guard thread.lifecycle != .done && thread.lifecycle != .archived else { return }
        let wasEnded = space.lifecycle == .ended
        guard space.controller.isExplicitHuman || space.handoffRequestID != nil || wasEnded else { return }
        if wasEnded { reactivate(&space) }
        space.controller = .none
        space.epoch += 1
        space.since = now
        space.handoffRequestID = nil
        space.activeLabel = activePage.flatMap { state.browserPages[$0]?.label } ?? space.activeLabel
        let resume = space.waitingHandback
        space.waitingHandback = false
        space.refusals = 0
        put(space)
        guard accepted, resume || wasEnded else { return }
        if resume, thread.activeTurnID == nil, thread.queuedTurnIDs.isEmpty {
            resumeTurn(threadID, label: space.activeLabel)
        } else if let activeID = thread.activeTurnID, let turn = state.turns[activeID], turn.status == .running || turn.status == .waitingRequest,
                  let sessionID = turn.sessionID, let session = state.sessions[sessionID],
                  state.instances[session.instanceID]?.capabilities.steer == true, !turn.compaction {
            var item = newItem(thread: threadID, turn: activeID, kind: .notice, status: .completed)
            item.notice = NoticeRecord(code: "surface.returned", args: ["page": space.activeLabel ?? ""])
            put(item)
            enqueue(.steerTurn(sessionID: sessionID, turnID: activeID, input: TurnInput(itemID: item.id, text: BrowserTemplates.returned(label: space.activeLabel))),
                    lane: threadID)
            if var updated = state.threads[threadID], updated.lifecycle == .later {
                wake(&updated)
                put(updated)
            }
        } else if resume, thread.queuedTurnIDs.isEmpty {
            resumeTurn(threadID, label: space.activeLabel)
        }
    }

    /// A turn started by the host when control comes back, via the normal send path (source `surface_return`).
    mutating func resumeTurn(_ threadID: ThreadID, label: String?) {
        guard var thread = state.threads[threadID], thread.lifecycle != .done && thread.lifecycle != .archived else { return }
        let turnID: TurnID = mint.next()
        var item = newItem(thread: threadID, turn: turnID, kind: .notice, status: .completed)
        item.notice = NoticeRecord(code: "surface.returned", args: ["page": label ?? "", "source": "surface_return"])
        put(item)
        thread = state.threads[threadID]!
        wake(&thread)
        let input = TurnInput(itemID: item.id, text: BrowserTemplates.returned(label: label))
        // In a team chat the page goes back to the member who spoke last (MA-50).
        let speaker = lastSpeaker(in: thread)
        let turn = TurnRecord(id: turnID, threadID: threadID, ordinal: thread.nextTurnOrdinal, status: .queued,
                              selection: speaker?.selection ?? thread.selection, isRouted: speaker != nil, role: speaker,
                              inputItemIDs: [item.id], queuedAt: now, pendingInput: [input])
        thread.nextTurnOrdinal += 1
        thread.queuedTurnIDs.append(turnID)
        put(thread)
        put(turn)
        schedule()
    }

    mutating func notice(_ threadID: ThreadID, code: String, args: [String: String] = [:]) {
        guard let thread = state.threads[threadID] else { return }
        var item = newItem(thread: threadID, turn: thread.activeTurnID, kind: .notice, status: .completed)
        item.notice = NoticeRecord(code: code, args: args)
        put(item)
    }

    /// T12: the agent holds control only within its turn; the epoch stays.
    mutating func releaseBrowser(after turn: TurnRecord) {
        guard var space = state.browserSpaces[turn.threadID] else { return }
        let mayCleanUp = space.lifecycle == .active && space.handoffRequestID == nil && !space.waitingHandback
            && !space.controller.isExplicitHuman
        if space.controller == .agent(turn.threadID) {
            space.controller = .none
            space.waitingHandback = false
            space.since = now
            put(space)
        } else if case .human(.handoff) = space.controller,
                  let handoffID = space.handoffRequestID,
                  state.requests[handoffID]?.turnID == turn.id {
            space.controller = .none
            space.handoffRequestID = nil
            space.waitingHandback = false
            space.epoch += 1
            space.since = now
            put(space)
        }
        guard mayCleanUp, space.controller == .none else { return }
        let agentPages = state.browserPages.values
            .filter { $0.threadID == turn.threadID && $0.status == .open && $0.agentMayClose }
            .sorted { $0.id < $1.id }
        let anyMarkedInTurn = agentPages.contains { $0.markTurnID == turn.id }
        // BRW-16 fallback when finish was omitted. Only prune this turn's ordinary
        // tabs on success. Keep the last deliberate target, never a stray popup.
        // If the agent returned to an older tab, this turn's comparison tabs
        // are all redundant. Older tabs themselves are never swept up here.
        let candidates = agentPages.filter { !$0.ephemeral && $0.url != "about:blank" }
        let retained = candidates.first { $0.label == space.activeLabel }
            ?? candidates.filter { $0.createdInTurnID == turn.id && $0.openedBy == nil }.max { $0.createdAt < $1.createdAt }
        for var page in agentPages {
            let redundant = page.createdInTurnID == turn.id
                && (anyMarkedInTurn || (turn.status == .completed && page.id != retained?.id))
            if page.lifecycleMark == nil && (page.ephemeral || redundant) {
                page.status = .closed
                page.updatedAt = now
                put(page)
            } else if page.lifecycleMark == .handoff && page.markTurnID == turn.id {
                // Handoff marks survive this turn, then reset so the next turn must re-mark if needed.
                page.markTurnID = nil
                page.updatedAt = now
                put(page)
            }
        }
    }

    /// A thread marked done or archived: the host finishes its browser task and closes its pages (§4.5.7).
    mutating func finishBrowserForHost(_ threadID: ThreadID) {
        for var page in state.browserPages.values.filter({ $0.threadID == threadID && $0.status == .open }).sorted(by: { $0.id < $1.id }) {
            page.status = .closed
            page.updatedAt = now
            put(page)
        }
        guard var space = state.browserSpaces[threadID] else { return }
        if let requestID = space.handoffRequestID { settleHandoff(requestID, kind: .decline) }
        if space.lifecycle == .active {
            end(&space, by: "host", turn: nil)
            space.waitingHandback = false
            put(space)
        } else if space.controller != .none || space.waitingHandback {
            space.controller = .none
            space.waitingHandback = false
            put(space)
        }
    }

    /// Answers to browser requests (handoff, site, permission) settle browser state.
    mutating func resolvedBrowserRequest(_ request: RequestRecord, _ decision: RequestDecision) {
        switch request.kind {
        case .browserHandoff:
            guard var space = state.browserSpaces[request.threadID], space.handoffRequestID == request.id else { return }
            if decision.kind == .accept {
                space.handoffRequestID = nil
                put(space)
                try? handBack(request.threadID, activePage: nil, accepted: true)
            } else {
                space.handoffRequestID = nil
                space.controller = .none
                space.epoch += 1
                space.since = now
                space.waitingHandback = false
                space.refusals = 0
                put(space)
            }
        case .browserSite:
            guard var space = state.browserSpaces[request.threadID], let site = request.reason else { return }
            space.siteRequests[site] = nil
            if decision.kind == .accept || decision.kind == .acceptForSession, !space.allowedSites.contains(site) { space.allowedSites.append(site) }
            put(space)
        default:
            break
        }
    }

    static func awaitsHandback(_ threadID: ThreadID, _ state: EngineState) -> Bool {
        state.browserSpaces[threadID]?.waitingHandback == true
    }
}
