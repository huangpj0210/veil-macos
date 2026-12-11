import AppKit
import Foundation

/// Automated window-resize benchmark driven by `-VeilResizeBenchmark <seconds>`.
/// Measures synchronous `NSWindow.setFrame(..., display: true)` cost and timer tick cadence
/// without requiring Accessibility permissions.
@MainActor
enum ResizeBenchmark {
    private static var started = false

    static func startIfRequested() {
        guard !started else { return }
        let seconds = UserDefaults.standard.double(forKey: "VeilResizeBenchmark")
        guard seconds > 0 else { return }
        started = true
        let outputPath = UserDefaults.standard.string(forKey: "VeilResizeBenchmarkOut")
        let shouldQuit = UserDefaults.standard.bool(forKey: "VeilResizeBenchmarkQuit")

        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            run(seconds: seconds, outputPath: outputPath, shouldQuit: shouldQuit)
        }
    }

    private static func targetWindow() -> NSWindow? {
        NSApp.windows
            .filter { $0.isVisible && !($0 is NSPanel) }
            .max { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }
    }

    private static func run(seconds: Double, outputPath: String?, shouldQuit: Bool) {
        guard let window = targetWindow() else {
            let line = "resize-benchmark error=no_window\n"
            fputs(line, stdout)
            fflush(stdout)
            if let outputPath { try? line.write(toFile: outputPath, atomically: true, encoding: .utf8) }
            if shouldQuit { NSApp.terminate(nil) }
            return
        }

        let minWidth: CGFloat = 760
        let maxWidth: CGFloat = 1160
        let step: CGFloat = 8
        let fixedHeight: CGFloat = 900

        var width = minWidth
        var direction: CGFloat = step
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: width, height: fixedHeight)), display: true)

        var stepDurationsMs: [Double] = []
        var tickIntervalsMs: [Double] = []
        stepDurationsMs.reserveCapacity(1024)
        tickIntervalsMs.reserveCapacity(1024)

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(seconds)
        var lastTick: ContinuousClock.Instant?

        let timer = Timer(timeInterval: 0.008, repeats: true) { timer in
            let shouldStop = MainActor.assumeIsolated { () -> Bool in
                let now = clock.now
                if let prev = lastTick {
                    let dt = now - prev
                    tickIntervalsMs.append(Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15)
                }
                lastTick = now

                if now >= deadline {
                    finish(stepDurationsMs: stepDurationsMs, tickIntervalsMs: tickIntervalsMs, outputPath: outputPath, shouldQuit: shouldQuit)
                    return true
                }

                width += direction
                if width >= maxWidth {
                    width = maxWidth
                    direction = -step
                } else if width <= minWidth {
                    width = minWidth
                    direction = step
                }

                let origin = window.frame.origin
                let t0 = clock.now
                window.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: fixedHeight)), display: true)
                let elapsed = clock.now - t0
                stepDurationsMs.append(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
                return false
            }
            if shouldStop {
                timer.invalidate()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func finish(stepDurationsMs: [Double], tickIntervalsMs: [Double], outputPath: String?, shouldQuit: Bool) {
        let sortedSteps = stepDurationsMs.sorted()
        let sortedTicks = tickIntervalsMs.sorted()

        func mean(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            return values.reduce(0, +) / Double(values.count)
        }
        func percentile(_ sorted: [Double], _ p: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
            return sorted[idx]
        }

        let line = String(
            format: "resize-benchmark steps=%d mean=%.2fms p50=%.2fms p95=%.2fms max=%.2fms tickMean=%.2fms tickP95=%.2fms\n",
            sortedSteps.count,
            mean(sortedSteps),
            percentile(sortedSteps, 0.50),
            percentile(sortedSteps, 0.95),
            sortedSteps.last ?? 0,
            mean(sortedTicks),
            percentile(sortedTicks, 0.95)
        )
        fputs(line, stdout)
        fflush(stdout)
        if let outputPath {
            try? line.write(toFile: outputPath, atomically: true, encoding: .utf8)
        }
        if shouldQuit {
            NSApp.terminate(nil)
        }
    }
}
