import Observation
import VeilProtocol

/// Keep the row list and its navigation indexes stable while text streams.
/// Regroup on structural changes, including new items and historical pages.
@MainActor
public final class TimelinePresentation {
    @MainActor @Observable
    public final class Row: Identifiable {
        public let id: String
        @ObservationIgnored public fileprivate(set) var turnID: String
        @ObservationIgnored public fileprivate(set) var isUserMessage: Bool
        @ObservationIgnored public fileprivate(set) var isActivity: Bool
        @ObservationIgnored public fileprivate(set) var messageOrdinal: UInt64?
        @ObservationIgnored public fileprivate(set) var tracksTurnActive: Bool
        @ObservationIgnored public fileprivate(set) var version: UInt64 = 1
        @ObservationIgnored public fileprivate(set) var unobservedValue: TimelineRow
        public fileprivate(set) var value: TimelineRow

        fileprivate init(_ value: TimelineRow) {
            self.id = value.id
            self.turnID = value.turnID
            self.isUserMessage = Self.isUser(value)
            self.isActivity = Self.isActivityRow(value)
            self.messageOrdinal = Self.ordinal(of: value)
            self.tracksTurnActive = Self.tracksActive(value)
            self.unobservedValue = value
            self.value = value
        }

        fileprivate func update(_ next: TimelineRow) {
            turnID = next.turnID
            isUserMessage = Self.isUser(next)
            isActivity = Self.isActivityRow(next)
            messageOrdinal = Self.ordinal(of: next)
            tracksTurnActive = Self.tracksActive(next)
            if unobservedValue != next {
                version &+= 1
                unobservedValue = next
                value = next
            }
        }

        private static func isUser(_ row: TimelineRow) -> Bool {
            if case .user = row { return true }
            return false
        }

        private static func isActivityRow(_ row: TimelineRow) -> Bool {
            if case .activity = row { return true }
            return false
        }

        private static func ordinal(of row: TimelineRow) -> UInt64? {
            switch row {
            case let .user(item), let .assistant(item): item.ordinal
            default: nil
            }
        }

        private static func tracksActive(_ row: TimelineRow) -> Bool {
            switch row {
            case .activity, .notice: true
            default: false
            }
        }
    }

    public let rows: [Row]
    public let userMessages: [VPItem]
    public let fileItems: [VPItem]
    public let settledWorkCount: Int
    public let sources: [VPItem]
    public let runningTurns: Set<String>
    public let streamingReplyTurns: Set<String>
    public let turnFoldsByAnchor: [String: TurnFold]
    public let workingAnchorRowID: String?
    public let liveTrailingActivityRowID: String?
    public let activeCompactionTurns: Set<String>
    public let latestPlan: VPItem?
    public let terminalAssistantItemIDs: Set<String>
    public let sessionBoundaryTurnOrdinals: Set<UInt32>
    public let sessionBoundaryTurnIDs: Set<String>
    private let hiddenActiveCompactionRowIDs: Set<String>
    private let foldTurnByHiddenRowID: [String: String]
    private var streams: [String: (row: Row, offset: Int?)] = [:]

    public init(
        _ items: [VPItem] = [],
        turns: [String: VPTurn] = [:],
        activeTurnID: String? = nil,
        reusing previous: TimelinePresentation? = nil
    ) {
        let visible = items.filter { !$0.toolCall.hasSubagent }
        var reusableRows: [String: Row] = [:]
        if let previous {
            reusableRows.reserveCapacity(previous.rows.count)
            for existing in previous.rows where reusableRows[existing.id] == nil {
                reusableRows[existing.id] = existing
            }
        }
        let computedRows: [Row] = TimelineLayout.rows(visible).map { rowValue in
            if let existing = reusableRows.removeValue(forKey: rowValue.id) {
                existing.update(rowValue)
                return existing
            }
            return Row(rowValue)
        }
        rows = computedRows
        userMessages = visible.filter { $0.kind == .userMessage && $0.status != .interrupted }
        fileItems = visible.filter { $0.kind == .fileChange }
        settledWorkCount = visible.reduce(into: 0) { count, item in
            guard item.status != .inProgress else { return }
            switch item.kind {
            case .fileChange, .command, .toolCall: count += 1
            default: break
            }
        }
        sources = visible.filter { $0.kind == .toolCall || $0.kind == .webSearch }
        latestPlan = visible.last { $0.kind == .plan }.flatMap { item in
            (!item.plan.steps.isEmpty || !item.plan.explanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? item : nil
        }

        var lastRowIndexByTurn: [String: Int] = [:]
        var turnOrder: [String] = []
        var rowIndicesByTurn: [String: [Int]] = [:]
        for (index, row) in computedRows.enumerated() {
            let turnID = Self.turnID(of: row.value)
            if !turnID.isEmpty {
                lastRowIndexByTurn[turnID] = index
                if rowIndicesByTurn[turnID] == nil { turnOrder.append(turnID) }
                rowIndicesByTurn[turnID, default: []].append(index)
            }
        }

        var running = Set<String>()
        var streamingReplies = Set<String>()
        var compactionTurns = Set<String>()
        var hiddenCompactions = Set<String>()
        var positions: [String: (row: Row, offset: Int?)] = [:]
        for (rowIndex, row) in computedRows.enumerated() {
            switch row.value {
            case let .assistant(item):
                positions[item.id] = (row, nil)
                if item.status == .inProgress,
                   item.text.contains(where: { !$0.isWhitespace }),
                   lastRowIndexByTurn[item.turnID] == rowIndex {
                    streamingReplies.insert(item.turnID)
                }
            case let .activity(group):
                for (index, item) in group.items.enumerated() {
                    if item.status == .inProgress { running.insert(item.turnID) }
                    if item.kind == .reasoning { positions[item.id] = (row, index) }
                }
            case let .notice(item):
                if item.notice.code == "compaction", item.status == .inProgress {
                    running.insert(item.turnID)
                    if item.turnID == activeTurnID {
                        compactionTurns.insert(item.turnID)
                        hiddenCompactions.insert(row.id)
                    }
                }
            default: break
            }
        }

        var workingAnchor: String?
        var liveTrailingID: String?
        if let activeTurnID, let activeIndices = rowIndicesByTurn[activeTurnID] {
            let activeRows = activeIndices.map { computedRows[$0] }
            let lastUserOffset = activeRows.lastIndex { if case .user = $0.value { true } else { false } }
            let afterUser = lastUserOffset.map { activeRows.dropFirst($0 + 1) } ?? activeRows[...]
            workingAnchor = afterUser.first { if case .user = $0.value { false } else { true } }?.id
            if let lastRow = activeRows.last, case let .activity(group) = lastRow.value,
               group.isInProgress || !group.latestOutcomeFailed {
                liveTrailingID = lastRow.id
            }
        }

        let latestTurnID = turnOrder.last ?? turns.values.max { $0.ordinal < $1.ordinal }?.id
        var folds: [String: TurnFold] = [:]
        var hiddenToTurn: [String: String] = [:]
        for turnID in turnOrder where turnID != activeTurnID {
            guard let turn = turns[turnID],
                  turn.status == .completed || (turn.status == .interrupted && turnID != latestTurnID),
                  let indices = rowIndicesByTurn[turnID]
            else { continue }
            let turnRows = indices.map { computedRows[$0] }.filter {
                if case .user = $0.value { false } else { true }
            }
            let terminalAssistantID = turnRows.last {
                if case .assistant = $0.value { true } else { false }
            }?.id
            let terminalIndex = terminalAssistantID.flatMap { id in turnRows.firstIndex { $0.id == id } } ?? turnRows.count
            let lastCompactionID = turnRows.last {
                if case let .notice(item) = $0.value { item.notice.code == "compaction" } else { false }
            }?.id

            var hidden = Set<String>()
            var hidesNonCompaction = false
            for (offset, row) in turnRows.enumerated() {
                if row.id == terminalAssistantID || row.id == lastCompactionID { continue }
                var isCompactionNotice = false
                switch row.value {
                case .agentSwitch:
                    continue
                case let .notice(item):
                    guard item.kind != .error, item.notice.code == "compaction" else { continue }
                    isCompactionNotice = true
                default:
                    break
                }
                if offset > terminalIndex {
                    switch row.value {
                    case .activity: break
                    case .notice where isCompactionNotice: break
                    default: continue
                    }
                }
                hidden.insert(row.id)
                if !isCompactionNotice { hidesNonCompaction = true }
            }
            guard hidesNonCompaction, let anchor = turnRows.first(where: { hidden.contains($0.id) }) else { continue }
            folds[anchor.id] = TurnFold(
                turnID: turnID,
                anchorRowID: anchor.id,
                hiddenRowIDs: hidden,
                startedAtMs: turn.startedAtMs,
                completedAtMs: turn.completedAtMs,
                interrupted: turn.status == .interrupted,
                changeStats: (turn.hasChangeStats && turn.changeStats.files > 0) ? turn.changeStats : nil
            )
            for rowID in hidden { hiddenToTurn[rowID] = turnID }
        }

        var terminalAssistants = Set<String>()
        for turnID in turnOrder {
            if let lastID = rowIndicesByTurn[turnID]?.last(where: {
                if case .assistant = computedRows[$0].value { true } else { false }
            }) {
                terminalAssistants.insert(computedRows[lastID].id)
            }
        }
        for row in computedRows {
            if case let .assistant(item) = row.value, item.turnID.isEmpty {
                terminalAssistants.insert(row.id)
            }
        }

        var boundaryOrdinals = Set<UInt32>()
        var boundaryTurnIDs = Set<String>()
        for item in visible where item.kind == .agentSwitch {
            if item.notice.code == "agent.switched" || item.notice.code == "context.sync",
               let turn = turns[item.turnID] {
                boundaryOrdinals.insert(turn.ordinal)
                boundaryTurnIDs.insert(turn.id)
            }
        }

        runningTurns = running
        streamingReplyTurns = streamingReplies
        turnFoldsByAnchor = folds
        workingAnchorRowID = workingAnchor
        liveTrailingActivityRowID = liveTrailingID
        activeCompactionTurns = compactionTurns
        terminalAssistantItemIDs = terminalAssistants
        sessionBoundaryTurnOrdinals = boundaryOrdinals
        sessionBoundaryTurnIDs = boundaryTurnIDs
        hiddenActiveCompactionRowIDs = hiddenCompactions
        foldTurnByHiddenRowID = hiddenToTurn
        streams = positions
    }

    public func isRowHidden(_ rowID: String, expandedTurns: Set<String>) -> Bool {
        if hiddenActiveCompactionRowIDs.contains(rowID) { return true }
        if let turnID = foldTurnByHiddenRowID[rowID] {
            return !expandedTurns.contains(turnID)
        }
        return false
    }

    public func foldTurnID(for rowID: String) -> String? {
        foldTurnByHiddenRowID[rowID]
    }

    private static func turnID(of row: TimelineRow) -> String {
        row.turnID
    }

    /// Validate the entire batch before publishing any row changes. Unknown
    /// ids and terminal activity can change the grouping or running indicator.
    public func patch(_ delta: VPThreadDelta, items: [String: VPItem]) -> Bool {
        patchRows(delta, items: items) != nil
    }

    /// Validate and apply a streaming delta in place, returning the rows whose
    /// value changed so incremental consumers (e.g. in-thread find) skip unchanged rows.
    public func patchRows(_ delta: VPThreadDelta, items: [String: VPItem]) -> [Row]? {
        guard delta.turns.isEmpty else { return nil }
        var ids = Set(delta.appends.map(\.itemID))
        for item in delta.items {
            guard !item.toolCall.hasSubagent else { return nil }
            ids.insert(item.id)
        }
        for id in ids {
            guard let slot = streams[id], let item = items[id] else { return nil }
            switch slot.row.unobservedValue {
            case let .assistant(old):
                guard item.kind == .assistantMessage,
                      old.turnID == item.turnID,
                      old.ordinal == item.ordinal,
                      old.status == item.status,
                      old.textTruncated == item.textTruncated,
                      old.text.contains(where: { !$0.isWhitespace }) == item.text.contains(where: { !$0.isWhitespace })
                else { return nil }
            case let .activity(group):
                guard let offset = slot.offset,
                      item.kind == .reasoning,
                      item.status == group.items[offset].status,
                      item.textTruncated == group.items[offset].textTruncated,
                      item.hasActivityDetail == group.items[offset].hasActivityDetail,
                      group.turnID == item.turnID,
                      group.items[offset].ordinal == item.ordinal
                else { return nil }
            default: return nil
            }
        }
        var changed: [Row] = []
        var seenRowIDs: Set<String> = []
        for id in ids {
            guard let slot = streams[id], let item = items[id] else { continue }
            let previousVersion = slot.row.version
            if let offset = slot.offset, case var .activity(group) = slot.row.unobservedValue {
                group.updateReasoning(at: offset, with: item)
                slot.row.update(.activity(group))
            } else {
                slot.row.update(.assistant(item))
            }
            if slot.row.version != previousVersion, seenRowIDs.insert(slot.row.id).inserted {
                changed.append(slot.row)
            }
        }
        return changed
    }
}

public extension TimelineRow {
    var turnID: String {
        switch self {
        case let .user(item), let .assistant(item), let .plan(item), let .notice(item), let .agentSwitch(item): item.turnID
        case let .activity(group): group.turnID
        }
    }
}

/// Evaluates whether a specific turn can be rolled back with the thread's active session.
public enum TurnRollbackPolicy {
    public static func canRollback(
        turnID: String,
        threadID: String? = nil,
        threadSelection: VPModelSelection?,
        currentProvider: VPProviderInstance?,
        providers: [String: VPProviderInstance],
        turns: [String: VPTurn],
        sessionBoundaryTurnOrdinals: Set<UInt32> = [],
        sessionBoundaryTurnIDs: Set<String>? = nil,
        isBusy: Bool
    ) -> Bool {
        guard !isBusy,
              !turnID.isEmpty,
              let currentProvider,
              currentProvider.capabilities.rollback,
              let targetTurn = turns[turnID],
              targetTurn.startedAtMs > 0 else {
            return false
        }
        if let threadID, !threadID.isEmpty, !targetTurn.threadID.isEmpty, targetTurn.threadID != threadID {
            return false
        }
        let currentInstanceID = (threadSelection?.instanceID.isEmpty == false)
            ? threadSelection!.instanceID
            : currentProvider.id
        func matchesCurrentRollbackProvider(_ turn: VPTurn) -> Bool {
            if !turn.selection.instanceID.isEmpty {
                return turn.selection.instanceID == currentInstanceID
                    && (providers[turn.selection.instanceID]?.capabilities.rollback ?? currentProvider.capabilities.rollback)
            }
            return !turn.driver.isEmpty && turn.driver == currentProvider.driver
        }
        guard matchesCurrentRollbackProvider(targetTurn) else { return false }
        for turn in turns.values where turn.threadID == targetTurn.threadID && turn.ordinal > targetTurn.ordinal && turn.startedAtMs > 0 {
            let isBoundary = sessionBoundaryTurnIDs?.contains(turn.id) ?? sessionBoundaryTurnOrdinals.contains(turn.ordinal)
            if !matchesCurrentRollbackProvider(turn) || isBoundary {
                return false
            }
        }
        return true
    }
}
