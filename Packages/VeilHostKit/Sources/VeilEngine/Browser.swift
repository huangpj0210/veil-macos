import Foundation

public enum SurfaceIDKind: IDKind { public static let prefix = "srf" }
public typealias SurfaceID = EntityID<SurfaceIDKind>

/// Why a person holds a browser task space (design §4.5.2).
public enum BrowserHold: String, Codable, Sendable {
    /// No one held it; the person's input took effect directly, released after 2 s of quiet.
    case implicit
    /// The person pressed "Take over".
    case takeover
    /// The agent (or the host) asked the person to do a step.
    case handoff
}

/// Who controls a thread's task space. One controller per space: every page in it shares it.
public enum BrowserController: Codable, Sendable, Equatable {
    case none
    case agent(ThreadID)
    /// `device` is nil while a handoff waits for someone to act on it.
    case human(device: DeviceID?, hold: BrowserHold)

    public var isExplicitHuman: Bool {
        if case let .human(_, hold) = self { hold != .implicit } else { false }
    }
}

public enum PageOrigin: String, Codable, Sendable {
    /// Opened by the thread's agent, or by one of its actions (a popup).
    case agent
    /// Opened by a person, opened while a person held control, or handed to the thread. Never closed by the agent.
    case user
}

public enum PageLifecycleMark: String, Codable, Sendable {
    /// Keep open as a deliverable output for the person after the turn completes.
    case deliverable
    /// Keep open for a later turn while waiting for human input/handoff.
    case handoff
}

public enum PageStatus: String, Codable, Sendable { case open, closed }

/// A host-owned surface class agents may use (SRF-08). Device surfaces share
/// this consent model as they land; the browser enforces it now.
public enum SurfaceAccessKind: String, Codable, Sendable, CaseIterable {
    case browser
    case device
}

/// A browser page (a surface). Its existence, owner and control are events;
/// its frames and input are not (§6.2, §10.1).
public struct BrowserPageRecord: Codable, Sendable, Equatable {
    public var id: SurfaceID
    /// nil: the person's own page, in no task space; agents never see it (BRW-19).
    public var threadID: ThreadID?
    /// "p1", "p2"… within the thread's task space; never reused.
    public var label: String?
    public var origin: PageOrigin
    public var openedBy: SurfaceID?
    public var url: String
    public var title: String
    public var status: PageStatus
    /// A person operated it outside agent control; after the task ends it belongs to them.
    public var humanTouched: Bool
    /// Ephemeral pages auto-close at turn end unless marked deliverable or handoff.
    public var ephemeral: Bool
    public var lifecycleMark: PageLifecycleMark?
    public var markTurnID: TurnID?
    public var createdInTurnID: TurnID?
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: SurfaceID, threadID: ThreadID?, label: String? = nil, origin: PageOrigin, openedBy: SurfaceID? = nil, url: String, title: String = "",
                status: PageStatus = .open, humanTouched: Bool = false, ephemeral: Bool = false, lifecycleMark: PageLifecycleMark? = nil,
                markTurnID: TurnID? = nil, createdInTurnID: TurnID? = nil, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.threadID = threadID
        self.label = label
        self.origin = origin
        self.openedBy = openedBy
        self.url = url
        self.title = title
        self.status = status
        self.humanTouched = humanTouched
        self.ephemeral = ephemeral
        self.lifecycleMark = lifecycleMark
        self.markTurnID = markTurnID
        self.createdInTurnID = createdInTurnID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, threadID, label, origin, openedBy, url, title, status
        case humanTouched, ephemeral, lifecycleMark, markTurnID, createdInTurnID
        case createdAt, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(SurfaceID.self, forKey: .id)
        threadID = try container.decodeIfPresent(ThreadID.self, forKey: .threadID)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        origin = try container.decode(PageOrigin.self, forKey: .origin)
        openedBy = try container.decodeIfPresent(SurfaceID.self, forKey: .openedBy)
        url = try container.decode(String.self, forKey: .url)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        status = try container.decode(PageStatus.self, forKey: .status)
        humanTouched = try container.decodeIfPresent(Bool.self, forKey: .humanTouched) ?? false
        ephemeral = try container.decodeIfPresent(Bool.self, forKey: .ephemeral) ?? false
        lifecycleMark = try container.decodeIfPresent(PageLifecycleMark.self, forKey: .lifecycleMark)
        markTurnID = try container.decodeIfPresent(TurnID.self, forKey: .markTurnID)
        createdInTurnID = try container.decodeIfPresent(TurnID.self, forKey: .createdInTurnID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}

public enum SpaceLifecycle: String, Codable, Sendable { case active, ended }

/// The control state of one thread's browser task space (design §4.5).
public struct BrowserSpaceRecord: Codable, Sendable, Equatable {
    public var threadID: ThreadID
    public var controller: BrowserController
    /// Bumped whenever a person starts or stops holding the space, and when the
    /// task ends: "someone else may have touched it since the agent last looked".
    public var epoch: UInt64
    public var since: Date
    public var lifecycle: SpaceLifecycle
    /// "agent", "user" or "host".
    public var endedBy: String?
    /// The turn in which the task ended; the rest of that turn gets `space_ended`.
    public var endedTurnID: TurnID?
    public var outcome: String?
    public var note: String?
    public var nextLabel: Int
    /// A browser call of this thread was refused while a person held control (BRW-17).
    public var waitingHandback: Bool
    public var refusals: Int
    public var refusalTurnID: TurnID?
    public var handoffRequestID: RequestID?
    /// The page that was active when control came back.
    public var activeLabel: String?
    /// Sites approved for this thread (BRW-07).
    public var allowedSites: [String]
    public var siteRequests: [String: RequestID]

    public init(threadID: ThreadID, now: Date) {
        self.threadID = threadID
        controller = .none
        epoch = 1
        since = now
        lifecycle = .active
        nextLabel = 1
        waitingHandback = false
        refusals = 0
        allowedSites = []
        siteRequests = [:]
    }
}

/// A new page as reported by the control layer.
public struct BrowserPageSeed: Sendable, Equatable {
    public var id: SurfaceID
    public var threadID: ThreadID?
    public var origin: PageOrigin
    public var openedBy: SurfaceID?
    public var url: String
    public var title: String
    public var ephemeral: Bool

    public init(id: SurfaceID, threadID: ThreadID?, origin: PageOrigin, openedBy: SurfaceID? = nil, url: String, title: String = "", ephemeral: Bool = false) {
        self.id = id
        self.threadID = threadID
        self.origin = origin
        self.openedBy = openedBy
        self.url = url
        self.title = title
        self.ephemeral = ephemeral
    }
}

/// Browser control commands (design §4.5.10). Hard stops are domain errors
/// thrown by `decide`; the control layer turns them into tool results.
public enum BrowserCommand: Sendable {
    /// T1: an operation tool needs control.
    case acquire(thread: ThreadID)
    /// A browser call was refused by a hard stop; counted per turn.
    case refused(thread: ThreadID, code: String)
    case pageOpened(BrowserPageSeed)
    case pageUpdated(page: SurfaceID, url: String?, title: String?)
    case pageClosed(page: SurfaceID)
    /// Marks a page's turn-end lifecycle (`deliverable`, `handoff`, or clears mark) and optional ephemeral flag.
    case markPage(page: SurfaceID, mark: PageLifecycleMark?, ephemeral: Bool?)
    /// T6 (agent) and T7 (host): a person must do a step.
    case handoff(thread: ThreadID, reason: String, note: String?)
    /// T13 by the agent: close its pages except `keep`, end the task.
    case finish(thread: ThreadID, keep: [SurfaceID], outcome: String?, note: String?)
    /// From viewers.
    case takeover(thread: ThreadID, device: DeviceID?)
    case handBack(thread: ThreadID, device: DeviceID?, activePage: SurfaceID?)
    case end(thread: ThreadID, device: DeviceID?)
    case viewerGone(thread: ThreadID, device: DeviceID?)
    /// T2/T3: a person's input while no one held the space, and the quiet after it.
    case humanInput(page: SurfaceID, device: DeviceID?)
    case humanIdle(thread: ThreadID)
    /// A person hands their own page to a thread's task space (BRW-10).
    case adopt(page: SurfaceID, thread: ThreadID)
    /// BRW-07: the agent wants a site outside loopback and the declared ones.
    case requestSite(thread: ThreadID, site: String)
    /// SRF-08: first agent use of a browser or device in this consent scope.
    case requestAccess(thread: ThreadID, kind: SurfaceAccessKind, scope: String)
    /// A page asked for a permission the project did not declare (§4.5.9).
    case requestPermission(page: SurfaceID, prompt: Int, origin: String, permissions: [String])
}

/// Text for the model (architecture §19.3): English, versioned, never shown to people.
public enum BrowserTemplates {
    public static let version = "1"

    public static func returned(label: String?) -> String {
        "[Browser control returned] The person has handed the browser task back. Page \(label ?? "p1") was active when they finished; look at it first, since they may have signed in, passed a check, or navigated. Take a fresh snapshot, then continue the original task without repeating steps that are already done."
    }
}
