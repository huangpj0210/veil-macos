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
        case .running: VeilTheme.accent
        case .waiting: VeilTheme.warning
        case .interrupted: VeilTheme.danger
        case .pending, .paused: VeilTheme.secondaryText
        }
    }

    public var isLiveAnimating: Bool {
        self == .running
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

    public var progressFraction: CGFloat {
        totalCount > 0 ? CGFloat(completedCount) / CGFloat(totalCount) : 0
    }

    public var pillPreviewText: String {
        if let preview = currentStep?.text.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return preview
        }
        return phase == .completed ? VeilLabels.string("plan.all_completed") : ""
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

    public func activeStepTagText(for phase: PlanPhase) -> String? {
        switch phase {
        case .running: VeilLabels.string("plan.status.running")
        case .waiting: VeilLabels.string("plan.step.waiting")
        case .interrupted: VeilLabels.string("plan.status.interrupted")
        case .paused: VeilLabels.string("plan.status.paused")
        case .pending, .completed: nil
        }
    }
}

/// Compact semantic dot/icon representing the plan's overall execution phase.
public struct PlanStatusDot: View {
    public let phase: PlanPhase
    public let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(phase: PlanPhase, size: CGFloat = 11) {
        self.phase = phase
        self.size = size
    }

    public var body: some View {
        switch phase {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(phase.tint)
        case .interrupted:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(phase.tint)
        case .waiting:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(phase.tint)
        case .running:
            PlanPulseDot(color: phase.tint, size: max(9, size - 1), animated: !reduceMotion)
        case .paused:
            Image(systemName: "pause.circle")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(phase.tint)
        case .pending:
            Circle()
                .strokeBorder(VeilTheme.tertiaryText, lineWidth: 1.5)
                .frame(width: max(8, size - 2), height: max(8, size - 2))
        }
    }
}

/// Tinted capsule badge communicating the current `PlanPhase`.
public struct PlanStatusBadge: View {
    public let phase: PlanPhase

    @Environment(\.colorScheme) private var scheme

    public init(phase: PlanPhase) {
        self.phase = phase
    }

    public var body: some View {
        let dark = scheme == .dark
        HStack(spacing: 5) {
            PlanStatusDot(phase: phase, size: 10.5)
            Text(verbatim: phase.badgeText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(phase.tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(phase.tint.opacity(dark ? 0.16 : 0.11), in: Capsule())
        .overlay(Capsule().strokeBorder(phase.tint.opacity(0.28), lineWidth: 1))
        .fixedSize()
    }
}

/// Segmented step progress bar (<= 12 steps) or continuous progress track (> 12 steps).
public struct PlanSegmentedProgressBar: View {
    public let presentation: PlanPresentation

    public init(presentation: PlanPresentation) {
        self.presentation = presentation
    }

    public var body: some View {
        if presentation.totalCount > 0 {
            if presentation.totalCount <= 12 {
                HStack(spacing: 3) {
                    ForEach(0..<presentation.totalCount, id: \.self) { index in
                        Capsule()
                            .fill(segmentColor(at: index))
                            .frame(height: 3.5)
                    }
                }
            } else {
                GeometryReader { geo in
                    let total = CGFloat(presentation.totalCount)
                    let doneWidth = geo.size.width * presentation.progressFraction
                    let activeWidth = presentation.focusStepIndex != nil
                        ? min(max(0, geo.size.width - doneWidth), max(4, geo.size.width / total))
                        : 0

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(VeilTheme.separator)
                        if doneWidth > 0 {
                            Capsule()
                                .fill(VeilTheme.added)
                                .frame(width: doneWidth)
                        }
                        if activeWidth > 0, presentation.phase != .pending, presentation.phase != .completed {
                            Capsule()
                                .fill(presentation.phase.tint)
                                .frame(width: activeWidth)
                                .offset(x: doneWidth)
                        }
                    }
                }
                .frame(height: 3.5)
            }
        }
    }

    private func segmentColor(at index: Int) -> Color {
        switch presentation.stepState(at: index) {
        case .completed:
            return VeilTheme.added
        case let .active(phase):
            return phase.tint
        case .pending:
            return VeilTheme.separator
        }
    }
}

/// Expanded plan body shared by floating, docked, and timeline plan cards.
public struct PlanExpandedBody: View {
    public let presentation: PlanPresentation
    public let itemID: String
    public let compact: Bool

    @State private var foldCompleted = false

    public init(presentation: PlanPresentation, itemID: String, compact: Bool = false) {
        self.presentation = presentation
        self.itemID = itemID
        self.compact = compact
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PlanSegmentedProgressBar(presentation: presentation)

            ViewThatFits(in: .vertical) {
                stepsList
                ScrollView { stepsList }
                    .scrollIndicators(.never)
            }
        }
        .onChange(of: itemID) {
            foldCompleted = false
        }
        .onChange(of: presentation.canFoldCompleted) { _, canFold in
            if !canFold { foldCompleted = false }
        }
    }

    private var visibleStepIndices: [Int] {
        let all = Array(presentation.steps.indices)
        guard presentation.canFoldCompleted, foldCompleted else { return all }
        return all.filter { presentation.steps[$0].status != .completed }
    }

    private var stepsList: some View {
        let visible = visibleStepIndices
        return VStack(alignment: .leading, spacing: 6) {
            if !presentation.explanation.isEmpty {
                Text(InlineText.attributed(presentation.explanation, size: compact ? 12 : 12.5))
                    .font(.system(size: compact ? 12 : 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if presentation.canFoldCompleted {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        foldCompleted.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: foldCompleted ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                        Text(verbatim: presentation.foldToggleText(folded: foldCompleted))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(VeilTheme.link)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(visible.enumerated()), id: \.element) { position, stepIndex in
                    PlanStepRowView(
                        step: presentation.steps[stepIndex],
                        state: presentation.stepState(at: stepIndex),
                        presentation: presentation,
                        compact: compact,
                        showsConnector: position < visible.count - 1
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PlanStepRowView: View {
    let step: VPPlanStep
    let state: PlanStepVisualState
    let presentation: PlanPresentation
    let compact: Bool
    let showsConnector: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let dark = scheme == .dark
        let fontSize: CGFloat = compact ? 12.5 : 13
        let activePhase: PlanPhase? = {
            if case let .active(phase) = state { return phase }
            return nil
        }()

        HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 2) {
                stepIcon
                    .frame(width: 15, height: 16)
                if showsConnector {
                    Rectangle()
                        .fill(connectorColor)
                        .frame(width: 1, height: 8)
                }
            }
            .padding(.top, 1)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: step.text)
                    .font(.system(size: fontSize, weight: activePhase != nil ? .medium : .regular))
                    .foregroundStyle(textColor)
                    .strikethrough(state == .completed, color: VeilTheme.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !compact, let activePhase, let tag = presentation.activeStepTagText(for: activePhase) {
                    Text(verbatim: tag)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(activePhase.tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(activePhase.tint.opacity(dark ? 0.16 : 0.12), in: Capsule())
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, activePhase != nil ? 8 : 4)
        .padding(.vertical, activePhase != nil ? 6 : 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if let activePhase {
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                shape
                    .fill(activePhase.tint.opacity(dark ? 0.14 : 0.09))
                    .overlay(shape.strokeBorder(activePhase.tint.opacity(0.24), lineWidth: 1))
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(activePhase.tint)
                            .frame(width: 3)
                            .padding(.vertical, 4)
                            .padding(.leading, 1.5)
                    }
            }
        }
    }

    @ViewBuilder
    private var stepIcon: some View {
        switch state {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.added)
        case let .active(phase):
            switch phase {
            case .running:
                PlanActiveRingView(color: phase.tint, size: 13, animated: !reduceMotion)
            case .waiting:
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(phase.tint)
            case .interrupted:
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(phase.tint)
            case .paused:
                Image(systemName: "pause.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(phase.tint)
            case .pending, .completed:
                Image(systemName: "circle")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.tertiaryText)
        }
    }

    private var textColor: Color {
        switch state {
        case .completed: VeilTheme.secondaryText
        case .active: VeilTheme.primaryText
        case .pending: VeilTheme.secondaryText
        }
    }

    private var connectorColor: Color {
        state == .completed ? VeilTheme.added.opacity(0.35) : VeilTheme.separator.opacity(0.75)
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
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let borderColor: Color = switch presentation.phase {
        case .pending, .paused: VeilTheme.border.opacity(0.65)
        default: presentation.phase.tint.opacity(0.30)
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "list.bullet.clipboard")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(presentation.phase.tint)
                Text("item.plan", bundle: .module)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                PlanStatusBadge(phase: presentation.phase)
                Spacer(minLength: 8)
                if presentation.totalCount > 0 {
                    Text(verbatim: "\(presentation.completedCount)/\(presentation.totalCount)")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }

            PlanExpandedBody(presentation: presentation, itemID: item.id, compact: false)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
    }
}
