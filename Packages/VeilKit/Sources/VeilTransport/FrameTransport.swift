import Foundation
import os
import VeilProtocol

/// A bidirectional, ordered channel of VP frames. The Unix socket, the secure
/// channel (LAN, relay) and in-process pairs all provide this, so everything
/// above it is transport-agnostic (§13.1).
public protocol FrameTransport: AnyObject, Sendable {
    /// Inbound frames in arrival order. Finishes on close; throws on failure.
    var inbound: AsyncThrowingStream<VPFrame, any Error> { get }
    /// Queues a frame for sending. Never blocks; a peer that stops reading is
    /// disconnected once the bounded send buffer overflows.
    func send(_ frame: VPFrame)
    func close()
    /// Who is on the other end, as established by the transport.
    var peer: PeerIdentity { get }
}

public struct PeerIdentity: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Same machine, same user, verified by the kernel (Unix socket).
        case localUser(uid: UInt32, pid: Int32?)
        /// A paired device authenticated by the secure channel.
        case device(id: String)
        /// In-process (tests, demo host).
        case inProcess
    }

    public var kind: Kind
    public init(_ kind: Kind) { self.kind = kind }
}

public enum TransportError: Error, Equatable, Sendable {
    case pathTooLong(String)
    case addressInUse(String)
    case system(String, Int32)
    case closed
    case sendBufferOverflow
}

/// Two connected in-memory transports. Used by tests and by the in-process
/// demo host on iOS (§17.6).
public final class InMemoryTransport: FrameTransport {
    private final class WeakPartner: @unchecked Sendable {
        weak var value: InMemoryTransport?
        init(_ value: InMemoryTransport?) { self.value = value }
    }

    public let inbound: AsyncThrowingStream<VPFrame, any Error>
    private let continuation: AsyncThrowingStream<VPFrame, any Error>.Continuation
    private let partner = OSAllocatedUnfairLock<WeakPartner?>(initialState: nil)
    public let peer = PeerIdentity(.inProcess)

    private init() {
        (inbound, continuation) = AsyncThrowingStream<VPFrame, any Error>.makeStream()
    }

    public static func pair() -> (InMemoryTransport, InMemoryTransport) {
        let left = InMemoryTransport(), right = InMemoryTransport()
        left.partner.withLock { $0 = WeakPartner(right) }
        right.partner.withLock { $0 = WeakPartner(left) }
        return (left, right)
    }

    public func send(_ frame: VPFrame) {
        partner.withLock { $0?.value }?.continuation.yield(frame)
    }

    public func close() {
        let other = partner.withLock { partner -> InMemoryTransport? in
            defer { partner = nil }
            return partner?.value
        }
        continuation.finish()
        other?.partner.withLock { $0 = nil }
        other?.continuation.finish()
    }

    deinit {
        close()
    }
}
