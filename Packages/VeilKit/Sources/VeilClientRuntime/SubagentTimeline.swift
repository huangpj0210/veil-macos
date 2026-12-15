import VeilProtocol

/// MA-18/33. Native children belong to their launching turn, even if they
/// finish later. Delegated threads publish only their most recent turn.
public struct SubagentTimeline: Identifiable, Sendable {
    public enum ID: Hashable, Sendable {
        case turn(String)
        case delegated
    }

    public enum Child: Sendable {
        case native(VPItem)
        case delegated(VPThreadSummary)
    }

    public struct Lane: Identifiable, Sendable {
        public let id: String
        public let child: Child
        public let interval: Range<Int64>?
        public let isLive: Bool

        fileprivate init(id: String, child: Child, start: Int64, end: Int64, running: Bool, now: Int64) {
            self.id = id
            self.child = child
            let stop = running ? now : end
            interval = start > 0 && stop >= start ? start..<stop : nil
            isLive = running && start > 0
        }
    }

    public let id: ID
    public let turn: VPTurn?
    public let lanes: [Lane]
    public let bounds: Range<Int64>?
    public let peak: Int
    /// Wall time with at least two observed child lifetimes overlapping.
    public let parallelMs: Int64
    public let isLive: Bool

    public static func sections(
        native: [VPItem], turns: [VPTurn], delegated: [VPThreadSummary], nowMs: Int64
    ) -> [Self] {
        let parents = Dictionary(turns.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let items = Dictionary(native.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let groups = Dictionary(grouping: items.values, by: \.turnID)
        var results: [Self] = []
        for (id, items) in groups {
            let sorted = items.sorted { lhs, rhs in
                if lhs.createdAtMs != rhs.createdAtMs { return lhs.createdAtMs < rhs.createdAtMs }
                if lhs.ordinal != rhs.ordinal { return lhs.ordinal < rhs.ordinal }
                return lhs.id < rhs.id
            }
            let lanes = sorted.map { item in
                Lane(id: item.id, child: .native(item), start: item.createdAtMs, end: item.updatedAtMs,
                     running: item.status == .inProgress, now: nowMs)
            }
            results.append(Self(id: .turn(id), turn: parents[id], lanes: lanes, now: nowMs))
        }
        results.sort { lhs, rhs in
            if lhs.bounds?.lowerBound != rhs.bounds?.lowerBound {
                return (lhs.bounds?.lowerBound ?? 0) > (rhs.bounds?.lowerBound ?? 0)
            }
            if lhs.turn?.ordinal != rhs.turn?.ordinal { return (lhs.turn?.ordinal ?? 0) > (rhs.turn?.ordinal ?? 0) }
            return (lhs.lanes.first?.id ?? "") < (rhs.lanes.first?.id ?? "")
        }
        if !delegated.isEmpty {
            let lanes = delegated.sorted { ($0.turnStartedAtMs, $0.id) < ($1.turnStartedAtMs, $1.id) }.map { thread in
                let active: Bool = switch thread.status {
                case .starting, .running, .waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback: true
                default: false
                }
                return Lane(id: thread.id, child: .delegated(thread), start: thread.turnStartedAtMs,
                            end: thread.turnCompletedAtMs, running: active && thread.turnCompletedAtMs == 0, now: nowMs)
            }
            results.append(Self(id: .delegated, turn: nil, lanes: lanes, now: nowMs))
        }
        return results
    }

    private init(id: ID, turn: VPTurn?, lanes: [Lane], now: Int64) {
        self.id = id
        self.turn = turn
        self.lanes = lanes
        let intervals = lanes.compactMap(\.interval)
        var start = intervals.map(\.lowerBound).min()
        var end = intervals.map(\.upperBound).max()
        let parentLive = turn.map {
            $0.startedAtMs > 0 && $0.completedAtMs == 0 && [.starting, .running, .waitingRequest].contains($0.status)
        } ?? false
        isLive = parentLive || lanes.contains(where: \.isLive)
        if let turn, turn.startedAtMs > 0 {
            start = min(start ?? turn.startedAtMs, turn.startedAtMs)
            let stop = parentLive ? now : turn.completedAtMs
            if stop >= turn.startedAtMs { end = max(end ?? stop, stop) }
        }
        if let start, let end, end >= start { bounds = start..<end } else { bounds = nil }

        // Coalesce equal timestamps before counting. A handoff has no overlap.
        var deltas: [Int64: Int] = [:]
        for interval in intervals where !interval.isEmpty {
            deltas[interval.lowerBound, default: 0] += 1
            deltas[interval.upperBound, default: 0] -= 1
        }
        var previous: Int64 = 0, shared: Int64 = 0
        var active = 0, maximum = 0
        for time in deltas.keys.sorted() {
            if active > 1 { shared += time - previous }
            active += deltas[time, default: 0]
            maximum = max(maximum, active)
            previous = time
        }
        peak = maximum
        parallelMs = shared
    }
}
