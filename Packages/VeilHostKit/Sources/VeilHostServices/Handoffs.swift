import Foundation
import VeilEngine

/// Reads what an agent switch must carry (§8.3): the part of the timeline
/// the target has not seen, newest first and bounded, plus the thread's
/// first request for a fresh session.
struct HandoffReader: Sendable {
    let store: EngineStore
    static let window = 400
    static let maxTextBytes = 8 * 1024

    func material(for effect: StartTurnEffect, _ spec: HandoffSpec) throws -> Handoff.Material {
        let sourceThread = spec.sourceThreadID ?? effect.threadID
        let (items, hasMore) = try store.handoffItems(in: effect.threadID, for: effect.turnID, spec: spec,
                                                     limit: Self.window, maxTextBytes: Self.maxTextBytes)
        let unseen = spec.afterTurnOrdinal == nil ? items.filter { $0.item.ordinal > spec.afterOrdinal } : items
        let oldest = unseen.first?.item.ordinal ?? spec.afterOrdinal + 1
        let thread = try store.thread(sourceThread)
        let drivers = Dictionary(try store.instances().map { ($0.id, $0.driver) }, uniquingKeysWith: { $1 })
        let turnDrivers = Dictionary(try store.lineageTurns(in: sourceThread).compactMap { turn in drivers[turn.selection.instance].map { (turn.id, $0) } },
                                     uniquingKeysWith: { $1 })
        var branch: String?
        if case let .ready(_, name, _) = thread?.workspace { branch = name }
        return Handoff.Material(spec: spec, originalRequest: spec.resumed ? nil : try store.firstUserMessage(in: sourceThread),
                                entries: unseen.map { Handoff.Entry(item: $0.item, text: $0.text) }, turnDrivers: turnDrivers, branch: branch,
                                changeStats: thread?.changeStats ?? ChangeStats(),
                                unread: hasMore ? max(1, Int(oldest) - Int(spec.afterOrdinal) - 1) : 0)
    }
}
