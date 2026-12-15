import SwiftUI
import VeilClientRuntime
import VeilProtocol
import AppKit

/// Pure presentation and decision helpers for `ApprovalCardView` (unit-testable).
enum ApprovalCardPresentation: Sendable {
    static func iconName(for request: VPRuntimeRequest) -> String {
        switch request.kind {
        case .commandApproval: "terminal"
        case .fileChangeApproval: "doc.badge.gearshape"
        case .permissionApproval: "lock.shield"
        case .surfaceAccess: request.reason == "device" ? "iphone" : "globe"
        case .browserSite: "globe"
        case .browserPermission: "checkmark.shield"
        case .mcpElicitation: "wrench.and.screwdriver"
        case .gate: "flag.checkered"
        case .switchSuggestion: "arrow.triangle.2.circlepath"
        default: "hand.raised.fill"
        }
    }

    static func title(for request: VPRuntimeRequest) -> String {
        if request.kind == .surfaceAccess && request.reason == "device" {
            return VeilLabels.string("request.kind.surface_access.device")
        }
        if request.kind == .switchSuggestion && request.reason.hasPrefix("role.") {
            return VeilLabels.string("request.role.title")
        }
        return VeilLabels.requestKind(request.kind)
    }

    /// Native options when the agent offered them; otherwise approve / decline.
    static func options(for request: VPRuntimeRequest) -> [VPDecisionOption] {
        if !request.options.isEmpty { return request.options }
        return [.with { $0.kind = .accept }, .with { $0.kind = .decline }]
    }

    /// The full and compact cards must distinguish even two identically named
    /// choices. Keep the original order and IDs for clicks and numeric shortcuts.
    static func choices(for request: VPRuntimeRequest) -> [(option: VPDecisionOption, label: String)] {
        let options = options(for: request)
        let pipeline = VeilLabels.pipelineGate(request) != nil
        let labels = options.map { option in
            if pipeline, option.kind == .decline { return VeilLabels.string("request.pipeline.revise") }
            if pipeline, request.reason == "pipeline.retry", option.kind == .accept {
                return VeilLabels.string("request.pipeline.resume")
            }
            return VeilLabels.decision(option)
        }
        let counts = Dictionary(labels.map { ($0, 1) }, uniquingKeysWith: +)
        return zip(options, labels).map { option, label in
            guard counts[label] != 1, !option.id.isEmpty else { return (option, label) }
            return (option, "\(label) · \(HiddenControlVisuals.visualize(option.id))")
        }
    }

    /// High-risk approvals always require an explicit click (APR-04).
    static func numericShortcutsEnabled(for request: VPRuntimeRequest, compact: Bool, menuBar: Bool) -> Bool {
        !compact && !menuBar && request.risk != .high
    }

    static func decision(for option: VPDecisionOption, feedback: String) -> VPDecision {
        .with {
            $0.kind = option.kind
            $0.optionID = option.id
            if option.kind == .decline || option.kind == .declineForSession || option.kind == .cancel {
                $0.feedback = feedback
            }
        }
    }

    static func declineDecision(for request: VPRuntimeRequest, feedback: String) -> VPDecision {
        if let option = request.options.first(where: { $0.kind == .decline })
            ?? request.options.first(where: { $0.kind == .declineForSession })
            ?? request.options.first(where: { $0.kind == .cancel }) {
            return decision(for: option, feedback: feedback)
        }
        return .with {
            $0.kind = .decline
            $0.feedback = feedback
        }
    }

    /// The command exactly as it will run, for the approval decision boundary.
    /// Display compression (newline joining, workspace-path stripping) belongs in
    /// summaries: here it could let a crafted command read as benign — a `#`
    /// comment on one line would appear to swallow later lines once joined, and
    /// pasting the compressed form into a shell would behave differently than the
    /// real execution. Hidden control characters are still visualized so nothing
    /// invisible rides along.
    static func reviewableCommand(_ command: String) -> String {
        HiddenControlVisuals.visualize(command.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Unified approval card matching the `AskCardView` / `BrowserHandoffCardView` design
/// language across command, file, permission, browser/device access, MCP, gate, and
/// agent-switch requests.
public struct ApprovalCardView: View {
    public let request: VPRuntimeRequest
    @Bindable public var draft: RequestDraftState
    public let compact: Bool
    public let menuBar: Bool
    public let queueIndex: Int?
    public let queueCount: Int
    public let onQueueMove: ((Int) -> Void)?
    public let onOpenThread: (() -> Void)?
    public let respond: (VPDecision) async -> Bool

    @State private var submittingIndex: Int?
    @State private var lastDecision: VPDecision?
    @State private var copiedCommand = false
    @FocusState private var noteFocused: Bool

    public init(
        request: VPRuntimeRequest,
        draft: RequestDraftState,
        compact: Bool = false,
        menuBar: Bool = false,
        queueIndex: Int? = nil,
        queueCount: Int = 1,
        onQueueMove: ((Int) -> Void)? = nil,
        onOpenThread: (() -> Void)? = nil,
        respond: @escaping (VPDecision) async -> Bool
    ) {
        self.request = request
        self.draft = draft
        self.compact = compact
        self.menuBar = menuBar
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.onQueueMove = onQueueMove
        self.onOpenThread = onOpenThread
        self.respond = respond
    }

    private var options: [VPDecisionOption] {
        ApprovalCardPresentation.options(for: request)
    }

    private var numericShortcutsEnabled: Bool {
        ApprovalCardPresentation.numericShortcutsEnabled(for: request, compact: compact, menuBar: menuBar)
    }

    private var badgeTint: Color {
        if request.risk == .high { return VeilTheme.danger }
        switch request.kind {
        case .surfaceAccess, .fileChangeApproval, .mcpElicitation, .switchSuggestion:
            return VeilTheme.accent
        default:
            return VeilTheme.warning
        }
    }

    private var riskColor: Color {
        switch request.risk {
        case .high: VeilTheme.danger
        case .medium: VeilTheme.warning
        default: VeilTheme.secondaryText
        }
    }

    private var riskBackground: Color {
        switch request.risk {
        case .high: VeilTheme.danger.opacity(0.14)
        case .medium: VeilTheme.warning.opacity(0.14)
        default: VeilTheme.rowSelected
        }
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
            HStack(spacing: 7) {
                RequestIconBadge(systemName: ApprovalCardPresentation.iconName(for: request), tint: badgeTint)
                Text(verbatim: ApprovalCardPresentation.title(for: request))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                riskPill
            }

            if !compactPreview.isEmpty {
                Text(verbatim: compactPreview)
                    .font(.system(size: 12, design: request.command.isEmpty ? .default : .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }

            if draft.deliveryError {
                RequestDeliveryErrorBanner(isSubmitting: draft.isSubmitting) {
                    guard let lastDecision else { return }
                    submit(lastDecision, optionIndex: nil)
                }
            }

            if (request.risk == .high || options.count > 3), let onOpenThread {
                HStack(spacing: 8) {
                    Button(action: onOpenThread) {
                        Text("request.approval.action.review_in_thread", bundle: .module)
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(draft.isSubmitting)

                    Button {
                        submit(ApprovalCardPresentation.declineDecision(for: request, feedback: draft.declineFeedback), optionIndex: nil)
                    } label: {
                        Text("decision.decline", bundle: .module)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(draft.isSubmitting)
                }
            } else {
                RequestButtonLayout(spacing: 8) {
                    ForEach(Array(ApprovalCardPresentation.choices(for: request).enumerated()), id: \.offset) { idx, choice in
                        Button {
                            submit(ApprovalCardPresentation.decision(for: choice.option, feedback: draft.declineFeedback), optionIndex: idx)
                        } label: {
                            Text(verbatim: choice.label)
                        }
                        .buttonStyle(AnyCapsuleStyle(primary: choice.option.kind == .accept))
                        .disabled(draft.isSubmitting)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
                .strokeBorder(request.risk == .high ? VeilTheme.danger.opacity(0.45) : VeilTheme.warning.opacity(0.45))
        )
    }

    private var compactPreview: String {
        let root = request.cwd.isEmpty ? nil : request.cwd
        if !request.command.isEmpty {
            // Same decision-boundary fidelity as the full card: the two-line
            // truncation honestly signals compression, rewriting must not.
            return ApprovalCardPresentation.reviewableCommand(request.command)
        }
        if request.kind == .surfaceAccess {
            return VeilLabels.string(request.reason == "device" ? "request.surface_access.explain.device" : "request.surface_access.explain.browser")
        }
        if let explanation = roleExplanation { return explanation }
        if !request.paths.isEmpty {
            return request.paths.map { HiddenControlVisuals.visualize(ActivityPathFormatter.relative($0, workspaceRoot: root)) }.joined(separator: ", ")
        }
        return request.reason
    }

    private var roleExplanation: String? {
        if let gate = VeilLabels.pipelineGate(request) { return gate }
        guard request.kind == .switchSuggestion else { return nil }
        let role = request.paths.first ?? ""
        switch request.reason {
        case "role.unavailable":
            return VeilLabels.string("request.role.unavailable \(role)")
        case "role.fanout":
            return VeilLabels.string("request.role.fanout \(role)")
        case "role.depth":
            return VeilLabels.string("request.role.depth \(role)")
        case "role.tokens":
            return VeilLabels.string("request.role.tokens \(role) \(request.paths.last ?? "")")
        case "role.timeout":
            return VeilLabels.string("request.role.timeout \(role) \(request.paths.dropFirst().first ?? "")")
        default: return nil
        }
    }

    // MARK: - Full Interactive Card

    private var fullCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            if draft.deliveryError {
                RequestDeliveryErrorBanner(isSubmitting: draft.isSubmitting) {
                    guard let lastDecision else { return }
                    submit(lastDecision, optionIndex: nil)
                }
            }

            payloadSection
            decisionRows

            if draft.writingNote {
                declineNoteBar
            }

            if !menuBar {
                Text(request.risk == .high ? "request.approval.high_risk.hint" : "request.approval.keyboard.hint", bundle: .module)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
        }
        .padding(14)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
                .strokeBorder(request.risk == .high ? VeilTheme.danger.opacity(0.45) : VeilTheme.border)
        )
        .onKeyPress { press in handleKeyPress(press) }
    }

    private var headerBar: some View {
        HStack(spacing: 7) {
            RequestIconBadge(systemName: ApprovalCardPresentation.iconName(for: request), tint: badgeTint)
            Text(verbatim: ApprovalCardPresentation.title(for: request))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
            if !request.sourceLabel.isEmpty {
                RequestSourcePill(label: request.sourceLabel)
            }
            Spacer(minLength: 4)
            if queueCount > 1, let queueIndex, let onQueueMove {
                RequestQueuePager(queueIndex: queueIndex, queueCount: queueCount, onQueueMove: onQueueMove)
            }
            riskPill
        }
    }

    private var riskPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(riskColor)
                .frame(width: 6, height: 6)
            Text(verbatim: VeilLabels.risk(request.risk))
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .foregroundStyle(riskColor)
        .background(riskBackground, in: Capsule())
    }

    @ViewBuilder
    private var payloadSection: some View {
        let root = request.cwd.isEmpty ? nil : request.cwd

        if !request.command.isEmpty {
            commandBlock()
        }

        if request.kind == .browserSite && !request.reason.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.accent)
                Text(verbatim: request.reason)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.primaryText)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        } else if request.kind == .browserPermission {
            browserPermissionBlock
        } else if !request.paths.isEmpty {
            pathsBlock(workspaceRoot: root)
        }

        if request.kind == .surfaceAccess {
            Text(request.reason == "device" ? "request.surface_access.explain.device" : "request.surface_access.explain.browser", bundle: .module)
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            guidanceStrip
        } else if request.kind != .browserSite && request.kind != .browserPermission && !request.reason.isEmpty {
            Text(verbatim: roleExplanation ?? request.reason)
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }

        if !request.cwd.isEmpty && request.command.isEmpty {
            HStack(spacing: 5) {
                Image(systemName: "folder")
                    .font(.system(size: 11))
                Text(verbatim: ActivityPathFormatter.relative(request.cwd, workspaceRoot: nil))
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(VeilTheme.tertiaryText)
        }
    }

    private func commandBlock() -> some View {
        let rendered = ApprovalCardPresentation.reviewableCommand(request.command)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                if !request.cwd.isEmpty {
                    Text(verbatim: ActivityPathFormatter.relative(request.cwd, workspaceRoot: nil))
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Button {
                    copyToPasteboard(rendered)
                    copiedCommand = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedCommand = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedCommand ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5))
                        Text(copiedCommand ? "request.approval.action.copied" : "request.approval.action.copy_command", bundle: .module)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(copiedCommand ? VeilTheme.added : VeilTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                Text(verbatim: rendered)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.primaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 160)
        }
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var browserPermissionBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !request.reason.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text(verbatim: request.reason)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if !request.paths.isEmpty {
                RequestButtonLayout(spacing: 6) {
                    ForEach(Array(request.paths.enumerated()), id: \.offset) { _, permission in
                        Text(verbatim: permission)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(VeilTheme.rowSelected, in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func pathsBlock(workspaceRoot: String?) -> some View {
        let shown = Array(request.paths.prefix(6))
        let overflow = request.paths.count - shown.count
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, path in
                HStack(spacing: 6) {
                    Image(systemName: "doc")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text(verbatim: HiddenControlVisuals.visualize(ActivityPathFormatter.relative(path, workspaceRoot: workspaceRoot)))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if overflow > 0 {
                Text("request.approval.more_files \(overflow)", bundle: .module)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var guidanceStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Text("request.surface_access.guidance", bundle: .module)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var decisionRows: some View {
        VStack(spacing: 6) {
            ForEach(Array(ApprovalCardPresentation.choices(for: request).enumerated()), id: \.offset) { idx, choice in
                ApprovalOptionRow(
                    iconName: optionIconName(for: choice.option.kind),
                    iconTint: optionIconTint(for: choice.option.kind),
                    label: choice.label,
                    shortcut: numericShortcutsEnabled && idx < 9 ? "\(idx + 1)" : nil,
                    isSubmittingThisRow: submittingIndex == idx,
                    isDisabled: draft.isSubmitting
                ) {
                    submit(ApprovalCardPresentation.decision(for: choice.option, feedback: draft.declineFeedback), optionIndex: idx)
                }
            }

            if !draft.writingNote && supportsNote {
                ApprovalOptionRow(
                    iconName: "text.bubble",
                    iconTint: VeilTheme.secondaryText,
                    label: VeilLabels.pipelineGate(request) == nil ? VeilLabels.string("request.decline_with_note") : VeilLabels.string("request.pipeline.feedback"),
                    shortcut: numericShortcutsEnabled && options.count < 9 ? "\(options.count + 1)" : nil,
                    isSubmittingThisRow: false,
                    isDisabled: draft.isSubmitting,
                    secondaryLabel: true
                ) {
                    draft.writingNote = true
                    noteFocused = true
                }
            }
        }
    }

    private var declineNoteBar: some View {
        HStack(spacing: 8) {
            TextField(VeilLabels.string("request.feedback.placeholder"), text: $draft.declineFeedback)
                .textFieldStyle(.roundedBorder)
                .focused($noteFocused)
                .onSubmit {
                    if !draft.declineFeedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        submitDeclineNote()
                    }
                }
            Button { submitDeclineNote() } label: {
                Text("request.decline_with_note.send", bundle: .module)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(draft.isSubmitting || draft.declineFeedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                draft.writingNote = false
            } label: {
                Text("request.decline.cancel_note", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
            .disabled(draft.isSubmitting)
        }
    }

    // MARK: - Helpers & Actions

    private var supportsNote: Bool {
        VeilLabels.pipelineGate(request) == nil || options.contains { $0.kind == .decline }
    }

    private func optionIconName(for kind: VPDecisionKind) -> String {
        switch kind {
        case .accept: "checkmark.circle.fill"
        case .acceptForSession: "checkmark.shield.fill"
        case .decline: "xmark.circle"
        case .declineForSession: "xmark.shield"
        case .cancel: "stop.circle"
        default: "circle"
        }
    }

    private func optionIconTint(for kind: VPDecisionKind) -> Color {
        switch kind {
        case .accept: request.risk == .high ? VeilTheme.danger : VeilTheme.accent
        case .acceptForSession: VeilTheme.added
        case .decline: VeilTheme.secondaryText
        case .declineForSession: VeilTheme.danger
        case .cancel: VeilTheme.danger
        default: VeilTheme.secondaryText
        }
    }

    private func submitDeclineNote() {
        submit(ApprovalCardPresentation.declineDecision(for: request, feedback: draft.declineFeedback), optionIndex: nil)
    }

    private func submit(_ decision: VPDecision, optionIndex: Int?) {
        guard !draft.isSubmitting else { return }
        lastDecision = decision
        submittingIndex = optionIndex
        draft.deliveryError = false
        draft.isSubmitting = true
        Task { @MainActor in
            let ok = await respond(decision)
            draft.isSubmitting = false
            submittingIndex = nil
            if !ok {
                draft.deliveryError = true
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .escape, draft.writingNote {
            draft.writingNote = false
            return .handled
        }
        guard numericShortcutsEnabled, !noteFocused, !draft.isSubmitting else { return .ignored }
        guard let ch = press.characters.first, let num = Int(String(ch)), (1...9).contains(num) else {
            return .ignored
        }
        let idx = num - 1
        if idx < options.count {
            submit(ApprovalCardPresentation.decision(for: options[idx], feedback: draft.declineFeedback), optionIndex: idx)
            return .handled
        } else if idx == options.count && supportsNote {
            draft.writingNote = true
            noteFocused = true
            return .handled
        }
        return .ignored
    }
}

private struct ApprovalOptionRow: View {
    let iconName: String
    let iconTint: Color
    let label: String
    let shortcut: String?
    let isSubmittingThisRow: Bool
    let isDisabled: Bool
    var secondaryLabel: Bool = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: iconName)
                    .font(.system(size: 13.5))
                    .foregroundStyle(iconTint)
                Text(verbatim: label)
                    .font(.system(size: 12.5, weight: secondaryLabel ? .regular : .medium))
                    .foregroundStyle(secondaryLabel ? VeilTheme.secondaryText : VeilTheme.primaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if isSubmittingThisRow {
                    ProgressView().controlSize(.mini)
                } else {
                    if let shortcut {
                        RequestShortcutKeycap(text: shortcut)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                hovered && !isDisabled ? VeilTheme.rowHover : VeilTheme.background,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(hovered && !isDisabled ? VeilTheme.secondaryText.opacity(0.45) : VeilTheme.border)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled && !isSubmittingThisRow ? 0.6 : 1)
        .onHover { hovered = $0 }
    }
}
