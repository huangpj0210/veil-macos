import SwiftUI
import VeilProtocol
import VeilUI

/// Floating plan card anchored at the top-left of the conversation pane's left
/// blank gutter when wide enough.
struct FloatingPlanOverlay: View {
    let item: VPItem
    let threadStatus: VPThreadStatus?
    let availableHeight: CGFloat
    let leading: CGFloat
    let top: CGFloat
    let cardWidth: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCollapsed = false
    @State private var headerHovered = false
    @State private var pillHovered = false

    private var presentation: PlanPresentation {
        PlanPresentation(item: item, threadStatus: threadStatus)
    }

    private var accessibilityProgressLabel: Text {
        presentation.totalCount > 0
            ? Text("plan.floating.progress \(presentation.completedCount) \(presentation.totalCount)")
            : Text("plan.floating.title")
    }

    var body: some View {
        let maxCardHeight = max(160, availableHeight - top - FloatingPlanLayout.bottomInset)
        ZStack(alignment: .topLeading) {
            if isCollapsed {
                compactPill
            } else {
                CappedHeightLayout(maxHeight: maxCardHeight) {
                    expandedCard
                        .frame(width: cardWidth)
                }
            }
        }
        .padding(.top, top)
        .padding(.leading, leading)
        .onAppear {
            isCollapsed = presentation.phase == .completed
        }
        .onChange(of: item.id) {
            isCollapsed = presentation.phase == .completed
        }
        .onChange(of: presentation.phase) { oldPhase, newPhase in
            guard oldPhase != newPhase else { return }
            if newPhase == .completed {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    isCollapsed = true
                }
            } else if oldPhase == .completed, newPhase == .running || newPhase == .waiting {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    isCollapsed = false
                }
            }
        }
    }

    private var expandedCard: some View {
        let shape = RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
        let semanticBorder: Color = switch presentation.phase {
        case .pending, .paused: .clear
        default: presentation.phase.tint.opacity(0.28)
        }

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    isCollapsed = true
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "list.bullet.clipboard")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(presentation.phase.tint)
                    Text("plan.floating.title")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    PlanStatusBadge(phase: presentation.phase)
                    Spacer(minLength: 4)
                    if presentation.totalCount > 0 {
                        Text(verbatim: "\(presentation.completedCount)/\(presentation.totalCount)")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(headerHovered ? VeilTheme.rowHover.opacity(0.65) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { headerHovered = $0 }
            .padding(.horizontal, -6)
            .padding(.top, -4)
            .help(Text("plan.floating.collapse"))
            .accessibilityLabel(Text("plan.floating.collapse"))
            .accessibilityIdentifier("thread.floating_plan.toggle")

            PlanExpandedBody(presentation: presentation, itemID: item.id, compact: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { FloatingCardSurface() }
        .overlay {
            if semanticBorder != .clear {
                shape.strokeBorder(semanticBorder, lineWidth: 1)
            }
        }
        .accessibilityIdentifier("thread.floating_plan")
    }

    private var compactPill: some View {
        let preview = presentation.pillPreviewText
        let countTint = presentation.phase == .pending || presentation.phase == .paused
            ? VeilTheme.secondaryText
            : presentation.phase.tint

        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                isCollapsed = false
            }
        } label: {
            HStack(spacing: 6) {
                PlanStatusDot(phase: presentation.phase, size: 10.5)
                Text("plan.floating.title")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize()
                if !preview.isEmpty {
                    Text(verbatim: "·")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                    Text(verbatim: preview)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if presentation.totalCount > 0 {
                    Text(verbatim: "\(presentation.completedCount)/\(presentation.totalCount)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(countTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(countTint.opacity(0.14), in: Capsule())
                        .fixedSize()
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                if presentation.totalCount > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(VeilTheme.separator.opacity(0.45))
                            Rectangle()
                                .fill(presentation.phase.tint)
                                .frame(width: geo.size.width * presentation.progressFraction)
                        }
                    }
                    .frame(height: 2)
                }
            }
            .clipShape(Capsule())
            .background {
                FloatingCardSurface(cornerRadius: 999)
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                pillHovered ? presentation.phase.tint.opacity(0.45) : presentation.phase.tint.opacity(0.24),
                                lineWidth: 1
                            )
                    }
            }
            .frame(maxWidth: cardWidth, alignment: .leading)
        }
        .buttonStyle(.plain)
        .onHover { pillHovered = $0 }
        .help(Text("plan.floating.expand"))
        .accessibilityLabel(accessibilityProgressLabel)
        .accessibilityIdentifier("thread.floating_plan.toggle")
    }
}

/// Collapsible plan bar docked directly above the composer when the left gutter
/// is too narrow, expanding upwards on click.
struct DockedPlanPanel: View {
    let item: VPItem
    let threadStatus: VPThreadStatus?
    let maxExpandedHeight: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    @State private var headerHovered = false

    private var presentation: PlanPresentation {
        PlanPresentation(item: item, threadStatus: threadStatus)
    }

    private var accessibilityProgressLabel: Text {
        presentation.totalCount > 0
            ? Text("plan.floating.progress \(presentation.completedCount) \(presentation.totalCount)")
            : Text("plan.floating.title")
    }

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 12,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: 12,
            style: .continuous
        )
        let currentPreview = presentation.pillPreviewText
        let borderColor: Color = switch presentation.phase {
        case .pending, .paused: VeilTheme.border
        default: presentation.phase.tint.opacity(0.32)
        }

        VStack(alignment: .leading, spacing: 0) {
            if presentation.totalCount > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(VeilTheme.separator.opacity(0.45))
                        Rectangle()
                            .fill(presentation.phase.tint)
                            .frame(width: geo.size.width * presentation.progressFraction)
                    }
                }
                .frame(height: 2)
            }

            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    PlanStatusDot(phase: presentation.phase, size: 11)
                    Text("plan.floating.title")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    PlanStatusBadge(phase: presentation.phase)
                    if !isExpanded, !currentPreview.isEmpty {
                        Text(verbatim: "·")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                        Text(verbatim: currentPreview)
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    if presentation.totalCount > 0 {
                        Text(verbatim: "\(presentation.completedCount)/\(presentation.totalCount)")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(headerHovered ? VeilTheme.rowHover.opacity(0.45) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { headerHovered = $0 }
            .help(Text(isExpanded ? "plan.floating.collapse" : "plan.floating.expand"))
            .accessibilityLabel(accessibilityProgressLabel)
            .accessibilityIdentifier("thread.floating_plan.toggle")

            if isExpanded {
                CappedHeightLayout(maxHeight: maxExpandedHeight) {
                    VStack(alignment: .leading, spacing: 8) {
                        PlanExpandedBody(presentation: presentation, itemID: item.id, compact: false)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                }
                .transition(.opacity)
            }
        }
        .background(VeilTheme.surface)
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: 1)
                .padding(.bottom, -1)
        }
        .clipShape(shape)
        .accessibilityIdentifier("thread.floating_plan")
    }
}
