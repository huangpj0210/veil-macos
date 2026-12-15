import SwiftUI
import VeilClientRuntime
import VeilProtocol
import AppKit

/// Presents open requests one at a time in a unified queue (with a source strip
/// when multiple requests are active), supports collapsing `.question` cards to
/// inspect the timeline without losing draft state, and surfaces copyable rescue
/// banners if the agent withdraws a question the user had already started typing.
public struct RequestDockView: View {
    public let threadID: String
    public let requests: [VPRuntimeRequest]
    @Bindable public var draftStore: RequestDraftStore
    public let menuBar: Bool
    public let compact: Bool
    public let onOpenThread: (() -> Void)?
    public let respond: (String, VPDecision) async -> Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        threadID: String,
        requests: [VPRuntimeRequest],
        draftStore: RequestDraftStore,
        menuBar: Bool = false,
        compact: Bool = false,
        onOpenThread: (() -> Void)? = nil,
        respond: @escaping (String, VPDecision) async -> Bool
    ) {
        self.threadID = threadID
        self.requests = requests
        self.draftStore = draftStore
        self.menuBar = menuBar
        self.compact = compact
        self.onOpenThread = onOpenThread
        self.respond = respond
    }

    public var body: some View {
        let notices = draftStore.withdrawnNotices(for: threadID)
        let activeID = draftStore.activeRequestID(for: threadID, among: requests)
        let activeIndex = requests.firstIndex { $0.id == activeID } ?? 0
        let activeRequest = requests.indices.contains(activeIndex) ? requests[activeIndex] : nil

        VStack(alignment: .leading, spacing: 8) {
            ForEach(notices) { notice in
                withdrawnBanner(notice)
            }

            if requests.count > 1, let activeRequest {
                if compact {
                    RequestQueuePager(queueIndex: activeIndex, queueCount: requests.count) { index in
                        if requests.indices.contains(index) { draftStore.selectRequest(requests[index].id, in: threadID) }
                    }
                }
                queueStrip(activeID: activeRequest.id)
            }

            if let activeRequest {
                let draft = draftStore.draft(for: activeRequest)
                if activeRequest.kind == .question && draft.isCollapsed && !menuBar {
                    collapsedPeekBar(for: activeRequest, draft: draft, index: activeIndex)
                } else {
                    RequestCard(
                        activeRequest,
                        draft: draft,
                        compact: compact,
                        menuBar: menuBar,
                        queueIndex: activeIndex,
                        queueCount: requests.count,
                        onQueueMove: { target in
                            guard requests.indices.contains(target) else { return }
                            draftStore.selectRequest(requests[target].id, in: threadID)
                        },
                        onOpenThread: onOpenThread,
                        respondAsync: { decision in
                            await respond(activeRequest.id, decision)
                        }
                    )
                    .id(activeRequest.id)
                }
            }
        }
    }

    private func queueStrip(activeID: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(requests.enumerated()), id: \.element.id) { idx, req in
                        let isSelected = req.id == activeID
                        let hasDraft = draftStore.draft(for: req).hasAnyInput(for: req)
                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                                draftStore.selectRequest(req.id, in: threadID)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: req.risk == .high ? "exclamationmark.triangle.fill" :
                                        hasDraft ? "pencil" : ApprovalCardPresentation.iconName(for: req))
                                    .font(.caption)
                                    .foregroundStyle(req.risk == .high ? VeilTheme.danger : VeilTheme.secondaryText)
                                Text(verbatim: req.sourceLabel.isEmpty ? VeilLabels.requestKind(req.kind) : req.sourceLabel)
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                    .lineLimit(1).frame(maxWidth: 150)
                                Text(verbatim: "\(idx + 1)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(VeilTheme.tertiaryText)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .foregroundStyle(VeilTheme.primaryText)
                            .background(isSelected ? VeilTheme.accent.opacity(0.14) : VeilTheme.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(isSelected ? VeilTheme.accent.opacity(0.6) : VeilTheme.border))
                        }
                        .buttonStyle(.plain)
                        .id(req.id)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityIdentifier("request.queue." + req.id)
                    }
                }
            }
            .onChange(of: activeID, initial: true) { proxy.scrollTo(activeID, anchor: .center) }
        }
    }

    private func collapsedPeekBar(for request: VPRuntimeRequest, draft: RequestDraftState, index: Int) -> some View {
        let answered = draft.answeredCount(in: request)
        return HStack(spacing: 8) {
            Image(systemName: "questionmark.bubble.fill")
                .foregroundStyle(VeilTheme.warning)
            Text(verbatim: request.sourceLabel.isEmpty ? VeilLabels.requestKind(request.kind) : request.sourceLabel)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
            Text("request.peek.progress \(answered) \(request.questions.count)", bundle: .module)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
            if requests.count > 1 {
                Text("request.queue.label \(index + 1) \(requests.count)", bundle: .module)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(VeilTheme.rowSelected, in: Capsule())
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 4)
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    draft.isCollapsed = false
                }
            } label: {
                Text("request.action.expand", bundle: .module)
            }
            .buttonStyle(PrimaryCapsuleStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func withdrawnBanner(_ notice: WithdrawnDraftNotice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .foregroundStyle(VeilTheme.secondaryText)
            VStack(alignment: .leading, spacing: 2) {
                if !notice.sourceLabel.isEmpty {
                    Text(verbatim: notice.sourceLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                }
                Text("request.withdrawn.draft_saved", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 4)
            Button {
                copyText(notice.summaryText)
                draftStore.dismissWithdrawnNotice(notice.id, in: threadID)
            } label: {
                Text("request.action.copy_draft", bundle: .module)
            }
            .buttonStyle(SecondaryCapsuleStyle())

            Button {
                draftStore.dismissWithdrawnNotice(notice.id, in: threadID)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .help(Text("request.action.dismiss", bundle: .module))
        }
        .padding(10)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Compact, expandable read-only Q&A receipt shown in the timeline once a `.question`
/// request has been answered, declined, or withdrawn (APR-03 / secret-redacted).
public struct ResolvedQuestionReceiptView: View {
    public let request: VPRuntimeRequest
    @State private var expanded = false

    public init(_ request: VPRuntimeRequest) {
        self.request = request
    }

    private var isCancelled: Bool { request.status == .cancelled }
    private var isDeclined: Bool {
        let kind = request.resolution.decision.kind
        return kind == .decline || kind == .declineForSession || kind == .cancel
    }

    private var iconName: String {
        if isCancelled { return "minus.circle" }
        if isDeclined { return "xmark.circle.fill" }
        return "checkmark.circle.fill"
    }

    private var iconColor: Color {
        if isCancelled { return VeilTheme.secondaryText }
        if isDeclined { return VeilTheme.danger }
        return VeilTheme.added
    }

    private var summaryLine: String {
        if isCancelled { return "" }
        if isDeclined { return request.resolution.decision.feedback }
        let answersByID = Dictionary(
            request.resolution.decision.answers.map { ($0.questionID, $0.values) },
            uniquingKeysWith: { _, latest in latest }
        )
        let parts: [String] = request.questions.compactMap { question in
            let title = question.header.isEmpty ? question.text : question.header
            if question.secret { return "\(title): ••••••" }
            let vals = answersByID[question.id] ?? []
            guard !vals.isEmpty else { return nil }
            return "\(title): \(vals.joined(separator: ", "))"
        }
        return parts.joined(separator: " · ")
    }

    public var body: some View {
        let answersByID = Dictionary(
            request.resolution.decision.answers.map { ($0.questionID, $0.values) },
            uniquingKeysWith: { _, latest in latest }
        )
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: iconName)
                    .font(.system(size: 12.5))
                    .foregroundStyle(iconColor)
                if isCancelled {
                    Text("request.receipt.cancelled", bundle: .module)
                        .font(.system(size: 12.5, weight: .semibold))
                } else if isDeclined {
                    Text("request.receipt.declined", bundle: .module)
                        .font(.system(size: 12.5, weight: .semibold))
                } else {
                    Text("request.receipt.answered", bundle: .module)
                        .font(.system(size: 12.5, weight: .semibold))
                }
                if !request.sourceLabel.isEmpty {
                    Text(verbatim: request.sourceLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !request.questions.isEmpty {
                    Button { expanded.toggle() } label: {
                        Group {
                            if expanded {
                                Text("request.receipt.hide_details", bundle: .module)
                            } else {
                                Text("request.receipt.show_details", bundle: .module)
                            }
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.link)
                    }
                    .buttonStyle(.plain)
                }
            }
            .foregroundStyle(VeilTheme.primaryText)

            if !summaryLine.isEmpty {
                Text(verbatim: summaryLine)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(expanded ? nil : 1)
            }

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(request.questions, id: \.id) { question in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: question.text)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            if question.secret {
                                Text("request.receipt.redacted", bundle: .module)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(VeilTheme.tertiaryText)
                            } else if let vals = answersByID[question.id], !vals.isEmpty {
                                Text(verbatim: vals.joined(separator: ", "))
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(VeilTheme.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }
}
