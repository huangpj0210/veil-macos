import SwiftProtobuf

public enum VPProtocol {
    /// Shown in diagnostics. Compatibility is decided by `schemaFingerprint`
    /// alone: host and client must be built from the same schema (§11.4).
    public static let current = VPProtocolVersion.with { $0.major = 1; $0.minor = 7 }

    /// The first characters of a fingerprint, enough to tell two builds apart in an error.
    public static func shortFingerprint(_ fingerprint: String) -> String {
        fingerprint.isEmpty ? "none" : String(fingerprint.prefix(12))
    }
}

extension VPProtocolVersion: Comparable {
    public static func < (lhs: VPProtocolVersion, rhs: VPProtocolVersion) -> Bool {
        (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
    }
}

extension Message {
    /// Decodes a payload, treating an empty buffer as the default message.
    public init(payload: some Sequence<UInt8>) throws {
        try self.init(serializedBytes: Array(payload))
    }

    public func payload() throws -> [UInt8] { try serializedBytes() }
}
