import SwiftUI
import VeilProtocol

/// High-level execution state derived from plan steps and the owning thread's status.
public enum PlanPhase: Equatable, Sendable {
    case pending
    case running
    case waiting
    case interrupted
    case paused
    case completed

    public var tint: Color {
        switch self {
        case .completed: VeilTheme.added
        case .running: VeilTheme.link
        case .waiting: VeilTheme.warning
        case .interrupted: VeilTheme.danger
        case .pending, .paused: VeilTheme.secondaryText
        }
    }

    public var badgeText: String {
        switch self {
        case .pending: VeilLabels.string("plan.status.pending")
        case .running: VeilLabels.string("plan.status.running")
        case .waiting: VeilLabels.string("plan.status.waiting")
        case .interrupted: VeilLabels.string("plan.status.interrupted")
        case .paused: VeilLabels.string("plan.status.paused")
        case .completed: VeilLabels.string("plan.status.completed")
        }
    }
}

/// Visual role for a single step row inside a plan list.
public enum PlanStepVisualState: Equatable, Sendable {
    case completed
    case active(PlanPhase)
    case pending

    var phase: PlanPhase {
        switch self {
        case .completed: .completed
        case let .active(phase): phase
        case .pending: .pending
        }
    }
}

/// Shared presentation model for floating, docked, and inline timeline plan cards.
public struct PlanPresentation: Equatable, Sendable {
    public let steps: [VPPlanStep]
    public let completedCount: Int
    public let totalCount: Int
    public let explanation: String
    public let phase: PlanPhase
    public let focusStepIndex: Int?

    public init(item: VPItem, threadStatus: VPThreadStatus? = nil) {
        let steps = item.plan.steps
        let completedCount = steps.filter { $0.status == .completed }.count
        let totalCount = steps.count
        let inProgressIndex = steps.firstIndex(where: { $0.status == .inProgress })
        let firstUnfinishedIndex = steps.firstIndex(where: { $0.status != .completed })

        self.steps = steps
        self.completedCount = completedCount
        self.totalCount = totalCount
        self.explanation = item.plan.explanation.trimmingCharacters(in: .whitespacesAndNewlines)

        if totalCount > 0, completedCount == totalCount {
            self.phase = .completed
            self.focusStepIndex = nil
        } else if item.status == .interrupted
            || item.status == .failed
            || threadStatus.map({ [.interrupted, .failed, .limited, .cannotRun].contains($0) }) == true {
            self.phase = .interrupted
            self.focusStepIndex = inProgressIndex ?? firstUnfinishedIndex
        } else if threadStatus.map({ [.waitingApproval, .waitingAnswer, .waitingGate, .waitingHandback].contains($0) }) == true {
            self.phase = .waiting
            self.focusStepIndex = inProgressIndex ?? firstUnfinishedIndex
        } else if threadStatus.map({ [.running, .starting, .preparing].contains($0) }) == true {
            if inProgressIndex != nil || completedCount > 0 || threadStatus == .running {
                self.phase = .running
                self.focusStepIndex = inProgressIndex ?? firstUnfinishedIndex
            } else {
                self.phase = .pending
                self.focusStepIndex = nil
            }
        } else if inProgressIndex != nil || completedCount > 0 {
            self.phase = .paused
            self.focusStepIndex = inProgressIndex
        } else {
            self.phase = .pending
            self.focusStepIndex = nil
        }
    }

    public var currentStep: VPPlanStep? {
        if let focusStepIndex, steps.indices.contains(focusStepIndex) {
            return steps[focusStepIndex]
        }
        return steps.first(where: { $0.status != .completed })
    }

    public var canFoldCompleted: Bool {
        completedCount >= 2 && completedCount < totalCount
    }

    /// Keep short plans intact. In long plans leave room for work still to come.
    var foldsCompletedByDefault: Bool { canFoldCompleted && completedCount >= 4 }

    func visibleStepIndices(folded: Bool) -> [Int] {
        guard canFoldCompleted && folded else { return Array(steps.indices) }
        return steps.indices.filter { steps[$0].status != .completed }
    }

    public var progressFraction: CGFloat {
        totalCount > 0 ? CGFloat(completedCount) / CGFloat(totalCount) : 0
    }

    public var pillPreviewText: String {
        if let preview = currentStep?.text.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return preview
        }
        return phase == .completed ? VeilLabels.string("plan.all_completed") : explanation
    }

    public func stepState(at index: Int) -> PlanStepVisualState {
        guard steps.indices.contains(index) else { return .pending }
        if steps[index].status == .completed {
            return .completed
        }
        if index == focusStepIndex, phase != .pending, phase != .completed {
            return .active(phase)
        }
        return .pending
    }

    public func foldToggleText(folded: Bool) -> String {
        folded
            ? VeilLabels.string("plan.step.show_completed \(completedCount)")
            : VeilLabels.string("plan.step.fold_completed \(completedCount)")
    }
}

/// One marker per step. In the collapsed view the current marker moves into the summary.
private struct PlanMarker: View {
    let phase: PlanPhase

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            switch phase {
            case .running:
                PlanActiveRingView(color: phase.tint, size: 14, animated: !reduceMotion)
            case .waiting:
                Image(systemName: "hand.raised.fill")
            case .paused:
                Image(systemName: "pause.circle.fill")
            case .interrupted:
                Image(systemName: "exclamationmark.circle.fill")
            case .completed:
                Image(systemName: "checkmark.circle.fill")
            case .pending:
                Circle()
                    .strokeBorder(VeilTheme.primaryText.opacity(contrast == .increased ? 0.72 : 0.49), lineWidth: 1.25)
                    .frame(width: 11, height: 11)
            }
        }
        .font(.system(size: 14))
        .foregroundStyle(phase.tint)
        .frame(width: 16, height: 18)
        .accessibilityHidden(true)
    }
}

/// THR-02. The preview yields space first, keeping the count and disclosure visible.
public struct PlanSummaryView: View {
    public let presentation: PlanPresentation
    public let expanded: Bool
    public let compact: Bool

    public init(presentation: PlanPresentation, expanded: Bool, compact: Bool = false) {
        self.presentation = presentation
        self.expanded = expanded
        self.compact = compact
    }

    public var body: some View {
        let phase = presentation.phase
        HStack(spacing: compact ? 6 : 9) {
            if expanded {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        checklist
                        Text("item.plan", bundle: .module)
                            .fontWeight(.semibold)
                            .foregroundStyle(VeilTheme.primaryText)
                        Text(verbatim: phase.badgeText)
                    }
                    HStack(spacing: 6) {
                        checklist
                        Text(verbatim: phase.badgeText)
                    }
                    Text(verbatim: phase.badgeText)
                }
                .font(.callout)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let preview = presentation.pillPreviewText
                PlanMarker(phase: phase)
                Text(verbatim: preview.isEmpty ? phase.badgeText : preview)
                    .font(compact ? .subheadline : .body)
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if presentation.totalCount > 0 {
                HStack(spacing: 6) {
                    if !expanded && !compact {
                        if phase == .running || phase == .completed {
                            Text("item.plan", bundle: .module)
                        } else {
                            Text(verbatim: phase.badgeText)
                        }
                    }
                    Text(verbatim: "\(presentation.completedCount)/\(presentation.totalCount)")
                        .monospacedDigit()
                }
                .font(compact ? .subheadline : .callout)
                .fixedSize()
            }
        }
        .foregroundStyle(VeilTheme.composerSecondaryText)
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    }

    private var checklist: some View {
        Image(systemName: "checklist")
            .font(.system(size: 13, weight: .medium))
            .frame(width: 16)
            .accessibilityHidden(true)
    }
}

/// The step list is only scrollable when it exhausts the panel's height budget.
public struct PlanExpandedBody: View {
    public let presentation: PlanPresentation
    public let itemID: String
    public let compact: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var foldOverride: Bool?
    @State private var foldHovered = false

    public init(presentation: PlanPresentation, itemID: String, compact: Bool = false) {
        self.presentation = presentation
        self.itemID = itemID
        self.compact = compact
    }

    public var body: some View {
        let folded = foldOverride ?? presentation.foldsCompletedByDefault
        let visible = presentation.visibleStepIndices(folded: folded)
        VStack(alignment: .leading, spacing: 6) {
            if presentation.canFoldCompleted { foldButton(folded: folded) }
            ViewThatFits(in: .vertical) {
                stepsList(visible)
                ScrollViewReader { proxy in
                    ScrollView { stepsList(visible) }
                        .scrollBounceBehavior(.basedOnSize)
                        .onChange(of: presentation.focusStepIndex, initial: true) { old, index in
                            // A manual reveal starts at the top so the finished work is visible.
                            guard let index, old != index || foldOverride == nil else { return }
                            proxy.scrollTo(index)
                        }
                }
            }
            .id(folded)
        }
        .onChange(of: itemID) { foldOverride = nil }
        .onChange(of: presentation.canFoldCompleted) { _, canFold in
            if !canFold { foldOverride = nil }
        }
    }

    private func stepsList(_ visible: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !presentation.explanation.isEmpty {
                Text(InlineText.attributed(presentation.explanation, size: compact ? 12 : 13))
                    .font(compact ? .subheadline : .body)
                    .foregroundStyle(VeilTheme.composerSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, visible.isEmpty ? 0 : 10)
            }
            ForEach(visible, id: \.self) { index in
                PlanStepRowView(
                    step: presentation.steps[index],
                    state: presentation.stepState(at: index),
                    compact: compact,
                    showsConnector: index != visible.last
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func foldButton(folded: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                foldOverride = !folded
            }
        } label: {
            HStack(spacing: compact ? 6 : 9) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(folded ? 0 : 90))
                    .frame(width: 16)
                Text(verbatim: presentation.foldToggleText(folded: folded))
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(foldHovered ? VeilTheme.primaryText : VeilTheme.composerSecondaryText)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { foldHovered = $0 }
        .accessibilityIdentifier("thread.floating_plan.completed")
    }
}

private struct PlanStepRowView: View {
    let step: VPPlanStep
    let state: PlanStepVisualState
    let compact: Bool
    let showsConnector: Bool

    private var isActive: Bool {
        if case .active = state { return true }
        return false
    }

    var body: some View {
        HStack(alignment: .top, spacing: compact ? 6 : 9) {
            PlanMarker(phase: state.phase)
            Text(verbatim: step.text)
                .font((compact ? Font.subheadline : .body).weight(isActive ? .medium : .regular))
                .foregroundStyle(isActive ? VeilTheme.primaryText : VeilTheme.composerSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                .accessibilityLabel(Text(verbatim: step.text))
                .accessibilityValue(Text(verbatim: state.phase.badgeText))
        }
        .padding(.bottom, showsConnector ? (compact ? 8 : 11) : 0)
        .background(alignment: .topLeading) {
            // Let the connector follow the full height of wrapped text.
            if showsConnector {
                Rectangle()
                    .fill(VeilTheme.primaryText.opacity(0.14))
                    .frame(width: 1)
                    .padding(.top, 18)
                    .frame(width: 16)
            }
        }
    }
}

/// Inline plan card rendered inside the conversation timeline.
public struct PlanCardView: View {
    let item: VPItem
    let threadStatus: VPThreadStatus?

    public init(_ item: VPItem, threadStatus: VPThreadStatus? = nil) {
        self.item = item
        self.threadStatus = threadStatus
    }

    public var body: some View {
        let presentation = PlanPresentation(item: item, threadStatus: threadStatus)
        VStack(alignment: .leading, spacing: 12) {
            PlanSummaryView(presentation: presentation, expanded: true)
            PlanExpandedBody(presentation: presentation, itemID: item.id)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius))
    }
}
