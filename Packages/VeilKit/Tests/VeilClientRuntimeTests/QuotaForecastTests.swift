import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct QuotaForecastTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func window(_ used: Double, reset: Double = 7200, scope: String = "main") -> VPUsageWindow {
        .with {
            $0.scope = scope
            $0.windowMinutes = 300
            $0.preciseUsedPercent = used
            $0.resetsAtMs = Int64(now.addingTimeInterval(reset).timeIntervalSince1970 * 1000)
        }
    }
    private func account(_ windows: [VPUsageWindow], name: String = "a") -> VPAccountInfo {
        .with { $0.accountName = name; $0.usage = windows }
    }

    @Test func earlyLinearEstimateNeverWarnsAndObservedRateUsesTheRightPool() throws {
        var samples = QuotaSamples()
        let a = account([window(68.5), window(10, scope: "two")])
        let b = account([window(71.5), window(10, scope: "two")])
        let c = account([window(10, scope: "two"), window(74.5)])
        samples.observe(a, replacing: nil, at: now - 900)
        let estimate = try #require(samples.forecasts(for: a, now: now - 900).first)
        #expect(estimate.basis == .cycleEstimate && !estimate.isAtRisk)
        #expect(estimate.exhaustsAt != nil)
        samples.observe(b, replacing: a, at: now - 450)
        samples.observe(c, replacing: b, at: now)
        let values = samples.forecasts(for: c, now: now)
        #expect(values.first?.ratePerHour == 0)
        let measured = try #require(values.last)
        #expect(measured.elapsedPercent == 60)
        #expect(measured.ratePerHour == 24)
        #expect(measured.isAtRisk)
        #expect(measured.exhaustsAt == now + 3825)
        #expect(samples.forecasts(for: c, now: now + 901).isEmpty)
    }

    @Test func invalidOrAmbiguousReadingsDoNotProduceWarnings() {
        var samples = QuotaSamples()
        var unknown = window(20)
        unknown.windowMinutes = 0
        let invalid = account([unknown, window(.nan), window(101), window(80, reset: -1), window(60, reset: 99999)])
        samples.observe(invalid, replacing: nil, at: now)
        #expect(samples.forecasts(for: invalid, now: now).isEmpty)
        let start = account([window(0, reset: 17999)])
        samples.observe(start, replacing: nil, at: now)
        #expect(samples.forecasts(for: start, now: now).first?.basis == .sampling)
    }

    @Test func resetsAccountChangesAndReplenishmentsDoNotBlendSamples() {
        let first = account([window(55)])
        let second = account([window(60)])
        for last in [account([window(80, reset: 8500)]), account([window(80)], name: "b"),
                     account([window(12)]), account([window(70), window(80)])] {
            var samples = QuotaSamples()
            samples.observe(first, replacing: nil, at: now - 1200)
            samples.observe(second, replacing: first, at: now - 600)
            samples.observe(last, replacing: second, at: now)
            #expect(samples.forecasts(for: last, now: now).allSatisfy { $0.basis != .observed && !$0.isAtRisk })
        }
    }
}
