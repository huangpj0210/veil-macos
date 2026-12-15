import Foundation
import Testing
@testable import VeilHostServices

/// Correctness invariants for the circular scrollback ring: the byte/line dual bounds,
/// the truncated flag, and above all the suffix invariant — the snapshot must always be
/// a byte-exact tail of everything ever appended. Only throughput was benchmarked before.
@Suite struct TerminalRingBufferCorrectnessTests {

    /// Deterministic xorshift so failures reproduce exactly.
    private struct Lcg {
        var state: UInt64
        mutating func next(_ upper: UInt64) -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z = z ^ (z >> 31)
            return z % upper
        }
    }

    private static func newlineCount(_ data: Data) -> Int {
        data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
    }

    @Test func snapshotIsAlwaysExactSuffixUnderRandomizedInterleavings() {
        var rng = Lcg(state: 42)
        let maxBytes = 1024
        let maxLines = 40
        var ring = TerminalRingBuffer(maxBytes: maxBytes, maxLines: maxLines)
        var stream = Data()

        for step in 0..<600 {
            let size = Int(rng.next(300)) + 1
            var chunk = Data()
            for _ in 0..<size {
                // Bias towards newlines in roughly one eighth of bytes.
                chunk.append(rng.next(8) == 0 ? 0x0A : UInt8(97 + rng.next(26)))
            }
            ring.append(chunk)
            stream.append(chunk)

            let snap = ring.snapshot()
            #expect(snap.data.count <= maxBytes, "byte bound violated at step \(step)")
            #expect(Self.newlineCount(snap.data) <= maxLines, "line bound violated at step \(step)")
            #expect(snap.data.count == ring.count)
            #expect(Self.newlineCount(snap.data) == ring.lineCount, "lineCount drifted at step \(step)")
            if snap.data.isEmpty {
                #expect(ring.lineCount == 0)
            } else {
                #expect(stream.count >= snap.data.count)
                let tail = stream.suffix(snap.data.count)
                #expect(Data(tail) == snap.data, "snapshot is not the exact stream suffix at step \(step)")
            }
            let expectedTruncated = stream.count > snap.data.count
            #expect(snap.truncated == expectedTruncated, "truncated flag wrong at step \(step)")
            #expect(ring.truncated == expectedTruncated)
        }
    }

    @Test func lineBoundEvictsWholeOldestLines() {
        var ring = TerminalRingBuffer(maxBytes: 1 << 20, maxLines: 3)
        ring.append(Data("aaa\nbbb\nccc\nddd\n".utf8))
        let snap = ring.snapshot()
        // Four lines in, three allowed: the oldest line must be gone completely.
        #expect(snap.data == Data("bbb\nccc\nddd\n".utf8))
        #expect(ring.lineCount == 3)
        #expect(snap.truncated)
    }

    @Test func partialLineAtHeadIsDroppedWithItsNewlineWhenTrimming() {
        var ring = TerminalRingBuffer(maxBytes: 1 << 20, maxLines: 2)
        // "partial" has no newline yet; once it gets one the content holds three newlines
        // and trimming must drop bytes up to and including the oldest one.
        ring.append(Data("partial".utf8))
        ring.append(Data("\nsecond\nthird\n".utf8))
        let snap = ring.snapshot()
        #expect(snap.data == Data("second\nthird\n".utf8))
        #expect(ring.lineCount == 2)
    }

    @Test func oversizeSingleAppendKeepsNewestTail() {
        // maxBytes clamps to a minimum of 256 by design, so build the exact boundary at 256.
        var ring = TerminalRingBuffer(maxBytes: 256, maxLines: 100)
        var input = Data()
        for i in 0..<300 { input.append(UInt8(65 + i % 26)) }
        ring.append(input)
        let snap = ring.snapshot()
        #expect(snap.data == input.suffix(256))
        #expect(snap.data.count == 256)
        #expect(snap.truncated)
    }

    @Test func oversizeAppendAlsoHonorsLineBound() {
        var ring = TerminalRingBuffer(maxBytes: 4096, maxLines: 2)
        var big = Data()
        for i in 0..<1000 {
            big.append(contentsOf: Data("line\(i)\n".utf8))
        }
        #expect(big.count > 4096, "test must exercise the oversize path")
        ring.append(big)
        let snap = ring.snapshot()
        #expect(Self.newlineCount(snap.data) <= 2)
        #expect(snap.data == Data("line998\nline999\n".utf8))
    }

    @Test func byteEvictionCanSplitMultibyteContentButStaysSuffix() {
        var ring = TerminalRingBuffer(maxBytes: 256, maxLines: 100)
        var first = Data()
        for i in 0..<256 { first.append(UInt8(65 + i % 26)) }
        ring.append(first)
        ring.append(Data("ij".utf8))
        let snap = ring.snapshot()
        var expected = first.dropFirst(2)
        expected.append(contentsOf: Data("ij".utf8))
        #expect(snap.data == expected)
        #expect(snap.data.count == 256)
        #expect(snap.truncated)
    }

    @Test func clearResetsEverything() {
        var ring = TerminalRingBuffer(maxBytes: 16, maxLines: 2)
        ring.append(Data("a\nb\nc\nd\n".utf8))
        #expect(ring.truncated)
        ring.clear()
        #expect(ring.isEmpty)
        #expect(!ring.truncated)
        #expect(ring.lineCount == 0)
        #expect(ring.snapshot().data.isEmpty)
        #expect(!ring.snapshot().truncated)
        // Ring must accept fresh content after clearing.
        ring.append(Data("new\n".utf8))
        #expect(ring.snapshot().data == Data("new\n".utf8))
    }

    @Test func exactCapacityAppendDoesNotTruncate() {
        var ring = TerminalRingBuffer(maxBytes: 256, maxLines: 100)
        var first = Data()
        for i in 0..<200 { first.append(UInt8(65 + i % 26)) }
        var second = Data()
        for i in 0..<56 { second.append(UInt8(97 + i % 26)) }
        ring.append(first)
        ring.append(second)
        let snap = ring.snapshot()
        #expect(snap.data == first + second)
        #expect(!snap.truncated)
        // One more byte must evict exactly one.
        ring.append(Data("z".utf8))
        var expected = (first + second).dropFirst(1)
        expected.append(contentsOf: Data("z".utf8))
        #expect(ring.snapshot().data == expected)
        #expect(ring.truncated)
    }

    @Test func manyWrapAroundsKeepSuffixAcrossGeometricGrowth() {
        // Start with a big cap so ensureCapacity grows geometrically across iterations.
        var rng = Lcg(state: 7)
        var ring = TerminalRingBuffer(maxBytes: 4096, maxLines: 1 << 20)
        var stream = Data()
        for step in 0..<200 {
            let size = Int(rng.next(200)) + 1
            var chunk = Data()
            for _ in 0..<size { chunk.append(UInt8(65 + rng.next(20))) }
            ring.append(chunk)
            stream.append(chunk)
            let snap = ring.snapshot()
            #expect(Data(stream.suffix(snap.data.count)) == snap.data, "suffix broken at step \(step)")
        }
        #expect(stream.count > 4096, "test must actually wrap the ring")
    }
}
