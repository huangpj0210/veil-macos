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

    @Test func nativeScopesRemainDistinctAndSubmitTheExactChoiceInOrder() {
        let scopes = [
            ("allow_session", "Allow this tool for this session"),
            ("allow_always", "Always allow this tool"),
            ("allow_server_session", "Allow all tools on this server for this session"),
            ("allow_server_always", "Always allow all tools on this server"),
            ("switch_bypass", "Yes, switch to bypass mode"),
        ]
        let request = VPRuntimeRequest.with {
            $0.kind = .permissionApproval
            $0.options = [.with { $0.id = "allow_once"; $0.kind = .accept }]
                + scopes.map { id, label in
                    .with { $0.id = id; $0.kind = .acceptForSession; $0.label = label }
                }
                + [.with { $0.id = "reject_once"; $0.kind = .decline }]
        }
        let choices = ApprovalCardPresentation.choices(for: request)
        #expect(choices.dropFirst().dropLast().map(\.label) == scopes.map { $0.1 })
        #expect(choices.map { ApprovalCardPresentation.decision(for: $0.option, feedback: "").optionID }
                == request.options.map(\.id))
        #expect(choices.map(\.option) == ApprovalCardPresentation.options(for: request))
    }

    @Test func repeatedOrMissingNativeTitlesUseDistinctIDsWithoutDroppingWarnings() {
        let request = VPRuntimeRequest.with {
            $0.kind = .commandApproval
            $0.options = [
                .with { $0.id = "once"; $0.kind = .accept; $0.label = "Allow — \u{202E}outside workspace" },
                .with { $0.id = "a"; $0.kind = .acceptForSession; $0.label = "Always" },
                .with { $0.id = "b"; $0.kind = .acceptForSession; $0.label = " Always\n" },
                .with { $0.id = "c"; $0.kind = .acceptForSession; $0.label = "  " },
                .with { $0.id = "d"; $0.kind = .acceptForSession },
                .with { $0.id = "deny"; $0.kind = .decline },
            ]
        }
        let labels = ApprovalCardPresentation.choices(for: request).map(\.label)
        #expect(Set(labels).count == request.options.count)
        #expect(labels.first == "Allow — <RLO>outside workspace")
        #expect(labels.last == VeilLabels.string("decision.decline"))
        #expect(labels[1].contains("Always") && labels[1].hasSuffix("a"))
        #expect(labels[3].hasSuffix("c"))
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

    @Test func reviewableCommandIsFaithfulAtTheDecisionBoundary() {
        // A multiline command must never be joined with " ; " in the approval
        // card: after joining, a `#` comment on the first line would appear to
        // comment out the following lines, and copying the compressed form into
        // a shell behaves differently from the real execution.
        let crafted = "ls # just listing files\nrm -rf ~/important"
        let rendered = ApprovalCardPresentation.reviewableCommand(crafted)
        #expect(rendered == crafted)
        #expect(rendered.contains("\n"))
        #expect(!rendered.contains(" ; "))

        // Workspace paths are not stripped: what the user reads is what runs.
        let rooted = "cd /workspace/root && cat /workspace/root/secret"
        #expect(ApprovalCardPresentation.reviewableCommand(rooted) == rooted)

        // Shell wrappers are not unwrapped either.
        let wrapped = #"bash -c 'echo inner'"#
        #expect(ApprovalCardPresentation.reviewableCommand(wrapped) == wrapped)

        // Leading/trailing whitespace is trimmed; hidden controls visualize.
        #expect(ApprovalCardPresentation.reviewableCommand("  ls  ") == "ls")
        let hidden = "git push\u{200B} --force"
        #expect(ApprovalCardPresentation.reviewableCommand(hidden) != hidden)
        #expect(ApprovalCardPresentation.reviewableCommand(hidden).contains("--force"))
    }
}

extension ApprovalCardPresentationTests {
    @Test func readScopeRequiresStructuredPermissionMetadata() {
        var request = VPRuntimeRequest.with { $0.kind = .permissionApproval; $0.reason = "MCP Tool veil_thread_read" }
        #expect(ApprovalCardPresentation.threadReadScope(request) == nil)
        request.threadReadScope.incomplete = true
        #expect(ApprovalCardPresentation.threadReadScope(request)?.incomplete == true)
        request.threadReadScope.incomplete = false
        request.threadReadScope.targetThreadID = "target"
        #expect(ApprovalCardPresentation.threadReadScope(request)?.targetThreadID == "target")
        request.kind = .commandApproval
        #expect(ApprovalCardPresentation.threadReadScope(request) == nil)
        let long = String(repeating: "x", count: 161)
        #expect(!ApprovalCardPresentation.compactChoiceEnabled(.with { $0.kind = .accept }, command: long, expanded: false))
        #expect(ApprovalCardPresentation.compactChoiceEnabled(.with { $0.kind = .decline }, command: long, expanded: false))
        #expect(ApprovalCardPresentation.needsCommandDisclosure("a\nb"))
    }

    @MainActor @Test func tableThresholdAndLongReopen() async {
        for width in [0.0, 299, 300, 301] {
            #expect(!TableBlockView.overflows(content: width, viewport: 300))
        }
        #expect(!TableBlockView.overflows(content: 700, viewport: 0))
        #expect(TableBlockView.overflows(content: 301.5, viewport: 300))
        let text = "### Title\n\n" + String(repeating: "**hello** ", count: 400)
        let blocks = await MarkdownRenderWorker.renderBlocks(text)
        #expect(MarkdownRenderingCache.shared.cachedBlocks(text) == blocks)
        let inline = await MarkdownRenderWorker.renderInline(text, size: 13, links: true)
        #expect(!String(inline.characters).contains("**hello**"))
        #expect(MarkdownRenderingCache.shared.inline(text, size: 13, enableFileLinks: true) == inline)
    }
}
