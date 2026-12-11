import Foundation

public struct SubagentContent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case task, action, message, result }
    public var kind: Kind
    public var ordinal: UInt64
    public var text: String
    public var append: Bool

    public init(_ kind: Kind, _ text: String, ordinal: UInt64 = 0, append: Bool = false) {
        self.kind = kind
        self.ordinal = ordinal
        self.text = text
        self.append = append
    }
}

public struct TextOp: Codable, Sendable, Equatable {
    public var itemID: ItemID
    public var threadID: ThreadID
    public var text: String
    /// Replace the accumulated text instead of appending.
    public var replace: Bool
}

/// The change log. Each event carries the new value of one entity (or an
/// ordered text operation), so resuming a subscription is "apply every change
/// after the cursor". Projections remain the source of truth; the log keeps a
/// bounded window for resume and audit (§6.2). Stored events must stay
/// decodable across versions: only add optional fields.
public enum EventPayload: Codable, Sendable, Equatable {
    case project(ProjectRecord)
    case projectDeleted(ProjectID)
    case instance(InstanceRecord)
    case instanceDeleted(InstanceID)
    case session(SessionRecord)
    case thread(ThreadRecord)
    case turn(TurnRecord)
    case item(ItemRecord)
    case text(TextOp)
    case subagentContext(item: ItemID, content: SubagentContent, date: Date)
    case request(RequestRecord)
    case browserSpace(BrowserSpaceRecord)
    case browserPage(BrowserPageRecord)

    /// Threads whose subscribers care about this event.
    public var threadIDs: [ThreadID] {
        switch self {
        case .project, .projectDeleted, .instance, .instanceDeleted, .subagentContext: []
        case let .session(record): [record.threadID]
        case let .thread(record): [record.id]
        case let .turn(record): [record.threadID]
        case let .item(record): [record.threadID]
        case let .text(op): [op.threadID]
        case let .request(record): record.threadID == record.presentThreadID ? [record.threadID] : [record.threadID, record.presentThreadID]
        case let .browserSpace(record): [record.threadID]
        case let .browserPage(record): record.threadID.map { [$0] } ?? []
        }
    }

    var kindName: String {
        switch self {
        case .project: "project"
        case .projectDeleted: "project_deleted"
        case .instance: "instance"
        case .instanceDeleted: "instance_deleted"
        case .session: "session"
        case .thread: "thread"
        case .turn: "turn"
        case .item: "item"
        case .text: "text"
        case .subagentContext: "subagent_context"
        case .request: "request"
        case .browserSpace: "browser_space"
        case .browserPage: "browser_page"
        }
    }
}

public struct StoredEvent: Sendable, Equatable {
    public let seq: UInt64
    public let payload: EventPayload
}

/// Published to subscribers after a transaction commits.
public struct CommitNotification: Sendable {
    public let events: [StoredEvent]
    public var lastSeq: UInt64 { events.last?.seq ?? 0 }
}
