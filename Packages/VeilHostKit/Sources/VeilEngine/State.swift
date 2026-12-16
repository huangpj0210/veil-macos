import Foundation
import HashTreeCollections

public struct EngineConfig: Sendable, Equatable {
    /// Allowed values for both concurrency limits.
    public static let limitRange = 1...16

    public var worktreesRoot: String
    public var scratchRoot: String
    public var globalConcurrency: Int
    public var perProjectConcurrency: Int
    public var replyLanguage: ReplyLanguagePreference
    public var globalGuardrails: GuardrailPolicy?
    public var summaryEffects = false

    public init(worktreesRoot: String, scratchRoot: String, globalConcurrency: Int = 8, perProjectConcurrency: Int = 4,
                replyLanguage: ReplyLanguagePreference = .system,
                globalGuardrails: GuardrailPolicy? = nil) {
        self.worktreesRoot = worktreesRoot
        self.scratchRoot = scratchRoot
        self.globalConcurrency = globalConcurrency
        self.perProjectConcurrency = perProjectConcurrency
        self.replyLanguage = replyLanguage
        self.globalGuardrails = globalGuardrails
    }
}

/// In-memory projections that `decide` reads. Threads, projects, instances and
/// sessions are fully resident; turns, items and requests keep a hot set (open
/// work plus each thread's latest turn). Cold records are loaded on demand
/// before `decide` runs.
///
/// `decide` returns a new state while the processor still holds the old one, so
/// the large maps are persistent hash trees: changing one record copies a few
/// tree nodes instead of the whole map (a `Dictionary` copied every resident
/// thread on every command, linear in history).
public struct EngineState: Sendable, Equatable {
    public var config: EngineConfig
    public var bootID: String
    public var projects: [ProjectID: ProjectRecord] = [:]
    public var threads: TreeDictionary<ThreadID, ThreadRecord> = [:]
    public var tasks: TreeDictionary<TaskID, TaskRecord> = [:]
    public var turns: TreeDictionary<TurnID, TurnRecord> = [:]
    public var items: TreeDictionary<ItemID, ItemRecord> = [:]
    public var requests: TreeDictionary<RequestID, RequestRecord> = [:]
    public var sessions: [SessionID: SessionRecord] = [:]
    /// Confirmed by the adapter in this host process. A parked session can
    /// still be live, and a persisted native id alone never proves liveness.
    var liveSessions: Set<SessionID> = []
    /// Only the process doing the removal holds this reservation.
    var cleaningWorktrees = Set<ThreadID>()
    /// Last activity timestamp of live sessions in this host process, for idle reaping (§7.9).
    var sessionLastActivity: [SessionID: Date] = [:]
    public var instances: [InstanceID: InstanceRecord] = [:]
    /// Browser task spaces by thread, and open browser pages (design §4.5).
    public var browserSpaces: [ThreadID: BrowserSpaceRecord] = [:]
    public var browserPages: [SurfaceID: BrowserPageRecord] = [:]
    /// Index of hot items by (turn, native id); maintained by `insert(item:)`.
    private(set) var nativeItems: TreeDictionary<String, ItemID> = [:]

    public init(config: EngineConfig, bootID: String) {
        self.config = config
        self.bootID = bootID
    }

    public func openRequests(presentedIn threadID: ThreadID) -> [RequestRecord] {
        requests.values.filter { $0.presentThreadID == threadID && $0.status == .open }.sorted { $0.id < $1.id }
    }

    func item(nativeID: String, turnID: TurnID) -> ItemRecord? {
        nativeItems[Self.nativeKey(turnID, nativeID)].flatMap { items[$0] }
    }

    mutating func put(item: ItemRecord) {
        items[item.id] = item
        if let nativeID = item.nativeID, let turnID = item.turnID { nativeItems[Self.nativeKey(turnID, nativeID)] = item.id }
    }

    private static func nativeKey(_ turnID: TurnID, _ nativeID: String) -> String { "\(turnID.rawValue)|\(nativeID)" }

    func request(nativeID: String, sessionID: SessionID) -> RequestRecord? {
        requests.values.first { $0.sessionID == sessionID && $0.nativeID == nativeID && $0.status == .open }
    }

    var activeTurnCount: Int { turns.values.filter { $0.status.isActive }.count }

    func activeTurnCount(projectID: ProjectID) -> Int {
        turns.values.filter { $0.status.isActive && threads[$0.threadID]?.projectID == projectID }.count
    }

    /// Drops finished work from the hot set. Active/later threads keep their latest turn.
    mutating func evictCold() {
        let keepTurns = Set(threads.values.flatMap { thread -> [TurnID?] in
            let keepLast = (thread.lifecycle != .archived && thread.lifecycle != .done)
                || thread.activeTurnID != nil || thread.settlingTurnID != nil || !thread.queuedTurnIDs.isEmpty
            return [thread.activeTurnID, keepLast ? thread.lastTurnID : nil, thread.settlingTurnID] + thread.queuedTurnIDs.map(Optional.some)
        }.compactMap { $0 })
        turns = turns.filter { keepTurns.contains($0.key) || !$0.value.status.isTerminal }
        items = items.filter { item in item.value.status == .inProgress || item.value.turnID.map { keepTurns.contains($0) } ?? false }
        requests = requests.filter { $0.value.status == .open || $0.value.turnID.map { keepTurns.contains($0) } ?? false }
        nativeItems = nativeItems.filter { items[$0.value] != nil }
        let referencedSessions = Set(threads.values.compactMap(\.activeSessionID) + turns.values.compactMap(\.sessionID))
        sessions = sessions.filter { $0.value.status != .closed || referencedSessions.contains($0.key) }
        browserPages = browserPages.filter { $0.value.status == .open }
        tasks = tasks.filter { $0.value.isActiveInShell }
    }
}

public struct AttentionCounts: Sendable, Equatable {
    /// The single "needs you" number for the menu bar, Dynamic Island and badges.
    public var needsYou: Int
    public var running: Int
}

extension EngineState {
    public var counts: AttentionCounts {
        var counts = AttentionCounts(needsYou: 0, running: 0)
        for thread in threads.values where thread.lifecycle == .active {
            if thread.status.needsYou, !thread.weakAttention { counts.needsYou += 1 }
            if thread.status.isRunning { counts.running += 1 }
        }
        return counts
    }
}
