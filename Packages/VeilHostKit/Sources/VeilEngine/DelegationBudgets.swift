import Foundation
import VeilProtocol

extension EngineState {
    /// A host tick is submitted only when an active task is due.
    public func delegationDue(at date: Date) -> Bool {
        turns.values.contains { turn in
            guard turn.status.isActive, let start = turn.startedAt,
                  let job = threads[turn.threadID]?.delegation, !job.returned, job.limitReason == nil else { return false }
            return job.reachedTimeLimit(start: start, at: date)
        }
    }
}

extension Delegation {
    /// Track the union of waits on the active turn. A withdrawal and an
    /// answer both resume the clock when the last request closes.
    struct RequestWait: Codable, Equatable, Sendable {
        var turn: TurnID?
        var since: Date?
        var seconds: TimeInterval = 0

        mutating func update(turnID: TurnID?, pending: [RequestRecord], at now: Date) {
            if turn != turnID { self = RequestWait(turn: turnID) }
            guard let turnID else { return }
            if pending.contains(where: { $0.turnID == turnID }) {
                if since == nil { since = now }
            } else if let since {
                seconds += max(0, now.timeIntervalSince(since))
                self.since = nil
            }
        }
    }

    func reachedTimeLimit(start: Date, at date: Date) -> Bool {
        let elapsed = (requestWait?.since ?? date).timeIntervalSince(start)
        return elapsed - (requestWait?.seconds ?? 0) >= Double(maxSeconds)
    }

    /// MA-34/53. A provider may sum the same cached prefix once per tool
    /// step. Discount only a valid cache-read subset of input for the team
    /// default. Preserve cache writes, output (including reasoning) and the
    /// original usage counters used in reports.
    func reachedTokenLimit(_ usage: Usage) -> Bool {
        let discount = excludesCacheReads && usage.cachedInputTokens <= usage.inputTokens
            ? usage.cachedInputTokens : 0
        let input = usage.inputTokens - discount
        return input >= maxTokens || usage.outputTokens >= maxTokens - input
    }
}

extension DecisionContext {
    mutating func checkDelegationBudget(_ id: ThreadID) {
        guard var child = state.threads[id], var job = child.delegation, !job.returned, job.limitReason == nil,
              let turnID = child.activeTurnID, let turn = state.turns[turnID], turn.status.isActive, let start = turn.startedAt
        else { return }
        if let usage = turn.usage, job.reachedTokenLimit(usage) {
            job.limitReason = "role.tokens"
        } else if job.reachedTimeLimit(start: start, at: now) {
            job.limitReason = "role.timeout"
        } else { return }
        child.delegation = job
        put(child)
        stopChildren(of: id)
        try? interrupt(id)
    }

    /// An interrupt is asynchronous. Do not ask to continue until the CLI has
    /// confirmed the stop and the workspace checkpoint has settled.
    mutating func requestDelegationExtension(_ id: ThreadID, reason: String) {
        guard var child = state.threads[id], var job = child.delegation, job.limitRequest == nil else { return }
        let presenter = presentingThread(for: id)
        let request = RequestRecord(
            id: mint.next(), threadID: id, presentThreadID: presenter, turnID: nil, itemID: nil,
            sessionID: nil, nativeID: "budget-" + id.rawValue, kind: .switchSuggestion, risk: .medium,
            status: .open, command: nil, cwd: nil, reason: reason,
            paths: [job.role.member?.name ?? job.role.id, String(job.maxSeconds), String(job.maxTokens)], options: [], questions: [],
            sourceLabel: child.title, createdAt: now)
        job.limitRequest = request.id
        child.delegation = job
        put(request)
        put(child)
        if var parent = state.threads[presenter] { wake(&parent); put(parent) }
    }

    /// These decisions belong to the host, not the terminated provider process.
    mutating func recoverDelegationLimits() -> Set<RequestID> {
        var retained = Set<RequestID>()
        for child in state.threads.values.sorted(by: { $0.id < $1.id }) {
            guard let job = child.delegation, !job.returned, !job.cancelled,
                  let id = job.limitRequest, job.limitReason != nil else { continue }
            if let request = state.requests[id], request.status == .open, request.kind == .switchSuggestion,
               request.threadID == child.id, request.sessionID == nil, request.turnID == nil {
                retained.insert(id)
            }
        }
        return retained
    }

    mutating func resolveDelegationLimit(_ request: RequestRecord, _ decision: RequestDecision) throws {
        guard var child = state.threads[request.threadID], var job = child.delegation, job.limitRequest == request.id else { return }
        job.limitRequest = nil
        job.limitReason = nil
        if decision.kind != .accept {
            job.cancelled = true
            job.returned = true
        }
        child.delegation = job
        put(child)
        guard !job.returned else { return }
        var message = MessageInput(text: "Resume the interrupted delegated task within the same limits. Do not repeat completed work.")
        message.notice = NoticeRecord(code: "role.extended", args: ["role": job.role.id])
        _ = try send(child.id, message, delivery: .queue, route: nil)
    }
}
