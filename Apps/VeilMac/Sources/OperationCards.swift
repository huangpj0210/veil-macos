import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// Read-only grouped cards for Git and Docker command results within an activity group.
struct OperationCards: View {
    let items: [VPItem]

    private var groups: [OperationGroup] {
        OperationGroup.build(from: items.compactMap { OperationPreview(item: $0) })
    }

    var body: some View {
        let grouped = groups
        if !grouped.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(grouped) { group in
                    OperationGroupCard(group: group)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: - Grouping & Family Visual Identity

private enum OperationFamilyStyle {
    case git
    case docker
    case other

    init(familyKey: String) {
        switch familyKey {
        case "git": self = .git
        case "docker": self = .docker
        default: self = .other
        }
    }

    var symbolName: String {
        switch self {
        case .git: "arrow.triangle.branch"
        case .docker: "shippingbox.fill"
        case .other: "terminal"
        }
    }

    var accent: Color {
        switch self {
        case .git: VeilTheme.warning
        case .docker: VeilTheme.badge
        case .other: VeilTheme.secondaryText
        }
    }
}

private struct OperationGroup: Identifiable {
    let id: String
    let style: OperationFamilyStyle
    let title: String
    let operations: [OperationPreview]

    var failedCount: Int { operations.filter(\.failed).count }
    var runningCount: Int { operations.filter(\.running).count }
    var hasFailure: Bool { failedCount > 0 }

    static func build(from previews: [OperationPreview]) -> [OperationGroup] {
        var order: [String] = []
        var buckets: [String: (title: String, items: [OperationPreview])] = [:]
        for preview in previews {
            let trimmed = preview.family.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = (trimmed.isEmpty ? preview.family : trimmed, [])
            }
            buckets[key]?.items.append(preview)
        }
        return order.compactMap { key in
            guard let bucket = buckets[key] else { return nil }
            return OperationGroup(
                id: key,
                style: OperationFamilyStyle(familyKey: key),
                title: bucket.title,
                operations: bucket.items
            )
        }
    }
}

// MARK: - Group Card

private struct OperationGroupCard: View {
    private static let collapsedLimit = 3

    let group: OperationGroup

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.veilFontScale) private var fontScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var expandedOperations: Set<String> = []
    @State private var showsAllOperations = false
    @State private var copiedOperationID: String?
    @State private var copyToken = 0

    private var typeScale: CGFloat {
        fontScale * VeilDynamicType.multiplier(for: dynamicTypeSize)
    }

    private func scaled(_ base: CGFloat) -> CGFloat {
        (base * typeScale).rounded()
    }

    private var hasOverflow: Bool {
        group.operations.count > Self.collapsedLimit
    }

    private var visibleOperations: [OperationPreview] {
        guard hasOverflow, !showsAllOperations else { return group.operations }
        return Array(group.operations.prefix(Self.collapsedLimit))
    }

    private var hiddenCount: Int {
        max(0, group.operations.count - visibleOperations.count)
    }

    private var hiddenFailedCount: Int {
        guard hasOverflow, !showsAllOperations else { return 0 }
        return group.operations.dropFirst(Self.collapsedLimit).filter(\.failed).count
    }

    private var borderColor: Color {
        if group.hasFailure {
            return VeilTheme.danger.opacity(contrast == .increased ? 0.8 : (colorScheme == .dark ? 0.55 : 0.45))
        }
        return contrast == .increased ? VeilTheme.secondaryText.opacity(0.6) : VeilTheme.border
    }

    private var headerTint: Color {
        let base = group.hasFailure ? VeilTheme.danger : group.style.accent
        return base.opacity(colorScheme == .dark ? 0.09 : 0.055)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(group.hasFailure ? VeilTheme.danger : group.style.accent)
                .frame(height: 2)
                .accessibilityHidden(true)

            header
                .background(headerTint)

            Rectangle()
                .fill(VeilTheme.separator)
                .frame(height: 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visibleOperations.enumerated()), id: \.element.id) { index, operation in
                    if index > 0 {
                        Rectangle()
                            .fill(VeilTheme.separator.opacity(0.75))
                            .frame(height: 1)
                            .padding(.leading, 12)
                            .accessibilityHidden(true)
                    }
                    OperationRow(
                        operation: operation,
                        familyStyle: group.style,
                        isExpanded: expandedOperations.contains(operation.id),
                        isCopied: copiedOperationID == operation.id,
                        typeScale: typeScale,
                        onToggleDetails: { toggleDetails(for: operation.id) },
                        onCopyRevision: { revision in copyRevision(revision, for: operation.id) }
                    )
                }
            }

            if hasOverflow {
                Rectangle()
                    .fill(VeilTheme.separator.opacity(0.75))
                    .frame(height: 1)
                    .accessibilityHidden(true)
                overflowToggle
            }
        }
        .background(VeilTheme.surface, in: shape)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(borderColor, lineWidth: group.hasFailure || contrast == .increased ? 1.25 : 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("operation.group.\(group.id)")
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                headerIdentity.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 6)
                headerStatusSummary.fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                headerIdentity
                headerStatusSummary
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var headerIdentity: some View {
        HStack(spacing: 7) {
            Image(systemName: group.style.symbolName)
                .font(.system(size: scaled(11), weight: .semibold))
                .foregroundStyle(group.style.accent)
                .frame(width: 22, height: 22)
                .background(
                    group.style.accent.opacity(colorScheme == .dark ? 0.2 : 0.13),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .accessibilityHidden(true)

            Text(verbatim: group.title)
                .font(.system(size: scaled(12.5), weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)

            Text(verbatim: String(group.operations.count))
                .font(.system(size: scaled(10.5), weight: .medium).monospacedDigit())
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 1.5)
                .background(VeilTheme.background.opacity(colorScheme == .dark ? 0.55 : 0.85), in: Capsule())
                .overlay(Capsule().strokeBorder(VeilTheme.border.opacity(0.8), lineWidth: 0.75))
        }
    }

    private var headerStatusSummary: some View {
        HStack(spacing: 6) {
            if group.failedCount > 0 {
                statusCountBadge(
                    symbol: "xmark.circle.fill",
                    count: group.failedCount,
                    tint: VeilTheme.danger,
                    accessibilityTitle: VeilLabels.status(.failed)
                )
            }
            if group.runningCount > 0 {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 11, height: 11)
                    Text(verbatim: String(group.runningCount))
                        .font(.system(size: scaled(10.5), weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(group.style.accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(group.style.accent.opacity(colorScheme == .dark ? 0.2 : 0.12), in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: [VeilLabels.status(.running), String(group.runningCount)].joined(separator: " ")))
            }
            if !group.hasFailure && group.runningCount == 0 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: scaled(12), weight: .medium))
                    .foregroundStyle(VeilTheme.added)
                    .accessibilityLabel(Text("action.done"))
            }
        }
    }

    private func statusCountBadge(symbol: String, count: Int, tint: Color, accessibilityTitle: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: scaled(10.5), weight: .semibold))
            Text(verbatim: String(count))
                .font(.system(size: scaled(10.5), weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(colorScheme == .dark ? 0.22 : 0.13), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [accessibilityTitle, String(count)].joined(separator: " ")))
    }

    private var overflowToggle: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                showsAllOperations.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: showsAllOperations ? "chevron.up" : "chevron.down")
                    .font(.system(size: scaled(10), weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .accessibilityHidden(true)

                if showsAllOperations {
                    Text("usage.other.hint_open")
                        .font(.system(size: scaled(11.5), weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                } else {
                    Text("usage.list.more_windows \(hiddenCount)")
                        .font(.system(size: scaled(11.5), weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeilTheme.secondaryText)
                }

                if hiddenFailedCount > 0 {
                    statusCountBadge(
                        symbol: "xmark.circle.fill",
                        count: hiddenFailedCount,
                        tint: VeilTheme.danger,
                        accessibilityTitle: VeilLabels.status(.failed)
                    )
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 0))
        .accessibilityIdentifier("operation.group.\(group.id).overflow")
    }

    private func toggleDetails(for id: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            if expandedOperations.contains(id) {
                expandedOperations.remove(id)
            } else {
                expandedOperations.insert(id)
            }
        }
    }

    private func copyRevision(_ revision: String, for id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(revision, forType: .string)
        copyToken += 1
        let activeToken = copyToken
        copiedOperationID = id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copyToken == activeToken, copiedOperationID == id {
                copiedOperationID = nil
            }
        }
    }
}

// MARK: - Operation Row

private struct OperationRow: View {
    let operation: OperationPreview
    let familyStyle: OperationFamilyStyle
    let isExpanded: Bool
    let isCopied: Bool
    let typeScale: CGFloat
    let onToggleDetails: () -> Void
    let onCopyRevision: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hoveringRow = false
    @State private var hoveringRevision = false

    private func scaled(_ base: CGFloat) -> CGFloat {
        (base * typeScale).rounded()
    }

    private var hasDetails: Bool { !operation.details.isEmpty }

    private var trimmedRevision: String? {
        guard let raw = operation.revision?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private var shortRevision: String? {
        guard let rev = trimmedRevision else { return nil }
        return rev.count > 10 ? String(rev.prefix(7)) : rev
    }

    private var rowBackground: Color {
        if operation.failed {
            return VeilTheme.danger.opacity(colorScheme == .dark ? (hoveringRow ? 0.16 : 0.11) : (hoveringRow ? 0.1 : 0.065))
        }
        return (hasDetails && hoveringRow) ? VeilTheme.rowHover.opacity(0.75) : Color.clear
    }

    private var statusAccessibilityText: String {
        if operation.running { return VeilLabels.status(.running) }
        if operation.failed { return VeilLabels.status(.failed) }
        return String(localized: "action.done")
    }

    private var rowAccessibilitySummary: String {
        [statusAccessibilityText, operation.action, operation.headline]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                mainSummaryArea

                if let fullRevision = trimmedRevision, let displayRevision = shortRevision {
                    revisionButton(full: fullRevision, display: displayRevision)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8.5)
            .background(rowBackground)
            .overlay(alignment: .leading) {
                if operation.failed {
                    Rectangle()
                        .fill(VeilTheme.danger)
                        .frame(width: 3)
                        .accessibilityHidden(true)
                }
            }
            .onHover { hoveringRow = $0 }

            if hasDetails && isExpanded {
                detailsDrawer
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                    .padding(.top, 2)
                    .background(operation.failed ? VeilTheme.danger.opacity(colorScheme == .dark ? 0.08 : 0.045) : Color.clear)
                    .overlay(alignment: .leading) {
                        if operation.failed {
                            Rectangle()
                                .fill(VeilTheme.danger)
                                .frame(width: 3)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var mainSummaryArea: some View {
        if hasDetails {
            Button(action: onToggleDetails) {
                summaryContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: rowAccessibilitySummary))
            .accessibilityAddTraits(isExpanded ? .isSelected : [])
        } else {
            summaryContent
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(verbatim: rowAccessibilitySummary))
        }
    }

    private var summaryContent: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 8) {
                statusSymbol
                actionBadge.fixedSize()
                if !operation.headline.isEmpty {
                    headlineText(singleLine: true)
                }
                Spacer(minLength: 4)
                if hasDetails { disclosureChevron }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 8) {
                    statusSymbol
                    actionBadge
                    Spacer(minLength: 4)
                    if hasDetails { disclosureChevron }
                }
                if !operation.headline.isEmpty {
                    headlineText(singleLine: false)
                        .padding(.leading, 22)
                }
            }
        }
    }

    @ViewBuilder
    private var statusSymbol: some View {
        if operation.running {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.82)
                .frame(width: 14, height: 14)
                .accessibilityLabel(Text(verbatim: VeilLabels.status(.running)))
        } else if operation.failed {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: scaled(12.5), weight: .semibold))
                .foregroundStyle(VeilTheme.danger)
                .frame(width: 14, height: 14)
                .accessibilityLabel(Text(verbatim: VeilLabels.status(.failed)))
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: scaled(12.5), weight: .medium))
                .foregroundStyle(VeilTheme.added)
                .frame(width: 14, height: 14)
                .accessibilityLabel(Text("action.done"))
        }
    }

    private var actionBadge: some View {
        let tint = operation.failed ? VeilTheme.danger : familyStyle.accent
        let textColor = operation.failed ? VeilTheme.danger : VeilTheme.primaryText
        let fillColor = operation.failed
            ? VeilTheme.danger.opacity(colorScheme == .dark ? 0.2 : 0.12)
            : VeilTheme.inlineCode
        let strokeColor = operation.failed
            ? VeilTheme.danger.opacity(contrast == .increased ? 0.7 : 0.35)
            : tint.opacity(contrast == .increased ? 0.55 : 0.24)

        return Text(verbatim: operation.action)
            .font(.system(size: scaled(11.5), weight: .semibold, design: .monospaced))
            .foregroundStyle(textColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(fillColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: 0.75)
            )
    }

    private func headlineText(singleLine: Bool) -> some View {
        Text(verbatim: operation.headline)
            .font(.system(size: scaled(12.5), weight: operation.failed ? .medium : .regular))
            .foregroundStyle(VeilTheme.primaryText)
            .lineLimit(singleLine ? 1 : (isExpanded ? nil : 2))
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: singleLine, vertical: true)
    }

    private var disclosureChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: scaled(9.5), weight: .semibold))
            .foregroundStyle(VeilTheme.tertiaryText)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)
    }

    private func revisionButton(full: String, display: String) -> some View {
        Button {
            onCopyRevision(full)
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: display)
                    .font(.system(size: scaled(11), weight: .medium, design: .monospaced))
                    .foregroundStyle(isCopied ? VeilTheme.added : VeilTheme.secondaryText)
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: scaled(9.5), weight: .semibold))
                    .foregroundStyle(isCopied ? VeilTheme.added : VeilTheme.tertiaryText)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                hoveringRevision ? VeilTheme.surfaceRaised : VeilTheme.background.opacity(colorScheme == .dark ? 0.65 : 0.9),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isCopied ? VeilTheme.added.opacity(0.45) : (hoveringRevision ? VeilTheme.secondaryText.opacity(0.4) : VeilTheme.border),
                        lineWidth: 0.85
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hoveringRevision = $0 }
        .help(isCopied ? Text("settings.copied") : Text(verbatim: full))
        .accessibilityLabel(Text(isCopied ? "settings.copied" : "browser.devtools.copy"))
        .accessibilityValue(Text(verbatim: full))
        .accessibilityIdentifier("operation.revision.\(operation.id)")
    }

    private var detailsDrawer: some View {
        let linesContent = VStack(alignment: .leading, spacing: 3.5) {
            ForEach(Array(operation.details.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.system(size: scaled(11.5), design: .monospaced))
                    .foregroundStyle(operation.failed ? VeilTheme.primaryText : VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)

        let drawerShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let drawerBg = operation.failed
            ? VeilTheme.danger.opacity(colorScheme == .dark ? 0.1 : 0.06)
            : VeilTheme.codeBackground
        let drawerBorder = operation.failed
            ? VeilTheme.danger.opacity(contrast == .increased ? 0.65 : 0.3)
            : VeilTheme.border

        return ViewThatFits(in: .vertical) {
            linesContent.fixedSize(horizontal: false, vertical: true)
            ScrollView {
                linesContent
            }
            .frame(height: 220)
        }
        .frame(maxHeight: 220)
        .background(drawerBg, in: drawerShape)
        .overlay(drawerShape.strokeBorder(drawerBorder, lineWidth: 0.85))
    }
}
