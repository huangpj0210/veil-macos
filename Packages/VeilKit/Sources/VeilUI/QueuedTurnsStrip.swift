import SwiftUI

/// Compact row data for a message waiting in the thread's execution queue.
public struct QueuedTurnDisplay: Identifiable, Equatable, Sendable {
    public let id: String
    public let preview: String
    public let attachmentCount: Int
    public let routeLabel: String?
    public let isCompaction: Bool

    public init(
        id: String,
        preview: String,
        attachmentCount: Int = 0,
        routeLabel: String? = nil,
        isCompaction: Bool = false
    ) {
        self.id = id
        self.preview = preview
        self.attachmentCount = attachmentCount
        self.routeLabel = routeLabel
        self.isCompaction = isCompaction
    }
}

/// Interactive list of pending queued prompts rendered directly above the composer.
public struct QueuedTurnsStrip: View {
    public let items: [QueuedTurnDisplay]
    public let canSteer: Bool
    public var onSteer: ((String) -> Void)?
    public let onCancel: (String) -> Void

    public init(
        items: [QueuedTurnDisplay],
        canSteer: Bool = false,
        onSteer: ((String) -> Void)? = nil,
        onCancel: @escaping (String) -> Void
    ) {
        self.items = items
        self.canSteer = canSteer
        self.onSteer = onSteer
        self.onCancel = onCancel
    }

    public var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    RequestIconBadge(systemName: "clock.fill", tint: VeilTheme.accent)
                    Text("queue.header \(items.count)", bundle: .module)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 4)
                    Text("queue.hint.auto_run", bundle: .module)
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }

                let rows = VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        QueuedTurnRowView(
                            index: idx + 1,
                            item: item,
                            canSteer: canSteer && !item.isCompaction,
                            onSteer: onSteer,
                            onCancel: onCancel
                        )
                    }
                }

                if items.count > 3 {
                    ScrollView {
                        rows
                    }
                    .frame(maxHeight: 168)
                } else {
                    rows
                }
            }
            .padding(12)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
                    .strokeBorder(VeilTheme.border)
            )
        }
    }
}

private struct QueuedTurnRowView: View {
    let index: Int
    let item: QueuedTurnDisplay
    let canSteer: Bool
    let onSteer: ((String) -> Void)?
    let onCancel: (String) -> Void

    @State private var hovered = false
    @State private var cancelHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(index)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            Group {
                if !item.preview.isEmpty {
                    Text(verbatim: item.preview)
                } else if item.attachmentCount > 0 {
                    Text("queue.attachments_only \(item.attachmentCount)", bundle: .module)
                } else {
                    Text(verbatim: VeilLabels.status(.queued))
                }
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(VeilTheme.primaryText)
            .lineLimit(2)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)

            if !item.preview.isEmpty && item.attachmentCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 10))
                    Text(verbatim: "\(item.attachmentCount)")
                        .font(.system(size: 11, design: .monospaced))
                }
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(VeilTheme.rowSelected, in: Capsule())
            }

            if let routeLabel = item.routeLabel, !routeLabel.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                        .font(.system(size: 10))
                    Text(verbatim: routeLabel)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(VeilTheme.accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(VeilTheme.accent.opacity(0.12), in: Capsule())
            }

            if canSteer, let onSteer {
                Button { onSteer(item.id) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("queue.action.steer_short", bundle: .module)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(VeilTheme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(VeilTheme.accent.opacity(0.14), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(Text("queue.action.steer", bundle: .module))
                .accessibilityLabel(Text("queue.action.steer", bundle: .module))
            }

            Button { onCancel(item.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(cancelHovered ? VeilTheme.danger : VeilTheme.tertiaryText)
                    .frame(width: 22, height: 22)
                    .background(
                        cancelHovered ? VeilTheme.danger.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { cancelHovered = $0 }
            .help(Text("queue.action.cancel", bundle: .module))
            .accessibilityLabel(Text("queue.action.cancel", bundle: .module))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            hovered ? VeilTheme.rowHover.opacity(0.45) : VeilTheme.background,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(VeilTheme.border)
        )
        .onHover { hovered = $0 }
    }
}
