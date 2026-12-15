import Foundation
import Observation
import VeilProtocol

/// Client-side answer draft for a single `VPQuestion` (retained across thread switches
/// and delivery retries, never persisted to disk for C2 secret compliance).
public struct QuestionAnswerDraft: Equatable, Sendable {
    public var selectedOptions: [String]
    public var otherActive: Bool
    public var otherText: String
    public var freeText: String

    public init(selectedOptions: [String] = [], otherActive: Bool = false, otherText: String = "", freeText: String = "") {
        self.selectedOptions = selectedOptions
        self.otherActive = otherActive
        self.otherText = otherText
        self.freeText = freeText
    }

    public func values(for question: VPQuestion) -> [String] {
        if question.options.isEmpty {
            let trimmed = freeText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        if question.multiSelect {
            var values = selectedOptions
            if question.allowOther && otherActive {
                let trimmed = otherText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !values.contains(trimmed) {
                    values.append(trimmed)
                }
            }
            return values
        }
        if question.allowOther && otherActive {
            let trimmed = otherText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return selectedOptions.first.map { [$0] } ?? []
    }

    public func isAnswered(for question: VPQuestion) -> Bool {
        !values(for: question).isEmpty
    }

    public var hasAnyInput: Bool {
        !selectedOptions.isEmpty
            || (otherActive && !otherText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            || !freeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Interactive state for one open `VPRuntimeRequest`, keyed by `request.id`.
@MainActor @Observable
public final class RequestDraftState {
    public var answers: [String: QuestionAnswerDraft] = [:]
    public var activeQuestionIndex: Int = 0
    public var searchQueries: [String: String] = [:]
    public var writingNote: Bool = false
    public var declineFeedback: String = ""
    public var isSubmitting: Bool = false
    public var deliveryError: Bool = false
    public private(set) var failedAnswer = false
    public var isCollapsed: Bool = false
    public var autoAdvance: Bool = true
    public var validationQuestionID: String?
    private var seededQuestionIDs: Set<String> = []

    public init() {}

    /// Acquire synchronously, before creating a Task, so two surfaces cannot submit together.
    public func beginSubmission() -> Bool {
        guard !isSubmitting else { return false }
        isSubmitting = true
        deliveryError = false
        failedAnswer = false
        return true
    }

    public func finishSubmission(_ kind: VPDecisionKind, accepted: Bool) {
        isSubmitting = false
        deliveryError = !accepted
        failedAnswer = !accepted && kind == .answer
    }

    public func cancelDeclineNote() {
        writingNote = false
        declineFeedback = ""
    }

    public func seedPrefills(from request: VPRuntimeRequest) {
        for question in request.questions where seededQuestionIDs.insert(question.id).inserted {
            if !question.prefill.isEmpty {
                var current = answers[question.id] ?? QuestionAnswerDraft()
                if current.freeText.isEmpty {
                    current.freeText = question.prefill
                    answers[question.id] = current
                }
            }
        }
        if !request.questions.isEmpty {
            activeQuestionIndex = max(0, min(activeQuestionIndex, request.questions.count - 1))
        }
    }

    public func draft(for questionID: String) -> QuestionAnswerDraft {
        answers[questionID] ?? QuestionAnswerDraft()
    }

    public func selectPreset(_ label: String, for question: VPQuestion) {
        validationQuestionID = nil
        var current = answers[question.id] ?? QuestionAnswerDraft()
        if question.multiSelect {
            if let existing = current.selectedOptions.firstIndex(of: label) {
                current.selectedOptions.remove(at: existing)
            } else {
                current.selectedOptions.append(label)
            }
        } else {
            current.otherActive = false
            current.selectedOptions = [label]
        }
        answers[question.id] = current
    }

    public func toggleOther(for question: VPQuestion) {
        validationQuestionID = nil
        var current = answers[question.id] ?? QuestionAnswerDraft()
        if question.multiSelect {
            current.otherActive.toggle()
        } else {
            current.otherActive = true
            current.selectedOptions = []
        }
        answers[question.id] = current
    }

    public func setOtherText(_ text: String, for questionID: String) {
        validationQuestionID = nil
        var current = answers[questionID] ?? QuestionAnswerDraft()
        current.otherText = text
        answers[questionID] = current
    }

    public func setFreeText(_ text: String, for questionID: String) {
        validationQuestionID = nil
        var current = answers[questionID] ?? QuestionAnswerDraft()
        current.freeText = text
        answers[questionID] = current
    }

    public func searchQuery(for questionID: String) -> String {
        searchQueries[questionID] ?? ""
    }

    public func setSearchQuery(_ query: String, for questionID: String) {
        searchQueries[questionID] = query
    }

    public func answeredCount(in request: VPRuntimeRequest) -> Int {
        request.questions.filter { draft(for: $0.id).isAnswered(for: $0) }.count
    }

    public func firstUnansweredIndex(in request: VPRuntimeRequest) -> Int? {
        request.questions.firstIndex { !draft(for: $0.id).isAnswered(for: $0) }
    }

    public func hasAnyInput(for request: VPRuntimeRequest) -> Bool {
        request.questions.contains { draft(for: $0.id).hasAnyInput }
            || !declineFeedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func buildAnswerDecision(for request: VPRuntimeRequest) -> VPDecision {
        .with {
            $0.kind = .answer
            $0.answers = request.questions.map { question in
                let vals = draft(for: question.id).values(for: question)
                return .with {
                    $0.questionID = question.id
                    $0.values = vals
                }
            }
        }
    }

    /// Collects non-secret user input from a withdrawn request so the user can copy
    /// typed text instead of losing work. Secret questions are always excluded.
    public func nonSecretCopyableSummary(for request: VPRuntimeRequest) -> String? {
        var lines: [String] = []
        for question in request.questions where !question.secret {
            let d = draft(for: question.id)
            let values = d.values(for: question)
            let fallbackText = values.isEmpty
                ? [d.otherText, d.freeText]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                : nil
            let rendered = !values.isEmpty ? values.joined(separator: ", ") : fallbackText
            if let rendered, !rendered.isEmpty {
                let title = question.header.isEmpty ? question.text : question.header
                lines.append("\(title): \(rendered)")
            }
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    public func scrubSecrets(for request: VPRuntimeRequest) {
        for question in request.questions where question.secret {
            answers[question.id] = nil
        }
    }
}

/// Rescue banner shown when the agent withdraws a question the user had already started typing into.
public struct WithdrawnDraftNotice: Identifiable, Equatable, Sendable {
    public let id: String
    public let sourceLabel: String
    public let summaryText: String

    public init(id: String, sourceLabel: String, summaryText: String) {
        self.id = id
        self.sourceLabel = sourceLabel
        self.summaryText = summaryText
    }
}

/// In-memory registry retaining per-request Ask drafts across thread switches, collapses,
/// and delivery retries.
@MainActor @Observable
public final class RequestDraftStore {
    private var drafts: [String: RequestDraftState] = [:]
    private var activeSelectionByThread: [String: String] = [:]
    private var noticesByThread: [String: [WithdrawnDraftNotice]] = [:]
    private var openIDsByThread: [String: Set<String>] = [:]
    private var trackedOpenQuestions: [String: [String: VPRuntimeRequest]] = [:]

    public init() {}

    public func draft(for request: VPRuntimeRequest) -> RequestDraftState {
        let state = draft(for: request.id)
        state.seedPrefills(from: request)
        return state
    }

    public func draft(for requestID: String) -> RequestDraftState {
        if let existing = drafts[requestID] { return existing }
        let state = RequestDraftState()
        drafts[requestID] = state
        return state
    }

    public func activeRequestID(for threadID: String, among requests: [VPRuntimeRequest]) -> String? {
        if let selected = activeSelectionByThread[threadID], requests.contains(where: { $0.id == selected }) {
            return selected
        }
        return requests.first?.id
    }

    public func activeApproval(in threadID: String, among requests: [VPRuntimeRequest]) -> Bool {
        let id = activeRequestID(for: threadID, among: requests)
        guard let request = requests.first(where: { $0.id == id }) else { return false }
        return request.kind != .question && request.kind != .browserHandoff
    }

    public func selectRequest(from childID: String, in parentID: String, among requests: [VPRuntimeRequest]) {
        guard let match = requests.first(where: {
            $0.threadID == childID && $0.presentThreadID == parentID && $0.status == .open
        }) else { return }
        selectRequest(match.id, in: parentID)
    }

    public func selectRequest(_ requestID: String, in threadID: String) {
        activeSelectionByThread[threadID] = requestID
    }

    public func withdrawnNotices(for threadID: String) -> [WithdrawnDraftNotice] {
        noticesByThread[threadID] ?? []
    }

    public func dismissWithdrawnNotice(_ id: String, in threadID: String) {
        noticesByThread[threadID]?.removeAll { $0.id == id }
    }

    public func reconcile(threadID: String, openRequests: [VPRuntimeRequest], resolvedQuestions: [VPRuntimeRequest]) {
        let openIDs = Set(openRequests.map(\.id))
        let previous = trackedOpenQuestions[threadID] ?? [:]

        for (id, prevRequest) in previous where !openIDs.contains(id) {
            if let closed = resolvedQuestions.first(where: { $0.id == id }),
               closed.status == .cancelled,
               let state = drafts[id],
               let summary = state.nonSecretCopyableSummary(for: prevRequest) {
                var list = noticesByThread[threadID] ?? []
                if !list.contains(where: { $0.id == id }) {
                    list.append(WithdrawnDraftNotice(id: id, sourceLabel: prevRequest.sourceLabel, summaryText: summary))
                    noticesByThread[threadID] = list
                }
            }
            drafts[id]?.scrubSecrets(for: prevRequest)
            drafts[id] = nil
        }

        // Retire closed approval notes and delivery errors as well as questions.
        let retired = (openIDsByThread[threadID] ?? []).subtracting(openIDs)
        openIDsByThread[threadID] = openIDs.isEmpty ? nil : openIDs
        for id in retired where !openIDsByThread.values.contains(where: { $0.contains(id) }) {
            drafts[id] = nil
        }
        for request in openRequests {
            _ = draft(for: request)
        }
        let openQuestionMap = Dictionary(
            openRequests.filter { $0.kind == .question }.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        trackedOpenQuestions[threadID] = openQuestionMap

        if let selected = activeSelectionByThread[threadID], !openIDs.contains(selected) {
            activeSelectionByThread[threadID] = openRequests.first?.id
        }
    }
}
