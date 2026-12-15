import Foundation
import VeilEngine
import VeilProtocol

extension ScheduledTaskService {
    /// Rules keep a chat busy while nobody reads them (MA-56). When the user
    /// has not written for this long and the rules ran this many times since,
    /// they are paused until the user turns them back on.
    static let unattendedAfter = TimeInterval(7 * 24 * 3600)
    static let unattendedRuns = 5
    /// The look is cheap, but there is no point in repeating it within a hot loop.
    static let sweepInterval: TimeInterval = 3600

    /// The host sets these once it has the team (MA-56, MA-57).
    func bindRules(memberRole: @escaping @Sendable (String) async throws -> RoleAssignment,
                   paused: @escaping @Sendable (ThreadID, Int) async -> Void,
                   eventChats: @escaping @Sendable () async -> Set<String>,
                   pauseEventRules: @escaping @Sendable (ThreadID) async -> Int) {
        self.memberRole = memberRole
        rulesPaused = paused
        eventRuleChats = eventChats
        self.pauseEventRules = pauseEventRules
    }

    private struct Attention {
        /// When the user last wrote; nil when they never did.
        var lastUserTurn: Date?
        /// Rule turns that ran after that.
        var runs: Int
    }

    /// Pauses the rules of every chat nobody is reading, and says so in the
    /// chat so the user can turn them back on with one click.
    func pauseUnattendedRules() async {
        let now = clock()
        guard !stopped, now.timeIntervalSince(lastSweep) >= Self.sweepInterval else { return }
        lastSweep = now
        // Every chat with a rule that could run on its own: a timed one here, or an event one in the team.
        let rules = ((try? list(includeCompleted: false)) ?? []).filter { !$0.memberID.isEmpty && $0.status == .active }
        let chats = Set(rules.map(\.threadID)).union(await eventRuleChats?() ?? [])
        guard !chats.isEmpty, rulesPaused != nil else { return }
        let byChat = Dictionary(grouping: rules, by: \.threadID)
        let threads = await processor.read { state in
            Dictionary(uniqueKeysWithValues: chats.compactMap { rawID in
                ThreadID(validating: rawID).flatMap { state.threads[$0] }.map { (rawID, $0) }
            })
        }
        for rawID in chats.sorted() {
            guard let thread = threads[rawID], thread.chat != nil, thread.lifecycle != .archived else { continue }
            let attention = attention(of: thread)
            let since = attention.lastUserTurn ?? thread.createdAt
            guard now.timeIntervalSince(since) >= Self.unattendedAfter, attention.runs >= Self.unattendedRuns else { continue }
            let timed = (try? pause(byChat[rawID] ?? [], reason: .unattended))?.count ?? 0
            let events = await pauseEventRules?(thread.id) ?? 0
            guard timed + events > 0 else { continue }
            await rulesPaused?(thread.id, timed + events)
        }
    }

    /// Pauses these timed rules for a reason of the host's, and tells the clients.
    @discardableResult
    func pause(_ tasks: [VPScheduledTask], reason: VPSchedulePauseReason) throws -> [VPScheduledTask] {
        let nowMs = VPMap.millis(clock())
        var changed: [VPScheduledTask] = []
        for var task in tasks where task.status == .active {
            task.status = .paused
            task.pauseReason = reason
            task.nextRunAtMs = 0
            task.updatedAtMs = nowMs
            if try save(task) {
                changed.append(task)
            }
        }
        if !changed.isEmpty {
            broadcast(updated: changed)
            wakeScheduler()
        }
        return changed
    }

    /// What the user has seen of the chat, from persisted turns. A turn with
    /// no cause is treated as the user's: it is nobody's to judge.
    private func attention(of thread: ThreadRecord) -> Attention {
        guard let found = try? store.chatAttention(in: thread.id) else {
            return Attention(lastUserTurn: nil, runs: 0)
        }
        return Attention(lastUserTurn: found.lastUserTurn, runs: found.ruleRuns)
    }
}
