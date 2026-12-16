import Observation
import VeilProtocol

/// What a team chat leaves out of its timeline (MA-50, MA-51): the rows a
/// member's catch-up leaves between messages, and everything from before
/// "start fresh". The history stays in the thread; only members start over.
public struct ChatTimelineRules: Sendable, Equatable {
    /// Items at or before this ordinal came before "start fresh".
    public var resetOrdinal: UInt64

    public init(resetOrdinal: UInt64 = 0) {
        self.resetOrdinal = resetOrdinal
    }

    static func hides(_ item: VPItem, resetOrdinal: UInt64) -> Bool {
        item.ordinal <= resetOrdinal || (item.kind == .agentSwitch && item.notice.code == "context.sync")
    }
}

/// Keep the row list and its navigation indexes stable while text streams.
/// Independent history pages reuse the existing layout and streaming slots.
@MainActor @Observable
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
        private var canShowChatEvent: Bool

        /// Observe changes of kind when a row is reused, and changes of
        /// content only while the row can present a chat event.
        public var chatEventCandidate: TimelineRow? {
            canShowChatEvent ? value : nil
        }

        fileprivate init(_ value: TimelineRow) {
            self.id = value.id
            self.turnID = value.turnID
            self.isUserMessage = Self.isUser(value)
            self.isActivity = Self.isActivityRow(value)
            self.messageOrdinal = Self.ordinal(of: value)
            self.tracksTurnActive = Self.tracksActive(value)
            self.canShowChatEvent = Self.isChatEventRow(value)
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
                let eligible = Self.isChatEventRow(next)
                if eligible != Self.isChatEventRow(unobservedValue) {
                    canShowChatEvent = eligible
                }
                version &+= 1
                unobservedValue = next
                value = next
            }
        }

        private static func isUser(_ row: TimelineRow) -> Bool {
            if case .user = row { return true }
            return false
        }

        private static func isChatEventRow(_ row: TimelineRow) -> Bool {
            switch row {
            case .user, .notice: true
            default: false
            }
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
    public private(set) var userMessages: [VPItem]
    public private(set) var fileItems: [VPItem]
    public private(set) var settledWorkCount: Int
    public private(set) var sources: [VPItem]
    public private(set) var runningTurns: Set<String>
    public let streamingReplyTurns: Set<String>
    public let foldedActivityRows: [String: [Row]]
    public let turnFoldsByAnchor: [String: TurnFold]
    public let workingAnchorRowID: String?
    public private(set) var liveTrailingActivityRowID: String?
    public let retryingTurnID: String?
    public let activeCompactionTurns: Set<String>
    public let latestPlan: VPItem?
    public let terminalAssistantItemIDs: Set<String>
    public let sessionBoundaryTurnOrdinals: Set<UInt32>
    public let sessionBoundaryTurnIDs: Set<String>
    private let hiddenActiveCompactionRowIDs: Set<String>
    private let foldTurnByHiddenRowID: [String: String]
    @ObservationIgnored private var runningCounts: [String: Int] = [:]
    @ObservationIgnored private var activeTailID: String?
    @ObservationIgnored private var listIndices: [String: Int] = [:]
    @ObservationIgnored private var streams: [String: (row: Row, offset: Int?)] = [:]
    // Only unfinished chat steps, so streaming updates never scan the history.
    private var chatSteps: [String: (turn: String, row: String, ordinal: UInt64, kind: VPItemKind)] = [:]

    public func chatActivity(in turnID: String) -> (rowID: String, status: BottomLiveStatus)? {
        let steps = chatSteps.values.filter { $0.turn == turnID }
        let commands = steps.filter { $0.kind == .command }
        let targets = commands.isEmpty ? steps : commands
        guard let latest = targets.max(by: { $0.ordinal < $1.ordinal }) else { return nil }
        return (latest.row, commands.isEmpty ? .processing : .runningCommands(commands.count))
    }

    private let chatRules: ChatTimelineRules?

    private let layoutTurnIDs: Set<String>
    private let layoutActiveTurnID: String?
    private let containsPlan: Bool

    /// The caller supplies only newly inserted, strictly older items. A shared
    /// turn can change grouping, folds and terminal replies on both sides.
    public func prepending(_ older: [VPItem], turns: [String: VPTurn], activeTurnID: String?,
                           chat: ChatTimelineRules?) -> TimelinePresentation? {
        guard chat == chatRules, activeTurnID == layoutActiveTurnID,
              older.allSatisfy({ !$0.turnID.isEmpty && $0.turnID != activeTurnID &&
                  !layoutTurnIDs.contains($0.turnID) && turns[$0.turnID]?.status != .interrupted })
        else { return nil }
        let prefix = TimelinePresentation(older, turns: turns, chat: chat)
        return TimelinePresentation(prefix: prefix, suffix: self)
    }

    private init(prefix: TimelinePresentation, suffix: TimelinePresentation) {
        chatRules = suffix.chatRules
        layoutActiveTurnID = suffix.layoutActiveTurnID
        layoutTurnIDs = suffix.layoutTurnIDs.union(prefix.layoutTurnIDs)
        containsPlan = suffix.containsPlan || prefix.containsPlan
        latestPlan = suffix.containsPlan ? suffix.latestPlan : prefix.latestPlan
        rows = prefix.rows + suffix.rows
        userMessages = prefix.userMessages + suffix.userMessages
        fileItems = prefix.fileItems + suffix.fileItems
        sources = prefix.sources + suffix.sources
        settledWorkCount = prefix.settledWorkCount + suffix.settledWorkCount
        runningTurns = suffix.runningTurns.union(prefix.runningTurns)
        streamingReplyTurns = suffix.streamingReplyTurns.union(prefix.streamingReplyTurns)
        terminalAssistantItemIDs = suffix.terminalAssistantItemIDs.union(prefix.terminalAssistantItemIDs)
        sessionBoundaryTurnIDs = suffix.sessionBoundaryTurnIDs.union(prefix.sessionBoundaryTurnIDs)
        sessionBoundaryTurnOrdinals = suffix.sessionBoundaryTurnOrdinals.union(prefix.sessionBoundaryTurnOrdinals)
        foldedActivityRows = suffix.foldedActivityRows.merging(prefix.foldedActivityRows) { old, _ in old }
        turnFoldsByAnchor = suffix.turnFoldsByAnchor.merging(prefix.turnFoldsByAnchor) { old, _ in old }
        foldTurnByHiddenRowID = suffix.foldTurnByHiddenRowID.merging(prefix.foldTurnByHiddenRowID) { old, _ in old }
        workingAnchorRowID = suffix.workingAnchorRowID
        liveTrailingActivityRowID = suffix.liveTrailingActivityRowID
        retryingTurnID = suffix.retryingTurnID
        activeCompactionTurns = suffix.activeCompactionTurns
        hiddenActiveCompactionRowIDs = suffix.hiddenActiveCompactionRowIDs
        activeTailID = suffix.activeTailID
        runningCounts = suffix.runningCounts.merging(prefix.runningCounts, uniquingKeysWith: +)
        chatSteps = suffix.chatSteps.merging(prefix.chatSteps) { old, _ in old }
        streams = suffix.streams.merging(prefix.streams) { old, _ in old }
        // Distances from the end keep existing positions valid across prepends.
        listIndices = suffix.listIndices
        for (list, offset) in [(prefix.userMessages, suffix.userMessages.count),
                               (prefix.fileItems, suffix.fileItems.count), (prefix.sources, suffix.sources.count)] {
            for (index, item) in list.reversed().enumerated() { listIndices[item.id] = offset + index }
        }
    }

    public init(
        _ items: [VPItem] = [],
        turns: [String: VPTurn] = [:],
        activeTurnID: String? = nil,
        reusing previous: TimelinePresentation? = nil,
        chat rules: ChatTimelineRules? = nil
    ) {
        chatRules = rules
        let visible = items.compactMap { raw -> VPItem? in
            if raw.toolCall.hasSubagent { return nil }
            if let rules, ChatTimelineRules.hides(raw, resetOrdinal: rules.resetOrdinal) { return nil }
            var item = raw
            // Older hosts emitted upstream retries as synthetic, serverless tool calls.
            if item.kind == .toolCall, item.toolCall.server.isEmpty, item.toolCall.tool == "retry",
               item.toolCall.argumentsSummary.isEmpty {
                item.kind = .error
                item.error = VPVeilError(code: "provider.upstream_retrying", args: ["detail": item.toolCall.resultSummary])
                item.clearToolCall()
            }
            if item.kind == .error, item.error.code == "provider.upstream_retrying", item.status != .failed {
                guard item.status == .inProgress, item.turnID == activeTurnID else { return nil }
            }
            return item
        }
        layoutActiveTurnID = activeTurnID
        layoutTurnIDs = Set(visible.map(\.turnID))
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
        let lastPlan = visible.last { $0.kind == .plan }
        containsPlan = lastPlan != nil
        latestPlan = lastPlan.flatMap { item in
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

        var initialSteps: [String: (turn: String, row: String, ordinal: UInt64, kind: VPItemKind)] = [:]
        var counts: [String: Int] = [:]
        var streamingReplies = Set<String>()
        var retryingTurn: String?
        var compactionTurns = Set<String>()
        var hiddenCompactions = Set<String>()
        var positions: [String: (row: Row, offset: Int?)] = [:]
        for (rowIndex, row) in computedRows.enumerated() {
            switch row.value {
            case let .user(item):
                positions[item.id] = (row, nil)
            case let .assistant(item):
                positions[item.id] = (row, nil)
                if item.status == .inProgress,
                   item.text.contains(where: { !$0.isWhitespace }),
                   lastRowIndexByTurn[item.turnID] == rowIndex {
                    streamingReplies.insert(item.turnID)
                }
            case let .activity(group):
                for (index, item) in group.items.enumerated() {
                    if item.status == .inProgress {
                        counts[item.turnID, default: 0] += 1
                        if rules != nil { initialSteps[item.id] = (item.turnID, row.id, item.ordinal, item.kind) }
                    }
                    positions[item.id] = (row, index)
                }
            case let .notice(item):
                if item.error.code == "provider.upstream_retrying", item.status == .inProgress {
                    retryingTurn = item.turnID
                    counts[item.turnID, default: 0] += 1
                }
                if item.notice.code == "compaction", item.status == .inProgress {
                    counts[item.turnID, default: 0] += 1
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
            activeTailID = activeRows.last?.id
            if let lastRow = activeRows.last, case let .activity(group) = lastRow.value,
               group.isInProgress || !group.latestOutcomeFailed {
                liveTrailingID = lastRow.id
            }
        }

        let latestTurnID = turnOrder.last ?? turns.values.max { $0.ordinal < $1.ordinal }?.id
        var foldedRows: [String: [Row]] = [:]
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
            foldedRows[anchor.id] = turnRows.filter { $0.isActivity && hidden.contains($0.id) }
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

        chatSteps = initialSteps
        runningCounts = counts
        runningTurns = Set(counts.keys)
        streamingReplyTurns = streamingReplies
        foldedActivityRows = foldedRows
        turnFoldsByAnchor = folds
        workingAnchorRowID = workingAnchor
        liveTrailingActivityRowID = liveTrailingID
        retryingTurnID = retryingTurn
        activeCompactionTurns = compactionTurns
        terminalAssistantItemIDs = terminalAssistants
        sessionBoundaryTurnOrdinals = boundaryOrdinals
        sessionBoundaryTurnIDs = boundaryTurnIDs
        hiddenActiveCompactionRowIDs = hiddenCompactions
        foldTurnByHiddenRowID = hiddenToTurn
        streams = positions
        for list in [userMessages, fileItems, sources] {
            for (index, item) in list.reversed().enumerated() { listIndices[item.id] = index }
        }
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

    /// Usage and model labels are read directly from the turn by the row.
    /// Only a change to ordering, status or fold metadata affects layout.
    public static func sameLayout(_ previous: VPTurn?, _ next: VPTurn) -> Bool {
        guard let previous else { return false }
        return previous.status == next.status && previous.ordinal == next.ordinal
            && previous.startedAtMs == next.startedAtMs && previous.completedAtMs == next.completedAtMs
            && previous.hasChangeStats == next.hasChangeStats && previous.changeStats == next.changeStats
    }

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
            // What the chat leaves out cannot change a row.
            if let chatRules, ChatTimelineRules.hides(item, resetOrdinal: chatRules.resetOrdinal) { continue }
            ids.insert(item.id)
        }
        for id in ids {
            guard let slot = streams[id], let item = items[id] else { return nil }
            switch slot.row.unobservedValue {
            case let .user(old):
                guard item.kind == .userMessage, item.status == old.status,
                      item.turnID == old.turnID, item.ordinal == old.ordinal else { return nil }
            case let .assistant(old):
                guard item.kind == .assistantMessage,
                      old.turnID == item.turnID,
                      old.ordinal == item.ordinal,
                      old.status == item.status,
                      old.text.contains(where: { !$0.isWhitespace }) == item.text.contains(where: { !$0.isWhitespace })
                else { return nil }
            case let .activity(group):
                guard let offset = slot.offset,
                      item.kind == group.items[offset].kind, group.turnID == item.turnID,
                      group.items[offset].ordinal == item.ordinal else { return nil }
                // Layout completes non-trailing thoughts and hides empty reasoning groups.
                if item.kind == .reasoning,
                   item.status != group.items[offset].status || item.hasActivityDetail != group.items[offset].hasActivityDetail {
                    return nil
                }
            default: return nil
            }
        }
        var changed: [Row] = []
        var seenRowIDs: Set<String> = []
        for id in ids {
            guard let slot = streams[id], let item = items[id] else { continue }
            let previousVersion = slot.row.version
            if let offset = slot.offset, case var .activity(group) = slot.row.unobservedValue {
                let previous = group.items[offset]
                if item.kind == .reasoning {
                    group.updateReasoning(at: offset, with: item)
                } else {
                    group.items[offset] = item
                    let change = (item.status == .inProgress ? 1 : 0) - (previous.status == .inProgress ? 1 : 0)
                    if change != 0 {
                        if chatRules != nil {
                            chatSteps[id] = change > 0 ? (item.turnID, slot.row.id, item.ordinal, item.kind) : nil
                        }
                        runningCounts[item.turnID, default: 0] += change
                        if runningCounts[item.turnID] == 0 { runningTurns.remove(item.turnID) }
                        else if !runningTurns.contains(item.turnID) { runningTurns.insert(item.turnID) }
                        if item.kind != .webSearch { settledWorkCount -= change }
                    }
                    if let index = listIndices[id] {
                        if item.kind == .fileChange { fileItems[fileItems.count - 1 - index] = item }
                        else { sources[sources.count - 1 - index] = item }
                    }
                }
                if slot.row.id == activeTailID {
                    let live = group.isInProgress || !group.latestOutcomeFailed ? slot.row.id : nil
                    if live != liveTrailingActivityRowID { liveTrailingActivityRowID = live }
                }
                slot.row.update(.activity(group))
            } else if item.kind == .userMessage, let index = listIndices[id] {
                userMessages[userMessages.count - 1 - index] = item
                slot.row.update(.user(item))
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
    /// These failures happen before the agent receives the turn, so retry it directly.
    public static func isWorkspacePreflightFailure(_ turn: VPTurn) -> Bool {
        guard turn.status == .failed, turn.hasError else { return false }
        return [VPErrorCode.workspaceFolderDenied, VPErrorCode.workspaceFolderTimeout,
                VPErrorCode.workspaceFolderUnavailable, VPErrorCode.projectPathNotFound].contains(turn.error.code)
    }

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
