import Foundation
import SwiftProtobuf

/// Length-prefixed framing for stream transports (Unix socket; the record layer
/// of the secure channel does its own chunking). Each frame is a 4-byte
/// big-endian length followed by a serialized `VPFrame`. Size limits apply
/// before any decoding happens (§11.5).
public enum FrameCodec {
    public static let defaultMaxFrameBytes = 8 * 1024 * 1024

    public enum Failure: Error, Equatable, Sendable {
        case frameTooLarge(Int)
        case malformed
    }

    public static func encode(_ frame: VPFrame, maxFrameBytes: Int = defaultMaxFrameBytes) throws -> Data {
        let body: Data = try frame.serializedData()
        guard body.count <= maxFrameBytes, body.count <= Int(UInt32.max) else {
            throw Failure.frameTooLarge(body.count)
        }
        var output = Data(capacity: body.count + 4)
        let length = UInt32(body.count)
        output.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        output.append(body)
        return output
    }
}

/// Incremental decoder: feed bytes as they arrive, pull complete frames.
public struct FrameDecoder: Sendable {
    public let maxFrameBytes: Int
    private var buffer = Data()
    private var offset = 0

    public init(maxFrameBytes: Int = FrameCodec.defaultMaxFrameBytes) {
        self.maxFrameBytes = maxFrameBytes
    }

    public var bufferedByteCount: Int { buffer.count - offset }

    public mutating func append(_ bytes: Data) {
        if offset == buffer.count {
            buffer = Data()
            offset = 0
        }
        buffer.append(bytes)
    }

    /// Returns the next complete frame, or nil if more bytes are needed.
    public mutating func next() throws -> VPFrame? {
        guard bufferedByteCount >= 4 else { return nil }
        let start = buffer.startIndex + offset
        let length = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
        guard length >= 0, length <= maxFrameBytes else { throw FrameCodec.Failure.frameTooLarge(length) }
        guard bufferedByteCount >= 4 + length else { return nil }
        let body = buffer.subdata(in: (start + 4)..<(start + 4 + length))
        offset += 4 + length
        if offset == buffer.count {
            buffer = Data()
            offset = 0
        } else if offset >= 4096 && offset * 2 >= buffer.count {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            offset = 0
        }
        do {
            return try VPFrame(serializedBytes: body)
        } catch {
            throw FrameCodec.Failure.malformed
        }
    }
}
