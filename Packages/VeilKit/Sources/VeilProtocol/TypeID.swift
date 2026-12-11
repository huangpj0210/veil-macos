import Foundation
import os

/// Time-ordered identifiers: a type prefix plus a UUIDv7 in lowercase Crockford
/// base32, e.g. `thr_01jf3q6z9ve2s8x4tqk5m7c0bd` (the TypeID layout). They sort
/// by creation time, which keeps indexes local and logs readable (§5.1).
public enum TypeID {
    private static let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz".utf8)
    private static let decodeTable: [UInt8: UInt8] = {
        var table: [UInt8: UInt8] = [:]
        for (index, char) in alphabet.enumerated() { table[char] = UInt8(index) }
        return table
    }()

    private struct ClockState { var lastMillis: UInt64 = 0; var counter: UInt16 = 0 }
    private static let clock = OSAllocatedUnfairLock(initialState: ClockState())

    /// Creates a new identifier with the given prefix (lowercase letters only).
    public static func make(_ prefix: String, now: Date = Date()) -> String {
        "\(prefix)_\(encode(uuidV7(now: now)))"
    }

    /// Deterministic construction for pure code paths: the caller supplies the
    /// timestamp, a counter and at least 8 bytes of entropy (e.g. a hash).
    public static func make(_ prefix: String, millis: UInt64, counter: UInt16, entropy: some Sequence<UInt8>) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 { bytes[index] = UInt8(truncatingIfNeeded: millis >> (8 * (5 - index))) }
        bytes[6] = 0x70 | UInt8(truncatingIfNeeded: (counter >> 8) & 0x0F)
        bytes[7] = UInt8(truncatingIfNeeded: counter)
        var iterator = entropy.makeIterator()
        for index in 8..<16 { bytes[index] = iterator.next() ?? 0 }
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return "\(prefix)_\(encode(bytes))"
    }

    /// RFC 9562 UUIDv7 with a 12-bit monotonic counter in `rand_a`, so ids made
    /// within the same millisecond still sort in creation order.
    static func uuidV7(now: Date) -> [UInt8] {
        let wallMillis = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        let (millis, counter) = clock.withLock { state -> (UInt64, UInt16) in
            if wallMillis > state.lastMillis {
                state.lastMillis = wallMillis
                state.counter = UInt16.random(in: 0..<0x400)
            } else if state.counter < 0xFFF {
                state.counter += 1
            } else {
                state.lastMillis += 1
                state.counter = 0
            }
            return (state.lastMillis, state.counter)
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 { bytes[index] = UInt8(truncatingIfNeeded: millis >> (8 * (5 - index))) }
        bytes[6] = 0x70 | UInt8(truncatingIfNeeded: counter >> 8)
        bytes[7] = UInt8(truncatingIfNeeded: counter)
        var rng = SystemRandomNumberGenerator()
        for index in 8..<16 { bytes[index] = rng.next() }
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return bytes
    }

    /// Encodes 128 bits as 26 base32 characters (two leading zero bits).
    static func encode(_ bytes: [UInt8]) -> String {
        precondition(bytes.count == 16)
        var high = UInt64(0), low = UInt64(0)
        for index in 0..<8 { high = high << 8 | UInt64(bytes[index]) }
        for index in 8..<16 { low = low << 8 | UInt64(bytes[index]) }
        var output = [UInt8](repeating: 0, count: 26)
        for position in 0..<26 {
            let shift = 125 - position * 5
            let value: UInt64
            if shift >= 64 {
                value = high >> UInt64(shift - 64)
            } else if shift > 59 {
                value = (high << UInt64(64 - shift)) | (low >> UInt64(shift))
            } else {
                value = low >> UInt64(shift)
            }
            output[position] = alphabet[Int(value & 0x1F)]
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// Validates the shape of an identifier with the expected prefix.
    public static func isValid(_ value: String, prefix: String) -> Bool {
        let parts = value.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == prefix, parts[1].utf8.count == 26,
              let first = parts[1].utf8.first, let firstValue = decodeTable[first], firstValue < 8
        else { return false }
        return parts[1].utf8.allSatisfy { decodeTable[$0] != nil }
    }

    /// Milliseconds since the epoch embedded in the identifier.
    public static func timestampMillis(of value: String) -> UInt64? {
        guard let suffix = value.split(separator: "_", maxSplits: 1).last, suffix.utf8.count == 26 else { return nil }
        var high = UInt64(0)
        for char in suffix.utf8.prefix(10) {
            guard let digit = decodeTable[char] else { return nil }
            high = high << 5 | UInt64(digit)
        }
        // The first 10 characters carry 50 bits: 2 padding bits + 48 bits of time.
        return high & 0xFFFF_FFFF_FFFF
    }
}
