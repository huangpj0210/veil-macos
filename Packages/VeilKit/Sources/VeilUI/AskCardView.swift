import SwiftUI
import VeilClientRuntime
import VeilProtocol

/// Redesigned interactive Ask UI (`request.kind == .question`):
/// - Rich option rows displaying `description_p` and `recommended` tags
/// - Single-select vs `multiSelect` + dedicated "Other" input preserving custom drafts
/// - Search filter for long option lists (>= 6)
/// - Multi-question step bar with progress, auto-advance, and missing-answer jump
/// - Free-text, multiline `prefill` editor, and `secret` input with reveal toggle
/// - Delivery retry preserving drafts, collapse/peek, and APR-02 decline with note
public struct AskCardView: View {
    public let request: VPRuntimeRequest
    @Bindable public var draft: RequestDraftState
    public let compact: Bool
    public let menuBar: Bool
    public let queueIndex: Int?
    public let queueCount: Int
    public let onQueueMove: ((Int) -> Void)?
    public let onOpenThread: (() -> Void)?
    public let respond: (VPDecision) async -> Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealedSecrets: Set<String> = []
    @State private var lastFailedDecision: VPDecision?
    @FocusState private var textInputFocused: Bool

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

    private var questions: [VPQuestion] { request.questions }

    private var activeIndex: Int {
        guard !questions.isEmpty else { return 0 }
        return max(0, min(draft.activeQuestionIndex, questions.count - 1))
    }

    private var activeQuestion: VPQuestion? {
        guard !questions.isEmpty else { return nil }
        return questions[activeIndex]
    }

    private var isComplexForBoard: Bool {
        guard compact else { return false }
        if questions.count > 1 { return true }
        return questions.contains { $0.secret || $0.multiline || $0.options.count > 4 }
    }

    public var body: some View {
        Group {
            if isComplexForBoard {
                compactBoardSummary
            } else {
                fullCard
            }
        }
        .onAppear { draft.seedPrefills(from: request) }
    }

    // MARK: - Board Compact Summary

    private var compactBoardSummary: some View {
        let answered = draft.answeredCount(in: request)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                    .foregroundStyle(VeilTheme.warning)
                Text("request.board.pending_count \(questions.count)", bundle: .module)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer()
                Text(verbatim: "\(answered)/\(questions.count)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .foregroundStyle(VeilTheme.warning)
                    .background(VeilTheme.warning.opacity(0.14), in: Capsule())
            }
            if let first = questions.first {
                Text(verbatim: first.text)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
            }
            HStack(spacing: 8) {
                if let onOpenThread {
                    Button(action: onOpenThread) {
                        Text("request.action.answer_in_thread", bundle: .module)
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                }
                Button { submitDecision(.with { $0.kind = .cancel }) } label: {
                    Text("decision.decline", bundle: .module)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(draft.isSubmitting)
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.warning.opacity(0.45)))
    }

    // MARK: - Full Interactive Ask Card

    private var fullCard: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            headerBar
            if draft.deliveryError { deliveryErrorBanner }
            if let missingID = draft.validationQuestionID,
               let missingIdx = questions.firstIndex(where: { $0.id == missingID }) {
                validationBanner(step: missingIdx + 1)
            }
            if questions.count > 1 { stepperBar }
            if let question = activeQuestion {
                questionContent(question)
            } else if !request.reason.isEmpty {
                Text(verbatim: request.reason)
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            if draft.writingNote { declineNoteBar }
            footerBar
            #if os(macOS)
            if !compact && !menuBar {
                Text("request.keyboard.hint", bundle: .module)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            #endif
        }
        .padding(compact ? 12 : 14)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
        #if os(macOS)
        .onKeyPress { press in handleKeyPress(press) }
        #endif
    }

    private var headerBar: some View {
        HStack(spacing: 7) {
            RequestIconBadge(systemName: "questionmark.bubble.fill", tint: VeilTheme.warning)
            Text(verbatim: VeilLabels.requestKind(request.kind))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            if !request.sourceLabel.isEmpty {
                RequestSourcePill(label: request.sourceLabel)
            }
            Spacer(minLength: 4)
            if queueCount > 1, let queueIndex, let onQueueMove {
                RequestQueuePager(queueIndex: queueIndex, queueCount: queueCount, onQueueMove: onQueueMove)
            }
            if !compact && !menuBar {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        draft.isCollapsed = true
                    }
                } label: {
                    Text("request.action.collapse", bundle: .module)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var deliveryErrorBanner: some View {
        RequestDeliveryErrorBanner(isSubmitting: draft.isSubmitting) {
            if let lastFailedDecision {
                submitDecision(lastFailedDecision)
            } else {
                attemptSubmitAnswers()
            }
        }
    }

    private func validationBanner(step: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(VeilTheme.warning)
            Text("request.validation.incomplete \(step)", bundle: .module)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.primaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(VeilTheme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var stepperBar: some View {
        let answered = draft.answeredCount(in: request)
        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(questions.enumerated()), id: \.element.id) { idx, question in
                        let isSelected = idx == activeIndex
                        let isDone = draft.draft(for: question.id).isAnswered(for: question)
                        let isWarn = draft.validationQuestionID == question.id
                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                                draft.activeQuestionIndex = idx
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isDone && !isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(VeilTheme.added)
                                } else {
                                    Text(verbatim: "\(idx + 1).")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                }
                                if !question.header.isEmpty {
                                    Text(verbatim: question.header).lineLimit(1)
                                } else {
                                    Text("request.step.fallback \(idx + 1)", bundle: .module).lineLimit(1)
                                }
                            }
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .foregroundStyle(isSelected ? Color.white : VeilTheme.primaryText)
                            .background(
                                isSelected ? VeilTheme.accent
                                : isDone ? VeilTheme.added.opacity(0.14)
                                : VeilTheme.rowSelected,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isWarn ? VeilTheme.warning : Color.clear, lineWidth: 1.5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Text(verbatim: "\(answered)/\(questions.count)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(VeilTheme.secondaryText)
        }
    }

    @ViewBuilder
    private func questionContent(_ question: VPQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if !question.header.isEmpty {
                    Text(verbatim: question.header)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                if question.multiSelect {
                    Text("request.badge.multi_select", bundle: .module)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .foregroundStyle(VeilTheme.secondaryText)
                        .background(VeilTheme.rowSelected, in: Capsule())
                }
                if question.secret {
                    Label {
                        Text("request.badge.secret", bundle: .module)
                    } icon: {
                        Image(systemName: "lock.fill")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .foregroundStyle(VeilTheme.warning)
                    .background(VeilTheme.warning.opacity(0.14), in: Capsule())
                }
            }

            Text(verbatim: question.text)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            if !question.options.isEmpty {
                optionList(question)
            } else if question.secret {
                secretInput(question)
            } else if question.multiline {
                multilineInput(question)
            } else {
                singleLineInput(question)
            }
        }
    }

    @ViewBuilder
    private func optionList(_ question: VPQuestion) -> some View {
        let query = draft.searchQuery(for: question.id).trimmingCharacters(in: .whitespacesAndNewlines)
        let indexed = Array(question.options.enumerated())
        let filtered = query.isEmpty ? indexed : indexed.filter { _, opt in
            opt.label.localizedCaseInsensitiveContains(query) || opt.description_p.localizedCaseInsensitiveContains(query)
        }
        let qDraft = draft.draft(for: question.id)

        VStack(alignment: .leading, spacing: 6) {
            if question.options.count >= 6 && !compact {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.tertiaryText)
                    TextField(
                        String(localized: "request.search.placeholder \(question.options.count)", bundle: .module),
                        text: Binding(
                            get: { draft.searchQuery(for: question.id) },
                            set: { draft.setSearchQuery($0, for: question.id) }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($textInputFocused)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            }

            if filtered.isEmpty {
                Text("request.search.empty", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                ForEach(filtered, id: \.offset) { idx, option in
                    optionRow(option, index: idx, question: question, qDraft: qDraft)
                }
            }

            if question.allowOther {
                otherOptionRow(question: question, shortcutNumber: question.options.count + 1, qDraft: qDraft)
            }
        }
    }

    private func optionRow(_ option: VPQuestionOption, index: Int, question: VPQuestion, qDraft: QuestionAnswerDraft) -> some View {
        let selected = qDraft.selectedOptions.contains(option.label) && (question.multiSelect || !qDraft.otherActive)
        return Button {
            selectOptionAndMaybeAdvance(option.label, for: question)
        } label: {
            HStack(alignment: .top, spacing: 9) {
                selectionIndicator(selected: selected, multi: question.multiSelect)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: option.label)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .multilineTextAlignment(.leading)
                        if option.recommended {
                            Text("request.badge.recommended", bundle: .module)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .foregroundStyle(VeilTheme.added)
                                .background(VeilTheme.added.opacity(0.14), in: Capsule())
                        }
                    }
                    if !option.description_p.isEmpty {
                        Text(verbatim: option.description_p)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(menuBar ? 1 : (compact ? 2 : nil))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                #if os(macOS)
                if !compact && index < 9 {
                    Text(verbatim: "\(index + 1)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                #endif
            }
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 7 : 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? VeilTheme.accent.opacity(0.12) : VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? VeilTheme.accent.opacity(0.6) : VeilTheme.border)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(draft.isSubmitting)
    }

    private func otherOptionRow(question: VPQuestion, shortcutNumber: Int, qDraft: QuestionAnswerDraft) -> some View {
        let active = qDraft.otherActive
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                draft.toggleOther(for: question)
                if draft.draft(for: question.id).otherActive { textInputFocused = true }
            } label: {
                HStack(spacing: 9) {
                    selectionIndicator(selected: active, multi: question.multiSelect)
                    Text("request.option.other", bundle: .module)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 4)
                    #if os(macOS)
                    if !compact && shortcutNumber <= 9 {
                        Text(verbatim: "\(shortcutNumber)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    #endif
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(draft.isSubmitting)

            if active {
                TextField(
                    VeilLabels.string("request.option.other_placeholder"),
                    text: Binding(
                        get: { draft.draft(for: question.id).otherText },
                        set: { draft.setOtherText($0, for: question.id) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .focused($textInputFocused)
                .padding(.leading, 25)
                .onSubmit {
                    if !question.multiSelect {
                        if questions.count > 1, activeIndex < questions.count - 1 {
                            draft.activeQuestionIndex = activeIndex + 1
                        } else {
                            attemptSubmitAnswers()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(active ? VeilTheme.accent.opacity(0.12) : VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(active ? VeilTheme.accent.opacity(0.6) : VeilTheme.border)
        )
    }

    @ViewBuilder
    private func selectionIndicator(selected: Bool, multi: Bool) -> some View {
        if multi {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(selected ? VeilTheme.accent : Color.clear)
                .frame(width: 15, height: 15)
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(selected ? VeilTheme.accent : VeilTheme.secondaryText, lineWidth: 1.5)
                )
                .overlay {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.white)
                    }
                }
        } else {
            Circle()
                .strokeBorder(selected ? VeilTheme.accent : VeilTheme.secondaryText, lineWidth: 1.5)
                .frame(width: 15, height: 15)
                .overlay {
                    if selected {
                        Circle().fill(VeilTheme.accent).frame(width: 8, height: 8)
                    }
                }
        }
    }

    private func secretInput(_ question: VPQuestion) -> some View {
        let revealed = revealedSecrets.contains(question.id)
        let placeholder = question.placeholder.isEmpty ? VeilLabels.string("request.answer.placeholder") : question.placeholder
        let binding = Binding(
            get: { draft.draft(for: question.id).freeText },
            set: { draft.setFreeText($0, for: question.id) }
        )
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Group {
                    if revealed {
                        TextField(placeholder, text: binding)
                    } else {
                        SecureField(placeholder, text: binding)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12.5, design: .monospaced))
                .focused($textInputFocused)
                .onSubmit { attemptSubmitAnswers() }

                Button {
                    if !revealedSecrets.insert(question.id).inserted { revealedSecrets.remove(question.id) }
                } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 28, height: 26)
                }
                .buttonStyle(.plain)
                .help(revealed ? Text("request.action.hide_secret", bundle: .module) : Text("request.action.reveal_secret", bundle: .module))
            }
            Text("request.secret.notice", bundle: .module)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
        }
    }

    private func multilineInput(_ question: VPQuestion) -> some View {
        let text = draft.draft(for: question.id).freeText
        let lines = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
        return VStack(alignment: .leading, spacing: 5) {
            TextEditor(
                text: Binding(
                    get: { draft.draft(for: question.id).freeText },
                    set: { draft.setFreeText($0, for: question.id) }
                )
            )
            .font(.system(size: 12.5, design: .monospaced))
            .scrollContentBackground(.hidden)
            .focused($textInputFocused)
            .padding(8)
            .frame(minHeight: compact ? 68 : 96, maxHeight: 170)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))

            HStack {
                Text("request.editor.hint", bundle: .module)
                Spacer()
                Text("request.editor.stats \(lines) \(text.count)", bundle: .module)
                    .monospacedDigit()
            }
            .font(.system(size: 11))
            .foregroundStyle(VeilTheme.tertiaryText)
        }
    }

    private func singleLineInput(_ question: VPQuestion) -> some View {
        let placeholder = question.placeholder.isEmpty ? VeilLabels.string("request.answer.placeholder") : question.placeholder
        return TextField(
            placeholder,
            text: Binding(
                get: { draft.draft(for: question.id).freeText },
                set: { draft.setFreeText($0, for: question.id) }
            )
        )
        .textFieldStyle(.roundedBorder)
        .focused($textInputFocused)
        .onSubmit {
            if questions.count > 1, activeIndex < questions.count - 1 {
                draft.activeQuestionIndex = activeIndex + 1
            } else {
                attemptSubmitAnswers()
            }
        }
    }

    private var declineNoteBar: some View {
        HStack(spacing: 8) {
            TextField(VeilLabels.string("request.feedback.placeholder"), text: $draft.declineFeedback)
                .textFieldStyle(.roundedBorder)
                .focused($textInputFocused)
                .onSubmit {
                    if !draft.declineFeedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        submitDecision(.with { $0.kind = .decline; $0.feedback = draft.declineFeedback })
                    }
                }
            Button {
                submitDecision(.with { $0.kind = .decline; $0.feedback = draft.declineFeedback })
            } label: {
                Text("request.decline_with_note.send", bundle: .module)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(draft.isSubmitting || draft.declineFeedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button { draft.writingNote = false } label: {
                Text("request.decline.cancel_note", bundle: .module)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
        }
    }

    private var footerBar: some View {
        let answered = draft.answeredCount(in: request)
        return RequestButtonLayout(spacing: 8) {
            Button {
                submitDecision(.with {
                    $0.kind = .cancel
                    $0.feedback = draft.declineFeedback
                })
            } label: {
                Text("decision.decline", bundle: .module)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(draft.isSubmitting)

            if !draft.writingNote && !compact {
                Button {
                    draft.writingNote = true
                    textInputFocused = true
                } label: {
                    Text("request.decline_with_note", bundle: .module)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .buttonStyle(.plain)
                .disabled(draft.isSubmitting)
            }

            if questions.count > 1 && !compact {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                        draft.activeQuestionIndex = max(0, activeIndex - 1)
                    }
                } label: {
                    Text("request.action.prev", bundle: .module)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(draft.isSubmitting || activeIndex == 0)

                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                        draft.activeQuestionIndex = min(questions.count - 1, activeIndex + 1)
                    }
                } label: {
                    Text("request.action.next", bundle: .module)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(draft.isSubmitting || activeIndex >= questions.count - 1)
            }

            Button { attemptSubmitAnswers() } label: {
                HStack(spacing: 5) {
                    if draft.isSubmitting {
                        ProgressView().controlSize(.mini)
                    }
                    if questions.count > 1 {
                        Text("request.action.submit_count \(answered) \(questions.count)", bundle: .module)
                    } else {
                        Text("decision.answer", bundle: .module)
                    }
                }
            }
            .buttonStyle(PrimaryCapsuleStyle())
            .disabled(draft.isSubmitting)
            .keyboardShortcut(.return, modifiers: .command)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Actions & Keyboard

    private func selectOptionAndMaybeAdvance(_ label: String, for question: VPQuestion) {
        draft.selectPreset(label, for: question)
        guard !question.multiSelect, draft.autoAdvance, questions.count > 1,
              activeIndex < questions.count - 1 else { return }
        let current = activeIndex
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            if draft.activeQuestionIndex == current && !draft.isSubmitting {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    draft.activeQuestionIndex = current + 1
                }
            }
        }
    }

    private func attemptSubmitAnswers() {
        guard !draft.isSubmitting else { return }
        if let missingIdx = draft.firstUnansweredIndex(in: request) {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                draft.activeQuestionIndex = missingIdx
                draft.validationQuestionID = questions[missingIdx].id
            }
            return
        }
        submitDecision(draft.buildAnswerDecision(for: request))
    }

    private func submitDecision(_ decision: VPDecision) {
        guard !draft.isSubmitting else { return }
        draft.validationQuestionID = nil
        draft.deliveryError = false
        lastFailedDecision = nil
        draft.isSubmitting = true
        Task { @MainActor in
            let ok = await respond(decision)
            draft.isSubmitting = false
            if !ok {
                lastFailedDecision = decision
                draft.deliveryError = true
            }
        }
    }

    #if os(macOS)
    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .escape {
            if draft.writingNote {
                draft.writingNote = false
                return .handled
            }
            if !compact && !menuBar {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    draft.isCollapsed = true
                }
                return .handled
            }
            return .ignored
        }

        guard !textInputFocused, !draft.isSubmitting else { return .ignored }

        if press.key == .leftArrow, questions.count > 1 {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                draft.activeQuestionIndex = max(0, activeIndex - 1)
            }
            return .handled
        }
        if press.key == .rightArrow, questions.count > 1 {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                draft.activeQuestionIndex = min(questions.count - 1, activeIndex + 1)
            }
            return .handled
        }

        if let question = activeQuestion, !question.options.isEmpty,
           let ch = press.characters.first, let num = Int(String(ch)), (1...9).contains(num) {
            let idx = num - 1
            if idx < question.options.count {
                selectOptionAndMaybeAdvance(question.options[idx].label, for: question)
                return .handled
            } else if idx == question.options.count && question.allowOther {
                draft.toggleOther(for: question)
                textInputFocused = true
                return .handled
            }
        }

        return .ignored
    }
    #endif
}
