import Foundation
import Testing
@testable import VeilClientRuntime

/// Opt-in baseline benchmark for TerminalEmulator high-throughput chunked ANSI feed (`VEIL_PERF_BASELINE=1`).
@Suite struct TerminalPerformanceBaselineTests {
    private static let enabled = ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"

    private static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    @Test(.enabled(if: enabled))
    func terminalHighThroughputFeed() {
        let pattern = Data("\u{1B}[32m[INFO]\u{1B}[0m step=build duration=12ms module=VeilClientRuntime status=ok detail=line_wrapping_and_colors_0123456789ABCDEF\r\n".utf8)
        let targetBytes = 1024 * 1024
        var payload = Data()
        payload.reserveCapacity(targetBytes + pattern.count)
        while payload.count < targetBytes {
            payload.append(pattern)
        }
        let chunkSize = 4096
        var chunks: [Data] = []
        var offset = 0
        while offset < payload.count {
            let end = min(payload.count, offset + chunkSize)
            chunks.append(payload[offset..<end])
            offset = end
        }

        // Warm-up
        let warmup = TerminalEmulator(rows: 40, cols: 120, maxScrollback: 10_000)
        for chunk in chunks { warmup.feed(chunk) }

        var durations: [Double] = []
        for _ in 0..<5 {
            let emu = TerminalEmulator(rows: 40, cols: 120, maxScrollback: 10_000)
            let start = ContinuousClock.now
            for chunk in chunks {
                emu.feed(chunk)
            }
            durations.append(Self.millis(start.duration(to: .now)))
            #expect(emu.activeGrid.totalLines > 40)
        }
        durations.sort()
        let p50 = durations[durations.count / 2]
        let p95 = durations[durations.count - 1]
        let mbPerSec = (Double(payload.count) / (1024.0 * 1024.0)) / max(p50 / 1000.0, 0.00001)
        print(String(
            format: "BASELINE TerminalEmulator 1MB(4KB chunks): p50=%.3fms p95=%.3fms (%.1f MB/s)",
            p50, p95, mbPerSec
        ))
    }
}
