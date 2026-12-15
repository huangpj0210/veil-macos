import Foundation
import VeilProtocol

/// What happens to a member's work when it leaves a chat, what each member's
/// session was told, and answers that come back after the asker stopped
/// waiting (MA-50, MA-53, MA-54).
extension DecisionContext {
    /// Tasks `memberID` delegated from this chat report to `role` from now on.
    mutating func rebindReturns(in chat: ThreadID, from memberID: String, to role: RoleAssignment?) {
        let pending = state.threads.values.filter {
            $0.delegation?.parent == chat && $0.delegation?.returned == false && $0.delegation?.returnTo?.member?.id == memberID
        }
        for var child in pending.sorted(by: { $0.id < $1.id }) {
            child.delegation?.returnTo = role
            put(child, bump: false)
        }
    }

    /// A member that leaves a chat (MA-50) owes nobody an answer there. A turn
    /// already running finishes on its session; everything else of the member's
    /// in this chat is settled now, so nothing fails later for want of it.
    mutating func memberLeft(_ chatID: ThreadID, memberID: String, lead: RoleAssignment?) throws {
        guard envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
        let thread = try thread(chatID)
        guard thread.chat != nil, !memberID.isEmpty, lead == nil || (lead?.member != nil && lead?.member?.id != memberID) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"])
        }
        rebindReturns(in: chatID, from: memberID, to: lead)
        // Results that came back already go to the lead with the rest of the
        // member's work. A message or a rule meant for the member is not the
        // lead's to answer: it is dropped, and stays in the timeline as unsent.
        let returns: Set<String> = ["role.returned", "member.answered"]
        for id in thread.queuedTurnIDs {
            guard var turn = state.turns[id], turn.status == .queued, turn.role?.member?.id == memberID else { continue }
            let results = turn.cause?.kind == .delegationReturn ? turn.inputItemIDs.compactMap { state.items[$0] }
                .filter { $0.notice.map { returns.contains($0.code) } == true } : []
            if let lead, !results.isEmpty {
                turn.role = lead
                turn.selection = lead.selection
                if let instance = state.instances[lead.selection.instance] { Self.bindDefault(&turn.selection, on: instance) }
                turn.blockedBy = nil
                put(turn)
                for var item in results {
                    item.notice?.args["member"] = lead.member?.name
                    put(item)
                }
                continue
            }
            try cancelQueuedTurn(chatID, turnID: id, steer: false)
            for result in results {
                var failed = newItem(thread: chatID, turn: nil, kind: .notice, status: .failed)
                failed.notice = NoticeRecord(code: "role.delivery_failed", args: result.notice?.args ?? [:])
                put(failed)
            }
        }
        // Its sessions here close. One that still runs a turn is left to finish it.
        let busy = Set([thread.activeTurnID, thread.settlingTurnID].compactMap { $0 }.compactMap { state.turns[$0]?.sessionID })
        let idle = state.sessions.values.filter {
            $0.threadID == chatID && $0.memberID == memberID && state.liveSessions.contains($0.id) && !busy.contains($0.id)
        }
        for session in idle.sorted(by: { $0.id < $1.id }) {
            markDisconnected(session)
            enqueue(.closeSession(sessionID: session.id), lane: chatID)
        }
    }

    /// The session has now been told the team as it stands (MA-50).
    mutating func briefHeard(_ sessionID: SessionID, digest: String) throws {
        guard envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
        guard var session = state.sessions[sessionID], session.memberID != nil, session.briefDigest != digest else { return }
        session.briefDigest = digest
        put(session)
    }

    /// The asker's tool call gave up before the answer came (MA-54). The
    /// answer still counts: it goes back to the asker once it is in, or right
    /// away when it came in at the moment the asker stopped waiting.
    mutating func answerLater(_ questionID: ThreadID, asker: RoleAssignment) throws {
        guard envelope.origin == .system else { throw DomainError(VPErrorCode.notAuthorized) }
        guard var question = state.threads[questionID], var job = question.delegation, job.question == true, asker.member != nil,
              state.threads[job.parent]?.chat != nil else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
        }
        guard !job.cancelled, job.answerLater != true else { return }
        if job.returned {
            // `returnDelegations` reads the answer's last turn to send it on.
            guard let last = question.lastTurnID, state.turns[last]?.status.isTerminal == true else { return }
            job.returned = false
        }
        job.answerLater = true
        job.returnTo = asker
        question.delegation = job
        put(question, bump: false)
    }
}
