import Foundation
import Testing
@testable import VeilUI

/// Opt-in baseline benchmarks for VeilUI Markdown parsing & incremental streaming (`VEIL_PERF_BASELINE=1`).
@Suite struct UIPerformanceBaselineTests {
    private static let enabled = ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"

    private static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    @Test(.enabled(if: enabled))
    @MainActor
    func markdownIncrementalStreaming() {
        var document = ""
        for section in 1...40 {
            document += """
            ## Section \(section): Architecture & Invariants

            The host engine processes `CommandEnvelope` deterministically in `Decider.decide` without performing any I/O. See [Decider.swift](file:///Packages/VeilHostKit/Sources/VeilEngine/Decider.swift) for details.

            - Item A with **bold** and *italic* text and `inline_code_\(section)`
            - Item B checking [x] completion state

            ```swift
            struct Snapshot\(section): Sendable {
                let seq: UInt64
                func apply(_ delta: Int) -> Int { seq == 0 ? delta : Int(seq) + delta }
            }
            ```

            | Metric | Baseline | Target |
            | --- | --- | --- |
            | Cold Load | 120ms | 5ms |
            | Stream Delta | 8ms | 0.2ms |


            """
        }

        // 1. Fresh full-document parse baseline (cold cache).
        var fullDurations: [Double] = []
        for _ in 0..<20 {
            let start = ContinuousClock.now
            let blocks = MarkdownParser.blocks(document)
            fullDurations.append(Self.millis(start.duration(to: .now)))
            #expect(!blocks.isEmpty)
        }
        fullDurations.sort()

        // 2. 50-step incremental streaming simulation through MarkdownRenderingCache.
        let utf8 = Array(document.utf8)
        let steps = 50
        let cache = MarkdownRenderingCache()
        var stepDurations: [Double] = []
        let streamStart = ContinuousClock.now
        for step in 1...steps {
            let cutoff = (utf8.count * step) / steps
            let prefix = String(decoding: utf8[..<cutoff], as: UTF8.self)
            let t0 = ContinuousClock.now
            let blocks = cache.blocks(for: prefix)
            stepDurations.append(Self.millis(t0.duration(to: .now)))
            #expect(!blocks.isEmpty)
        }
        let totalStreamMs = Self.millis(streamStart.duration(to: .now))
        stepDurations.sort()

        print(String(
            format: "BASELINE MarkdownParser full(%d bytes): p50=%.3fms p95=%.3fms",
            utf8.count, Self.percentile(fullDurations, 0.50), Self.percentile(fullDurations, 0.95)
        ))
        print(String(
            format: "BASELINE MarkdownRenderingCache 50-step stream(%d bytes): total=%.3fms step_p50=%.3fms step_p95=%.3fms",
            utf8.count, totalStreamMs, Self.percentile(stepDurations, 0.50), Self.percentile(stepDurations, 0.95)
        ))
    }
}
