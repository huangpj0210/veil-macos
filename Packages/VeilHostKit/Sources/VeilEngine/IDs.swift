import CryptoKit
import Foundation
import VeilProtocol

public protocol IDKind: Sendable { static var prefix: String { get } }

/// A typed, time-ordered identifier (`thr_…`). Veil's own ids are primary keys;
/// agents' native ids are only stored as references (§5.1).
public struct EntityID<Kind: IDKind>: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }

    public init?(validating rawValue: String) {
        guard TypeID.isValid(rawValue, prefix: Kind.prefix) else { return nil }
        self.rawValue = rawValue
    }

    /// A fresh id from the wall clock. Never call this inside `decide`.
    public static func make() -> Self { Self(TypeID.make(Kind.prefix)) }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum ProjectIDKind: IDKind { public static let prefix = "prj" }
public enum ThreadIDKind: IDKind { public static let prefix = "thr" }
public enum TurnIDKind: IDKind { public static let prefix = "trn" }
public enum ItemIDKind: IDKind { public static let prefix = "itm" }
public enum RequestIDKind: IDKind { public static let prefix = "req" }
public enum CommandIDKind: IDKind { public static let prefix = "cmd" }
public enum EffectIDKind: IDKind { public static let prefix = "eff" }
public enum InstanceIDKind: IDKind { public static let prefix = "pin" }
public enum SessionIDKind: IDKind { public static let prefix = "ses" }
public enum TaskIDKind: IDKind { public static let prefix = "tsk" }
public enum TaskRoundIDKind: IDKind { public static let prefix = "trd" }
public enum TaskDeliveryIDKind: IDKind { public static let prefix = "tdl" }
public enum TaskReviewIDKind: IDKind { public static let prefix = "trv" }

public typealias ProjectID = EntityID<ProjectIDKind>
public typealias ThreadID = EntityID<ThreadIDKind>
public typealias TurnID = EntityID<TurnIDKind>
public typealias ItemID = EntityID<ItemIDKind>
public typealias RequestID = EntityID<RequestIDKind>
public typealias CommandID = EntityID<CommandIDKind>
public typealias EffectID = EntityID<EffectIDKind>
public typealias InstanceID = EntityID<InstanceIDKind>
public typealias SessionID = EntityID<SessionIDKind>
public typealias TaskID = EntityID<TaskIDKind>
public typealias TaskRoundID = EntityID<TaskRoundIDKind>
public typealias TaskDeliveryID = EntityID<TaskDeliveryIDKind>
public typealias TaskReviewID = EntityID<TaskReviewIDKind>

/// Mints ids deterministically from a command, so `decide` stays a pure
/// function: the same envelope always yields the same ids.
struct IDMint {
    private let seed: String
    private let millis: UInt64
    private var counter: UInt16 = 0

    init(envelope: CommandEnvelope) {
        seed = envelope.id.rawValue
        millis = UInt64(max(0, envelope.issuedAt.timeIntervalSince1970 * 1000))
    }

    mutating func next<Kind: IDKind>(_: Kind.Type = Kind.self) -> EntityID<Kind> {
        let digest = SHA256.hash(data: Data("\(seed):\(counter)".utf8))
        let id = TypeID.make(Kind.prefix, millis: millis, counter: counter, entropy: digest)
        counter &+= 1
        return EntityID(id)
    }
}
