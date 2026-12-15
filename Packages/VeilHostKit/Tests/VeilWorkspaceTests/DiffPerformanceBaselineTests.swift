import Foundation
import Testing
@testable import VeilWorkspace

/// Opt-in baseline benchmark for DiffParser (`VEIL_PERF_BASELINE=1`).
@Suite struct DiffPerformanceBaselineTests {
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
    func diffParserLargePatch() {
        var patch = ""
        for idx in 0..<50 {
            if idx % 10 == 0 {
                patch += """
                diff --git "a/dir\\303\\251/old_\(idx).swift" "b/dir\\303\\251/new_\(idx).swift"
                similarity index 94%
                rename from "dir\\303\\251/old_\(idx).swift"
                rename to "dir\\303\\251/new_\(idx).swift"
                --- "a/dir\\303\\251/old_\(idx).swift"
                +++ "b/dir\\303\\251/new_\(idx).swift"
                @@ -1,22 +1,24 @@ struct Example\(idx)

                """
            } else {
                patch += """
                diff --git a/Packages/Module/File\(idx).swift b/Packages/Module/File\(idx).swift
                index 1111111..2222222 100644
                --- a/Packages/Module/File\(idx).swift
                +++ b/Packages/Module/File\(idx).swift
                @@ -10,22 +10,24 @@ func compute\(idx)()

                """
            }
            for line in 0..<22 {
                patch += " let context\(line) = \(line)\n"
            }
            patch += "-let oldValue = \(idx)\n+let newValue = \(idx * 2)\n+let extraLine = \"\(String(repeating: "x", count: 160))\"\n"
        }

        // Warm-up
        let warmup = DiffParser.chunks(patch, lineLength: 2000)
        #expect(warmup.count == 50)

        var durations: [Double] = []
        for _ in 0..<20 {
            let start = ContinuousClock.now
            let chunks = DiffParser.chunks(patch, lineLength: 2000)
            durations.append(Self.millis(start.duration(to: .now)))
            #expect(chunks.count == 50)
        }
        durations.sort()
        let lines = patch.utf8.filter { $0 == 0x0A }.count
        print(String(
            format: "BASELINE DiffParser (50 files, %d lines, %d bytes): p50=%.3fms p95=%.3fms",
            lines, patch.utf8.count, Self.percentile(durations, 0.50), Self.percentile(durations, 0.95)
        ))
    }
}
