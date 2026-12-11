import SwiftProtobuf

public enum VPProtocol {
    /// Current wire version. Bump `minor` for compatible additions only (§11.4).
    public static let current = VPProtocolVersion.with { $0.major = 1; $0.minor = 0 }
    /// Oldest client the host still serves with full access. The host supports
    /// at least the two previous minor versions.
    public static let minimumClient = VPProtocolVersion.with { $0.major = 1; $0.minor = 0 }
}

extension VPProtocolVersion: Comparable {
    public static func < (lhs: VPProtocolVersion, rhs: VPProtocolVersion) -> Bool {
        (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
    }
}

extension VPScope: Comparable {
    public static func < (lhs: VPScope, rhs: VPScope) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Whether a connection holding `self` may perform an op that requires `required`.
    public func permits(_ required: VPScope) -> Bool {
        if case .UNRECOGNIZED = self { return false }
        return self >= required
    }
}

extension Message {
    /// Decodes a payload, treating an empty buffer as the default message.
    public init(payload: some Sequence<UInt8>) throws {
        try self.init(serializedBytes: Array(payload))
    }

    public func payload() throws -> [UInt8] { try serializedBytes() }
}
