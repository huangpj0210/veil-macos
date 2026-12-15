import SwiftUI
import VeilClientRuntime
import VeilProtocol

/// Dedicated request card for `.browserHandoff` (BRW-12):
/// separates browser takeover from generic command/file approvals,
/// localizes handoff reasons, displays live control state instead of risk,
/// and prevents premature hand-back before the user visits the browser.
public struct BrowserHandoffCardView: View {
    public let request: VPRuntimeRequest
    public let compact: Bool
    public let queueIndex: Int?
    public let queueCount: Int
    public let onQueueMove: ((Int) -> Void)?
    public let onOpenThread: (() -> Void)?
    public let respond: (VPDecision) async -> Bool

    @Environment(\.veilOpenBrowser) private var openBrowser
    @Environment(\.veilBrowserVisible) private var isBrowserVisible

    @State private var writingSkipNote = false
    @State private var skipNote = ""
    private let draft: RequestDraftState

    public init(
        request: VPRuntimeRequest,
        draft: RequestDraftState = RequestDraftState(),
        compact: Bool = false,
        queueIndex: Int? = nil,
        queueCount: Int = 1,
        onQueueMove: ((Int) -> Void)? = nil,
        onOpenThread: (() -> Void)? = nil,
        respond: @escaping (VPDecision) async -> Bool
    ) {
        self.request = request
        self.draft = draft
        self.compact = compact
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.onQueueMove = onQueueMove
        self.onOpenThread = onOpenThread
        self.respond = respond
    }

    private var reasonLabel: String {
        VeilLabels.browserHandoffReason(request.paths.first ?? "other")
    }

    private var showOpenBrowserPrimary: Bool {
        !compact && openBrowser != nil && !isBrowserVisible
    }

    public var body: some View {
        if compact {
            compactCard
        } else {
            fullCard
        }
    }

    // MARK: - Board Compact Card

    private var compactCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(VeilTheme.warning)
                Text(verbatim: VeilLabels.requestKind(request.kind))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(verbatim: reasonLabel)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .foregroundStyle(VeilTheme.warning)
                    .background(VeilTheme.warning.opacity(0.14), in: Capsule())
            }
            if !request.reason.isEmpty {
                Text(verbatim: request.reason)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
            }
            if draft.isSubmitting { ProgressView().controlSize(.small) }
            if draft.deliveryError {
                Text("request.delivery_error.message", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
            }
            HStack(spacing: 8) {
                if let onOpenThread {
                    Button(action: onOpenThread) {
                        Text("request.handoff.action.open_thread", bundle: .module)
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                }
                Button { submitSkip(feedback: "") } label: {
                    Text("request.handoff.action.skip", bundle: .module)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(draft.isSubmitting)
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.warning.opacity(0.45)))
    }

    // MARK: - Full Interactive Handoff Card

    private var fullCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar
            if draft.isSubmitting { ProgressView().controlSize(.small) }
            if draft.deliveryError {
                Text("request.delivery_error.message", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
            }
            if !request.reason.isEmpty {
                Text(verbatim: request.reason)
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            guidanceStrip
            if writingSkipNote {
                skipNoteBar
            }
            actionsBar
        }
        .padding(14)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
                .strokeBorder(isBrowserVisible ? VeilTheme.accent.opacity(0.45) : VeilTheme.border)
        )
    }

    private var headerBar: some View {
        HStack(spacing: 7) {
            RequestIconBadge(
                systemName: "hand.raised.fill",
                tint: isBrowserVisible ? VeilTheme.accent : VeilTheme.warning
            )
            Text(verbatim: VeilLabels.requestKind(request.kind))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
            Text(verbatim: reasonLabel)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .foregroundStyle(VeilTheme.secondaryText)
                .background(VeilTheme.rowSelected, in: Capsule())
            if !request.sourceLabel.isEmpty {
                RequestSourcePill(label: request.sourceLabel)
            }
            Spacer(minLength: 4)
            if queueCount > 1, let queueIndex, let onQueueMove {
                RequestQueuePager(queueIndex: queueIndex, queueCount: queueCount, onQueueMove: onQueueMove)
            }
            controlStatePill
        }
    }

    @ViewBuilder private var controlStatePill: some View {
        if isBrowserVisible {
            HStack(spacing: 5) {
                Circle()
                    .fill(VeilTheme.accent)
                    .frame(width: 6, height: 6)
                Text("request.handoff.status.controlling", bundle: .module)
            }
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(VeilTheme.accent)
            .background(VeilTheme.accent.opacity(0.14), in: Capsule())
        } else {
            Text("request.handoff.status.paused", bundle: .module)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .foregroundStyle(VeilTheme.warning)
                .background(VeilTheme.warning.opacity(0.14), in: Capsule())
        }
    }

    private var guidanceStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Text(isBrowserVisible ? "request.handoff.hint.open" : "request.handoff.hint.closed", bundle: .module)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var skipNoteBar: some View {
        HStack(spacing: 8) {
            TextField(VeilLabels.string("request.handoff.skip_placeholder"), text: $skipNote)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitSkip(feedback: skipNote) }
            Button { submitSkip(feedback: skipNote) } label: {
                Text("request.handoff.action.skip_confirm", bundle: .module)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(draft.isSubmitting)
            Button {
                writingSkipNote = false
                skipNote = ""
            } label: {
                Text("request.handoff.action.cancel_note", bundle: .module)
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.secondaryText)
            .disabled(draft.isSubmitting)
        }
    }

    @ViewBuilder private var actionsBar: some View {
        RequestButtonLayout(spacing: 8) {
            if showOpenBrowserPrimary {
                Button { openBrowser?() } label: {
                    Label {
                        Text("request.handoff.action.open_browser", bundle: .module)
                    } icon: {
                        Image(systemName: "macwindow")
                    }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(draft.isSubmitting)

                Button { submitDone() } label: {
                    Text("request.handoff.action.hand_back", bundle: .module)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(draft.isSubmitting)
            } else {
                Button { submitDone() } label: {
                    Label {
                        Text("request.handoff.action.hand_back_primary", bundle: .module)
                    } icon: {
                        Image(systemName: "checkmark")
                    }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(draft.isSubmitting)

                Button { submitSkip(feedback: "") } label: {
                    Text("request.handoff.action.skip", bundle: .module)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(draft.isSubmitting)
            }

            if !writingSkipNote {
                Button { writingSkipNote = true } label: {
                    Text("request.handoff.action.skip_with_note", bundle: .module)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .disabled(draft.isSubmitting)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Submission

    private func submitDone() {
        let accept = request.options.first { $0.kind == .accept }
        submit(.with {
            $0.kind = .accept
            $0.optionID = accept?.id ?? "done"
        })
    }

    private func submitSkip(feedback: String) {
        let decline = request.options.first { $0.kind == .decline }
            ?? request.options.first { $0.kind == .declineForSession || $0.kind == .cancel }
        let trimmed = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        submit(.with {
            $0.kind = decline?.kind ?? .decline
            $0.optionID = decline?.id ?? "skip"
            $0.feedback = trimmed
        })
    }

    private func submit(_ decision: VPDecision) {
        guard draft.beginSubmission() else { return }
        Task { @MainActor in
            let ok = await respond(decision)
            draft.finishSubmission(decision.kind, accepted: ok)
        }
    }
}
