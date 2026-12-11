import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct LabelsTests {
    @Test func everyThreadStatusHasALabel() {
        let unknown = VeilLabels.string("thread.status.unknown")
        for status in VPThreadStatus.allCases where status != .unspecified {
            #expect(VeilLabels.status(status) != unknown, "\(status)")
            #expect(!VeilLabels.status(status).contains("."), "\(status) shows a raw key")
        }
    }

    @Test func everyErrorCodeIsLocalized() {
        let generic = VeilLabels.string("error.unknown")
        for code in ["thread.not_found", "provider.not_logged_in", "turn.interrupted_by_restart", "auth.not_authorized"] {
            #expect(VeilLabels.error(VPVeilError(code: code)) != generic, "\(code)")
        }
        #expect(VeilLabels.error(VPVeilError(code: "future.code")) == generic)
    }

    @Test func errorArgumentsFillTheirTemplateAndNeverLeakPlaceholders() {
        let named = VeilLabels.error(VPVeilError(code: "provider.model_unavailable", args: ["driver": "codex", "model": "gpt-6.2-astra"]))
        #expect(named.contains("gpt-6.2-astra"))
        let plain = VeilLabels.error(VPVeilError(code: "provider.model_unavailable", args: ["driver": "codex", "model": ""]))
        #expect(!plain.contains("%"))
        #expect(plain != VeilLabels.string("error.unknown"))
    }

    @Test func driversArePlainNames() {
        #expect(VeilLabels.driver("codex") == "Codex")
        #expect(VeilLabels.driver("someday") == "someday")
    }

    @Test func creditsDistinguishZeroUnlimitedAndAvailabilityOnly() {
        var credits = VPCreditBalance.with { $0.amount = "0" }
        #expect(VeilLabels.creditBalance(credits) == "0")
        credits.unlimited = true
        #expect(VeilLabels.creditBalance(credits) == VeilLabels.string("usage.credit.unlimited"))
        credits = .init()
        #expect(VeilLabels.creditBalance(credits) == VeilLabels.string("usage.credit.none"))
        credits.available = true
        #expect(VeilLabels.creditBalance(credits) == VeilLabels.string("usage.credit.available"))
    }

    @Test func quotaLabelsIncludeScopeAndCalendarPeriods() {
        var window = VPUsageWindow.with { $0.windowMinutes = 30; $0.scope = "Fast" }
        #expect(VeilLabels.usagePeriod(window).contains("30"))
        #expect(VeilLabels.usage(window).contains("Fast"))
        window.kind = .monthly
        #expect(VeilLabels.usagePeriod(window).contains(VeilLabels.string("usage.period.month")))
        window.kind = .spending
        #expect(VeilLabels.usagePeriod(window).contains(VeilLabels.string("usage.period.spending")))
        #expect(VeilLabels.usageReset(window) == nil)
    }

    @Test func versionManagerAndUpstreamRetryWithoutArgsFormatCleanly() {
        #expect(VeilLabels.installSource(.versionManager) == VeilLabels.string("install_source.version_manager"))
        let retry = VeilLabels.error(VPVeilError(code: "provider.upstream_retrying"))
        #expect(!retry.contains("(/)"))
        #expect(!retry.contains("%"))
    }

    @Test func durationFormatsSecondsSubSecondsAndMinutes() {
        let zero = VeilLabels.duration(milliseconds: 0)
        let subSecond = VeilLabels.duration(milliseconds: 200, minimumOneSecond: true)
        let fiveSec = VeilLabels.duration(milliseconds: 5_200)
        let overMinute = VeilLabels.duration(milliseconds: 75_000)
        #expect(!zero.isEmpty)
        #expect(subSecond != zero)
        #expect(fiveSec.contains("5"))
        #expect(overMinute.contains("1") && overMinute.contains("15"))
    }
}
