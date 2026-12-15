import Foundation
import os

/// Foundation rejects a whole JSON line for one malformed character. Node-based
/// CLIs produce such lines when they cut a string in the middle of an emoji
/// (`"ab\ud83d"`), and a rejected line can be the frame that ends a turn. A
/// line that fails strict parsing is repaired and parsed once more; the frame
/// keeps its meaning and only the broken character becomes U+FFFD.
enum LenientJSON {
    /// Parses a protocol line. `repaired` is true when the strict parse failed
    /// and the repaired line parsed.
    static func parse(_ line: Data) -> (value: JSONValue, repaired: Bool)? {
        if let value = try? JSONValue.parse(line) { return (value, false) }
        guard let fixed = repair(line), let value = try? JSONValue.parse(fixed) else { return nil }
        return (value, true)
    }

    /// The line with invalid UTF-8 and unpaired surrogate escapes replaced, or
    /// nil when there was nothing of that kind to fix.
    static func repair(_ line: Data) -> Data? {
        // Invalid byte sequences decode to U+FFFD here.
        let text = String(decoding: line, as: UTF8.self)
        let bytes = Array(text.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        var changed = bytes.count != line.count || !bytes.elementsEqual(line)
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "\\"), index + 1 < bytes.count else {
                output.append(bytes[index])
                index += 1
                continue
            }
            // An escaped backslash consumes both characters, so the `u` after
            // it in `\\ud83d` is ordinary text.
            guard bytes[index + 1] == UInt8(ascii: "u"), let unit = hex4(bytes, at: index + 2) else {
                output.append(bytes[index])
                output.append(bytes[index + 1])
                index += 2
                continue
            }
            let isHigh = (0xD800...0xDBFF).contains(unit)
            let isLow = (0xDC00...0xDFFF).contains(unit)
            if isHigh, index + 11 < bytes.count, bytes[index + 6] == UInt8(ascii: "\\"), bytes[index + 7] == UInt8(ascii: "u"),
               let next = hex4(bytes, at: index + 8), (0xDC00...0xDFFF).contains(next) {
                output.append(contentsOf: bytes[index..<index + 12])
                index += 12
            } else if isHigh || isLow {
                output.append(contentsOf: replacement)
                index += 6
                changed = true
            } else {
                output.append(contentsOf: bytes[index..<index + 6])
                index += 6
            }
        }
        return changed ? Data(output) : nil
    }

    private static let replacement = Array("\\ufffd".utf8)

    private static func hex4(_ bytes: [UInt8], at start: Int) -> UInt32? {
        guard start + 4 <= bytes.count else { return nil }
        var value: UInt32 = 0
        for byte in bytes[start..<start + 4] {
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A")) + 10
            default: return nil
            }
            value = value << 4 | digit
        }
        return value
    }
}

/// Counts protocol lines that were repaired or could not be read at all, so a
/// stuck turn can be told apart from a quiet one (OPS-02). No payload is kept.
final class FrameHealth: Sendable {
    struct Counts: Sendable, Equatable {
        var repaired: UInt64 = 0
        var dropped: UInt64 = 0
    }

    private let counts = OSAllocatedUnfairLock(initialState: Counts())
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "frames")
    private let driver: String

    init(driver: String) {
        self.driver = driver
    }

    var snapshot: Counts { counts.withLock { $0 } }

    /// Parses a line and records what happened to it.
    func parse(_ line: Data) -> JSONValue? {
        guard let parsed = LenientJSON.parse(line) else {
            let total = counts.withLock { counts -> UInt64 in
                counts.dropped &+= 1
                return counts.dropped
            }
            // The first few are worth a log line each; after that, every hundredth.
            if total <= 3 || total % 100 == 0 {
                log.error("\(self.driver, privacy: .public): unreadable protocol line dropped (\(line.count) bytes, \(total) so far)")
            }
            return nil
        }
        if parsed.repaired {
            let total = counts.withLock { counts -> UInt64 in
                counts.repaired &+= 1
                return counts.repaired
            }
            if total <= 3 || total % 100 == 0 {
                log.notice("\(self.driver, privacy: .public): repaired a malformed protocol line (\(total) so far)")
            }
        }
        return parsed.value
    }
}
