import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct ApprovalCardPresentationTests {
    @Test func kindIconsAndSurfaceAccessDeviceVsBrowserTitle() {
        let cmd = VPRuntimeRequest.with { $0.kind = .commandApproval }
        #expect(ApprovalCardPresentation.iconName(for: cmd) == "terminal")

        let file = VPRuntimeRequest.with { $0.kind = .fileChangeApproval }
        #expect(ApprovalCardPresentation.iconName(for: file) == "doc.badge.gearshape")

        let perm = VPRuntimeRequest.with { $0.kind = .permissionApproval }
        #expect(ApprovalCardPresentation.iconName(for: perm) == "lock.shield")

        let browserAccess = VPRuntimeRequest.with { $0.kind = .surfaceAccess; $0.reason = "browser" }
        #expect(ApprovalCardPresentation.iconName(for: browserAccess) == "globe")
        #expect(ApprovalCardPresentation.title(for: browserAccess) == VeilLabels.string("request.kind.surface_access"))

        let deviceAccess = VPRuntimeRequest.with { $0.kind = .surfaceAccess; $0.reason = "device" }
        #expect(ApprovalCardPresentation.iconName(for: deviceAccess) == "iphone")
        #expect(ApprovalCardPresentation.title(for: deviceAccess) == VeilLabels.string("request.kind.surface_access.device"))

        let site = VPRuntimeRequest.with { $0.kind = .browserSite }
        #expect(ApprovalCardPresentation.iconName(for: site) == "globe")

        let browserPerm = VPRuntimeRequest.with { $0.kind = .browserPermission }
        #expect(ApprovalCardPresentation.iconName(for: browserPerm) == "checkmark.shield")

        let mcp = VPRuntimeRequest.with { $0.kind = .mcpElicitation }
        #expect(ApprovalCardPresentation.iconName(for: mcp) == "wrench.and.screwdriver")

        let gate = VPRuntimeRequest.with { $0.kind = .gate }
        #expect(ApprovalCardPresentation.iconName(for: gate) == "flag.checkered")

        let sw = VPRuntimeRequest.with { $0.kind = .switchSuggestion }
        #expect(ApprovalCardPresentation.iconName(for: sw) == "arrow.triangle.2.circlepath")
    }

    @Test func fallbackAndNativeOptionsPreserved() {
        let empty = VPRuntimeRequest.with { $0.kind = .commandApproval }
        let fallback = ApprovalCardPresentation.options(for: empty)
        #expect(fallback.map(\.kind) == [.accept, .decline])

        let native = VPRuntimeRequest.with {
            $0.kind = .commandApproval
            $0.options = [
                .with { $0.id = "once"; $0.kind = .accept },
                .with { $0.id = "session"; $0.kind = .acceptForSession },
                .with { $0.id = "stop"; $0.kind = .cancel }
            ]
        }
        let resolved = ApprovalCardPresentation.options(for: native)
        #expect(resolved.map(\.id) == ["once", "session", "stop"])
        #expect(resolved.map(\.kind) == [.accept, .acceptForSession, .cancel])
    }

    @Test func numericShortcutsDisabledForHighRiskCompactOrMenuBar() {
        let low = VPRuntimeRequest.with { $0.kind = .commandApproval; $0.risk = .low }
        let medium = VPRuntimeRequest.with { $0.kind = .commandApproval; $0.risk = .medium }
        let high = VPRuntimeRequest.with { $0.kind = .commandApproval; $0.risk = .high }

        #expect(ApprovalCardPresentation.numericShortcutsEnabled(for: low, compact: false, menuBar: false))
        #expect(ApprovalCardPresentation.numericShortcutsEnabled(for: medium, compact: false, menuBar: false))
        #expect(!ApprovalCardPresentation.numericShortcutsEnabled(for: high, compact: false, menuBar: false))
        #expect(!ApprovalCardPresentation.numericShortcutsEnabled(for: low, compact: true, menuBar: false))
        #expect(!ApprovalCardPresentation.numericShortcutsEnabled(for: low, compact: false, menuBar: true))
    }

    @Test func declineDecisionMapsNativeOptionIDAndPreservesFeedback() {
        let withDecline = VPRuntimeRequest.with {
            $0.kind = .surfaceAccess
            $0.options = [
                .with { $0.id = "allow"; $0.kind = .accept },
                .with { $0.id = "deny"; $0.kind = .decline }
            ]
        }
        let d1 = ApprovalCardPresentation.declineDecision(for: withDecline, feedback: "Not now")
        #expect(d1.kind == .decline)
        #expect(d1.optionID == "deny")
        #expect(d1.feedback == "Not now")

        let cancelOnly = VPRuntimeRequest.with {
            $0.kind = .commandApproval
            $0.options = [
                .with { $0.id = "accept"; $0.kind = .accept },
                .with { $0.id = "abort"; $0.kind = .cancel }
            ]
        }
        let d2 = ApprovalCardPresentation.declineDecision(for: cancelOnly, feedback: "Use ls instead")
        #expect(d2.kind == .cancel)
        #expect(d2.optionID == "abort")
        #expect(d2.feedback == "Use ls instead")

        let acceptOption = VPDecisionOption.with { $0.id = "accept"; $0.kind = .accept }
        let d3 = ApprovalCardPresentation.decision(for: acceptOption, feedback: "Ignored feedback")
        #expect(d3.kind == .accept)
        #expect(d3.optionID == "accept")
        #expect(d3.feedback.isEmpty)
    }

    @Test func declineForSessionLabelsAndFeedbackAndPreference() {
        let declineOpt = VPDecisionOption.with { $0.id = "reject"; $0.kind = .decline }
        let declineSessionOpt = VPDecisionOption.with { $0.id = "always-reject"; $0.kind = .declineForSession }
        #expect(VeilLabels.decision(declineOpt) != VeilLabels.decision(declineSessionOpt))

        let dSession = ApprovalCardPresentation.decision(for: declineSessionOpt, feedback: "Never run this")
        #expect(dSession.kind == .declineForSession)
        #expect(dSession.optionID == "always-reject")
        #expect(dSession.feedback == "Never run this")

        let both = VPRuntimeRequest.with {
            $0.kind = .commandApproval
            $0.options = [
                .with { $0.id = "accept"; $0.kind = .accept },
                declineSessionOpt,
                declineOpt,
            ]
        }
        let preferred = ApprovalCardPresentation.declineDecision(for: both, feedback: "Once only")
        #expect(preferred.kind == .decline)
        #expect(preferred.optionID == "reject")
        #expect(preferred.feedback == "Once only")

        let sessionOnly = VPRuntimeRequest.with {
            $0.kind = .commandApproval
            $0.options = [
                .with { $0.id = "accept"; $0.kind = .accept },
                declineSessionOpt,
            ]
        }
        let fallback = ApprovalCardPresentation.declineDecision(for: sessionOnly, feedback: "Stop asking")
        #expect(fallback.kind == .declineForSession)
        #expect(fallback.optionID == "always-reject")
        #expect(fallback.feedback == "Stop asking")
    }
}
