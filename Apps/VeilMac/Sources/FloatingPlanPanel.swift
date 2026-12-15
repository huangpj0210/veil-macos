import SwiftUI
import VeilProtocol
import VeilUI

/// THR-02. The disclosure stays under the pointer as the list opens away
/// from the composer (up) or from the top of the left gutter (down).
struct PlanPanel: View {
    enum Placement { case docked, floating }

    let item: VPItem
    let threadStatus: VPThreadStatus?
    let placement: Placement
    let maxHeight: CGFloat
    @Binding var expandedPlanID: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    private var floating: Bool { placement == .floating }
    private var isExpanded: Bool { expandedPlanID == item.id }
    private var inset: CGFloat { floating ? 11 : 15 }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        let presentation = PlanPresentation(item: item, threadStatus: threadStatus)
        CappedHeightLayout(maxHeight: maxHeight) {
            VStack(spacing: 0) {
                if isExpanded && !floating { details(presentation) }
                disclosure(presentation)
                if isExpanded && floating { details(presentation) }
            }
        }
        .background {
            if floating {
                FloatingCardSurface()
            } else {
                shape.fill(VeilTheme.background)
                    .overlay(shape.fill(VeilTheme.primaryText.opacity(0.03)))
                    .overlay(shape.strokeBorder(VeilTheme.primaryText.opacity(contrast == .increased ? 0.40 : 0.10)))
            }
        }
        .onChange(of: presentation.phase) { _, phase in
            if phase == .completed && isExpanded { setExpanded(false) }
        }
        .onKeyPress(.escape) {
            guard isExpanded else { return .ignored }
            setExpanded(false)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread.floating_plan")
    }

    private func setExpanded(_ expanded: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            expandedPlanID = expanded ? item.id : nil
        }
    }

    private func disclosure(_ presentation: PlanPresentation) -> some View {
        let action = isExpanded ? Text("plan.floating.collapse") : Text("plan.floating.expand")
        let preview = isExpanded ? "" : presentation.pillPreviewText
        let status = presentation.phase.badgeText
        return Button {
            setExpanded(!isExpanded)
        } label: {
            HStack(spacing: floating ? 6 : 10) {
                PlanSummaryView(presentation: presentation, expanded: isExpanded, compact: floating)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovered ? VeilTheme.primaryText : VeilTheme.composerSecondaryText)
                    .rotationEffect(.degrees(isExpanded == floating ? 180 : 0))
            }
            .padding(.horizontal, inset)
            .padding(.vertical, floating ? 9 : 10)
            .background(hovered ? VeilTheme.primaryText.opacity(0.05) : .clear, in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovered = $0 }
        .help(action)
        .accessibilityLabel(presentation.totalCount > 0
            ? Text("plan.floating.progress \(presentation.completedCount) \(presentation.totalCount)")
            : Text("plan.floating.title"))
        .accessibilityValue(preview.isEmpty || presentation.phase == .completed
            ? Text(verbatim: status)
            : Text("plan.floating.status \(status) \(preview)"))
        .accessibilityHint(action)
        .accessibilityIdentifier("thread.floating_plan.toggle")
    }

    private func details(_ presentation: PlanPresentation) -> some View {
        PlanExpandedBody(presentation: presentation, itemID: item.id, compact: floating)
            .padding(.vertical, floating ? 10 : 13)
            .overlay(alignment: floating ? .top : .bottom) {
                Rectangle().fill(VeilTheme.primaryText.opacity(0.10)).frame(height: 1)
            }
            .padding(.horizontal, inset)
            .transition(.opacity)
    }
}
