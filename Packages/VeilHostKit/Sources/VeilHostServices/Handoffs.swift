import Foundation
import VeilEngine

/// Reads what an agent switch must carry (§8.3): the part of the timeline
/// the target has not seen, newest first and bounded, plus the thread's
/// first request for a fresh session.
struct HandoffReader: Sendable {
    let store: EngineStore
    /// The current names of team members by ID (MA-50): what a member said
    /// earlier reads under the name it has now. Nil keeps the turns' own.
    var memberNames: (@Sendable (Set<String>) async -> [String: String])? = nil
    static let window = 400
    static let maxTextBytes = 8 * 1024

    func material(for effect: StartTurnEffect, _ spec: HandoffSpec) async throws -> Handoff.Material {
        let sourceThread = spec.sourceThreadID ?? effect.threadID
        let (items, hasMore) = try store.handoffItems(in: effect.threadID, for: effect.turnID, spec: spec,
                                                     limit: Self.window, maxTextBytes: Self.maxTextBytes)
        let unseen = spec.afterTurnOrdinal == nil ? items.filter { $0.item.ordinal > spec.afterOrdinal } : items
        let oldest = unseen.first?.item.ordinal ?? spec.afterOrdinal + 1
        let thread = try store.thread(sourceThread)
        let team = thread?.chat != nil
        // Only the turns the entries belong to: a long conversation is not read
        // again in full for every member that catches up on it.
        let turns = try store.turns(ids: Set(unseen.compactMap(\.item.turnID)))
        let names = team ? await memberNames?(Set(turns.compactMap { $0.role?.member?.id })) ?? [:] : [:]
        let drivers = Dictionary(try store.instances().map { ($0.id, $0.driver) }, uniquingKeysWith: { $1 })
        // In a team chat the speaker is the member, not the agent that ran it (MA-50).
        let turnDrivers = Dictionary(turns.compactMap { turn in
            (turn.role?.member.map { names[$0.id] ?? $0.name } ?? drivers[turn.selection.instance]).map { (turn.id, $0) }
        }, uniquingKeysWith: { $1 })
        let turnCauses = Dictionary(turns.compactMap { turn in turn.cause.map { (turn.id, $0.kind) } }, uniquingKeysWith: { $1 })
        var branch: String?
        if case let .ready(_, name, _) = thread?.workspace { branch = name }
        // A chat has no single request to carry over, and nothing from before "start fresh" (MA-51).
        return Handoff.Material(spec: spec, originalRequest: team || spec.resumed ? nil : try store.firstUserMessage(in: sourceThread),
                                entries: unseen.map { Handoff.Entry(item: $0.item, text: $0.text) }, turnDrivers: turnDrivers, branch: branch,
                                changeStats: thread?.changeStats ?? ChangeStats(),
                                unread: hasMore ? max(1, Int(oldest) - Int(spec.afterOrdinal) - 1) : 0, team: team, turnCauses: turnCauses)
    }
}
