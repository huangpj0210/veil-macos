import Foundation

/// Bounded O(1)-amortized circular byte ring buffer for host terminal scrollback (WS-06, §9.5).
/// Enforces dual bounds on byte capacity and newline count so fast burst output
/// never triggers quadratic array shifts or unbounded heap growth.
public struct TerminalRingBuffer: Sendable {
    public let maxBytes: Int
    public let maxLines: Int

    private var storage: [UInt8]
    private var head: Int = 0
    public private(set) var count: Int = 0
    public private(set) var lineCount: Int = 0
    public private(set) var truncated: Bool = false

    public init(maxBytes: Int = 4 * 1024 * 1024, maxLines: Int = 20_000) {
        self.maxBytes = max(256, maxBytes)
        self.maxLines = max(1, maxLines)
        self.storage = []
    }

    public var isEmpty: Bool { count == 0 }

    /// Appends raw PTY bytes into the circular buffer, evicting oldest bytes/lines as needed.
    public mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            appendBytes(UnsafeBufferPointer(start: base, count: raw.count))
        }
    }

    /// Appends raw bytes from a pointer slice.
    public mutating func appendBytes(_ bytes: UnsafeBufferPointer<UInt8>) {
        let incomingCount = bytes.count
        guard incomingCount > 0 else { return }

        if incomingCount >= maxBytes {
            // Keep only the newest maxBytes tail, then trim to maxLines if needed.
            let skip = incomingCount - maxBytes
            ensureCapacity(maxBytes)
            head = 0
            count = maxBytes
            truncated = true
            let tail = UnsafeBufferPointer(start: bytes.baseAddress! + skip, count: maxBytes)
            storage.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.update(from: tail.baseAddress!, count: maxBytes)
            }
            lineCount = countNewlines(in: tail)
            trimExcessLines()
            return
        }

        ensureCapacity(min(maxBytes, count + incomingCount))
        let cap = storage.count

        // Evict enough bytes first so count + incomingCount <= maxBytes.
        if count + incomingCount > maxBytes {
            dropOldestBytes(count + incomingCount - maxBytes)
        }

        let writeStart = (head + count) % cap
        let firstPart = min(incomingCount, cap - writeStart)
        let secondPart = incomingCount - firstPart
        storage.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.advanced(by: writeStart).update(from: bytes.baseAddress!, count: firstPart)
            if secondPart > 0 {
                dst.baseAddress!.update(from: bytes.baseAddress!.advanced(by: firstPart), count: secondPart)
            }
        }
        count += incomingCount
        lineCount += countNewlines(in: bytes)
        trimExcessLines()
    }

    /// Copies the bounded scrollback bytes in chronological order.
    public func snapshot() -> (data: Data, truncated: Bool) {
        guard count > 0 else { return (Data(), truncated) }
        var out = Data(count: count)
        let cap = storage.count
        let firstPart = min(count, cap - head)
        let secondPart = count - firstPart
        out.withUnsafeMutableBytes { dst in
            guard let outBase = dst.bindMemory(to: UInt8.self).baseAddress else { return }
            storage.withUnsafeBufferPointer { src in
                outBase.update(from: src.baseAddress!.advanced(by: head), count: firstPart)
                if secondPart > 0 {
                    outBase.advanced(by: firstPart).update(from: src.baseAddress!, count: secondPart)
                }
            }
        }
        return (out, truncated)
    }

    public mutating func clear() {
        head = 0
        count = 0
        lineCount = 0
        truncated = false
    }

    private mutating func ensureCapacity(_ needed: Int) {
        guard storage.count < needed else { return }
        // Grow geometrically up to maxBytes to avoid reallocating on small outputs while
        // keeping initial memory tiny for idle terminals.
        var newCap = max(4096, storage.count)
        while newCap < needed { newCap = min(maxBytes, newCap * 2) }
        if newCap == storage.count { return }

        var next = [UInt8](repeating: 0, count: newCap)
        if count > 0 {
            let oldCap = storage.count
            let firstPart = min(count, oldCap - head)
            let secondPart = count - firstPart
            next.withUnsafeMutableBufferPointer { dst in
                storage.withUnsafeBufferPointer { src in
                    dst.baseAddress!.update(from: src.baseAddress!.advanced(by: head), count: firstPart)
                    if secondPart > 0 {
                        dst.baseAddress!.advanced(by: firstPart).update(from: src.baseAddress!, count: secondPart)
                    }
                }
            }
        }
        storage = next
        head = 0
    }

    private mutating func dropOldestBytes(_ dropCount: Int) {
        let actual = min(dropCount, count)
        guard actual > 0 else { return }
        let cap = storage.count
        var droppedLines = 0
        for i in 0..<actual {
            if storage[(head + i) % cap] == 0x0A {
                droppedLines += 1
            }
        }
        head = (head + actual) % cap
        count -= actual
        lineCount = max(0, lineCount - droppedLines)
        truncated = true
    }

    private mutating func trimExcessLines() {
        guard lineCount > maxLines, count > 0 else { return }
        let cap = storage.count
        var toDrop = lineCount - maxLines
        var offset = 0
        while offset < count && toDrop > 0 {
            let byte = storage[(head + offset) % cap]
            offset += 1
            if byte == 0x0A {
                toDrop -= 1
            }
        }
        head = (head + offset) % cap
        count -= offset
        lineCount -= (lineCount - maxLines) - toDrop
        truncated = true
    }

    private func countNewlines(in bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var total = 0
        for b in bytes where b == 0x0A { total += 1 }
        return total
    }
}
