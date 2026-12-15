import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilUI

@Suite struct LabelsTests {
    @Test func installationAndUpdateUseDistinctLabels() {
        let installing = VeilLabels.installingAgent(isInstall: true)
        let updating = VeilLabels.installingAgent(isInstall: false)
        let installer = VeilLabels.reportedVersion(isInstall: true)
        let updater = VeilLabels.reportedVersion(isInstall: false)
        #expect(installing == VeilLabels.string("install.installing"))
        #expect(updating == VeilLabels.string("update.installing"))
        #expect(installer == VeilLabels.string("install.reported"))
        #expect(updater == VeilLabels.string("update.reported"))
        #expect(installing != updating && installer != updater)
        for label in [installing, updating, installer, updater] {
            #expect(!label.isEmpty && !label.hasPrefix("install.") && !label.hasPrefix("update."))
        }
    }

    @Test func receiptKindsAreLabelsInsteadOfPrompts() {
        for kind in VPRequestKind.allCases {
            let label = VeilLabels.receiptKind(kind)
            #expect(!label.isEmpty && !label.contains(".kind."))
            #expect(!label.contains("?") && !label.contains("？"))
        }
    }

    @Test func handoffSummaryNamesOnlyTheResultsActuallyCarried() {
        let errors = VeilLabels.string("switch.part.errors \(1)")
        let commands = VeilLabels.string("switch.part.commands \(2)")
        #expect(!errors.contains("switch.part.") && !errors.contains("%"))
        let failure = AgentSwitchRowView.handoffSummary(["mode": "full", "commands": "0", "errors": "1"])
        #expect(failure == VeilLabels.string("switch.carried \(errors)"))
        let mixed = AgentSwitchRowView.handoffSummary(["mode": "resumed", "commands": "2", "errors": "1"])
        #expect(mixed == VeilLabels.string("switch.resumed \(VeilLabels.list([commands, errors]))"))
        let ordinary = AgentSwitchRowView.handoffSummary(["mode": "full", "commands": "2", "errors": "0"])
        #expect(ordinary == VeilLabels.string("switch.carried \(commands)"))
    }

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

    /// The host attaches what a CLI said before it died; the label shows it on
    /// one line and falls back to the plain text when there is nothing.
    @Test func exitAndProtocolErrorsShowTheAgentsOwnWords() {
        let plainExit = VeilLabels.error(VPVeilError(code: "provider.process_exited", args: ["driver": "kimi", "status": "1"]))
        #expect(plainExit == VeilLabels.string("error.provider.process_exited"))

        let exit = VeilLabels.error(VPVeilError(code: "provider.process_exited",
                                                args: ["driver": "kimi", "status": "1", "detail": "Error: config is not valid TOML\n  at line 3"]))
        #expect(exit.contains("Error: config is not valid TOML at line 3"))
        #expect(!exit.contains("%") && !exit.contains("\n"))
        #expect(exit != plainExit)

        let handshake = VeilLabels.error(VPVeilError(code: "provider.protocol_error",
                                                     args: ["driver": "grok", "step": "initialize", "detail": "unknown subcommand 'acp'"]))
        #expect(handshake.contains("unknown subcommand 'acp'"))
        #expect(VeilLabels.error(VPVeilError(code: "provider.protocol_error", args: ["detail": "   "]))
            == VeilLabels.string("error.provider.protocol_error"))

        let long = VeilLabels.error(VPVeilError(code: "provider.process_exited", args: ["detail": String(repeating: "x", count: 900)]))
        #expect(long.count < 400)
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

    @Test func selectionModelUsesDisplayNameAndEffortInsteadOfRawVariantID() {
        let tier = VPServiceTier.with {
            $0.id = "priority"
            $0.displayName = "Fast"
        }
        let model = VPModelInfo.with {
            $0.id = "swe-2-1-medium"
            $0.displayName = "SWE-2.1"
            $0.efforts = ["low", "medium", "high", "xhigh", "max"]
            $0.defaultEffort = "medium"
            $0.serviceTiers = [tier]
        }
        let provider = VPProviderInstance.with {
            $0.id = "pin_devin"
            $0.driver = "devin"
            $0.models = [model]
        }
        let selection = VPModelSelection.with {
            $0.instanceID = "pin_devin"
            $0.model = "swe-2-1-medium"
            $0.options = [VPSelectionOption.effort: "max"]
        }
        let formatted = VeilLabels.selectionModel(selection, in: provider)
        #expect(formatted == "SWE-2.1 \(VeilLabels.effort("max"))")
        #expect(!formatted.contains("medium"))

        let withTier = VPModelSelection.with {
            $0.instanceID = "pin_devin"
            $0.model = "swe-2-1-medium"
            $0.options = [VPSelectionOption.effort: "max", VPSelectionOption.serviceTier: "priority"]
        }
        #expect(VeilLabels.selectionModel(withTier, in: provider) == "SWE-2.1 \(VeilLabels.effort("max")) \(VeilLabels.serviceTier(tier))")

        // Missing provider falls back to raw model + effort.
        #expect(VeilLabels.selectionModel(selection, in: nil) == "swe-2-1-medium \(VeilLabels.effort("max"))")

        // Empty model falls back to driver label when fallbackDriver is provided.
        let empty = VPModelSelection.with { $0.instanceID = "pin_devin" }
        #expect(VeilLabels.selectionModel(empty, in: nil, fallbackDriver: "devin") == VeilLabels.driver("devin"))
    }

    @Test func turnFailedIncludesDetailAndTranslatesKnownReasons() {
        let withReason = VeilLabels.error(VPVeilError(
            code: VPErrorCode.providerTurnFailed,
            args: ["driver": "opencode", "reason": "Cannot connect to API: ECONNRESET"]
        ))
        #expect(withReason.contains("Cannot connect to API: ECONNRESET"))

        let prefersMessage = VeilLabels.error(VPVeilError(
            code: VPErrorCode.providerTurnFailed,
            args: ["driver": "codex", "reason": "httpConnectionFailed", "message": "TLS handshake failed"]
        ))
        #expect(prefersMessage.contains("TLS handshake failed"))
        #expect(!prefersMessage.contains("httpConnectionFailed"))

        let base = VeilLabels.string("error.provider.turn_failed")
        for noise in ["error", "unknown", "unknown_error", "opencode_error"] {
            #expect(VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": noise])) == base)
        }

        let refusal = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "refusal"]))
        #expect(refusal == VeilLabels.string("error.provider.turn_failed.refusal"))
        let maxTokens = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "max_tokens"]))
        #expect(maxTokens == VeilLabels.string("error.provider.turn_failed.max_tokens"))
        let compact = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "compact_failed"]))
        #expect(compact == VeilLabels.string("error.provider.turn_failed.compact_failed"))
        let conn = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": "httpConnectionFailed"]))
        #expect(conn == VeilLabels.string("error.provider.turn_failed.connection_failed"))

        let longMsg = String(repeating: "a", count: 350)
        let clamped = VeilLabels.error(VPVeilError(code: VPErrorCode.providerTurnFailed, args: ["reason": longMsg]))
        #expect(clamped.contains("…"))
        #expect(!clamped.contains(longMsg))
    }

    @Test func upstreamRetryingFormatsWithOrWithoutMax() {
        let zeroMax = VeilLabels.error(VPVeilError(
            code: "provider.upstream_retrying",
            args: ["attempt": "2", "max": "0", "detail": "ECONNRESET"]
        ))
        #expect(!zeroMax.contains("/0"))
        #expect(zeroMax.contains("2"))
        #expect(zeroMax.contains("ECONNRESET"))

        let noMax = VeilLabels.error(VPVeilError(
            code: "provider.upstream_retrying",
            args: ["attempt": "2", "detail": "ECONNRESET"]
        ))
        #expect(noMax.contains("2"))
        #expect(!noMax.contains("/"))

        let bounded = VeilLabels.error(VPVeilError(
            code: "provider.upstream_retrying",
            args: ["attempt": "2", "max": "3", "detail": "timeout"]
        ))
        #expect(bounded.contains("(2/3)"))
    }
}
