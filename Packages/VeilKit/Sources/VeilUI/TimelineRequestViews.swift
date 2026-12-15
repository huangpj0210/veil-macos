import SwiftUI
import VeilClientRuntime
import VeilProtocol

// MARK: - Requests

/// An approval, handoff, or question card, docked above the composer or in board cards.
/// Declining is always one step away and can carry a note for the agent (APR-02).
public struct RequestCard: View {
    let request: VPRuntimeRequest
    let compact: Bool
    let menuBar: Bool
    let queueIndex: Int?
    let queueCount: Int
    let onQueueMove: ((Int) -> Void)?
    let onOpenThread: (() -> Void)?
    let respondAsync: (VPDecision) async -> Bool
    private let externalDraft: RequestDraftState?

    @State private var fallbackDraft = RequestDraftState()

    public init(_ request: VPRuntimeRequest, compact: Bool = false, respond: @escaping (VPDecision) -> Void) {
        self.request = request
        self.compact = compact
        self.menuBar = false
        self.queueIndex = nil
        self.queueCount = 1
        self.onQueueMove = nil
        self.onOpenThread = nil
        self.externalDraft = nil
        self.respondAsync = { decision in
            respond(decision)
            return true
        }
    }

    public init(
        _ request: VPRuntimeRequest,
        draft: RequestDraftState? = nil,
        compact: Bool = false,
        menuBar: Bool = false,
        queueIndex: Int? = nil,
        queueCount: Int = 1,
        onQueueMove: ((Int) -> Void)? = nil,
        onOpenThread: (() -> Void)? = nil,
        respondAsync: @escaping (VPDecision) async -> Bool
    ) {
        self.request = request
        self.compact = compact
        self.menuBar = menuBar
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.onQueueMove = onQueueMove
        self.onOpenThread = onOpenThread
        self.externalDraft = draft
        self.respondAsync = respondAsync
    }

    public var body: some View {
        switch request.kind {
        case .question:
            AskCardView(
                request: request,
                draft: externalDraft ?? fallbackDraft,
                compact: compact,
                menuBar: menuBar,
                queueIndex: queueIndex,
                queueCount: queueCount,
                onQueueMove: onQueueMove,
                onOpenThread: onOpenThread,
                respond: respondAsync
            )
        case .browserHandoff:
            BrowserHandoffCardView(
                request: request,
                draft: externalDraft ?? fallbackDraft,
                compact: compact,
                queueIndex: queueIndex,
                queueCount: queueCount,
                onQueueMove: onQueueMove,
                onOpenThread: onOpenThread,
                respond: respondAsync
            )
        default:
            ApprovalCardView(
                request: request,
                draft: externalDraft ?? fallbackDraft,
                compact: compact,
                menuBar: menuBar,
                queueIndex: queueIndex,
                queueCount: queueCount,
                onQueueMove: onQueueMove,
                onOpenThread: onOpenThread,
                respond: respondAsync
            )
        }
    }
}

// MARK: - Shared Request Chrome

struct RequestIconBadge: View {
    let systemName: String
    let tint: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 12))
            .foregroundStyle(tint)
            .frame(width: 22, height: 22)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

struct RequestSourcePill: View {
    let label: String

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(VeilTheme.accent)
            .background(VeilTheme.accent.opacity(0.14), in: Capsule())
    }
}

struct RequestQueuePager: View {
    let queueIndex: Int
    let queueCount: Int
    let onQueueMove: (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button { onQueueMove(queueIndex - 1) } label: {
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("request.queue.previous", bundle: .module))
            .disabled(queueIndex == 0)
            Text(verbatim: "\(queueIndex + 1)/\(queueCount)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(VeilTheme.secondaryText)
            Button { onQueueMove(queueIndex + 1) } label: {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("request.queue.next", bundle: .module))
            .disabled(queueIndex >= queueCount - 1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(VeilTheme.rowSelected, in: Capsule())
    }
}

struct RequestDeliveryErrorBanner: View {
    let isSubmitting: Bool
    let onRetry: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(VeilTheme.danger)
            Text("request.delivery_error.message", bundle: .module)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onRetry {
                Button(action: onRetry) {
                    Text("request.action.retry", bundle: .module)
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(isSubmitting)
            }
        }
        .padding(9)
        .background(VeilTheme.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct RequestShortcutKeycap: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(VeilTheme.tertiaryText)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// Keep the native option order and action labels intact, including on narrow
/// board cards. Only an individual label wider than its row needs to wrap.
struct RequestButtonLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        frames(width: proposal.width ?? .infinity, subviews: subviews).reduce(.zero) { size, frame in
            CGSize(width: max(size.width, frame.maxX), height: max(size.height, frame.maxY))
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY),
                       anchor: .leading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var result: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        var start = 0
        func alignRow() {
            for index in start..<result.count {
                result[index].origin.y = y + (rowHeight - result[index].height) / 2
            }
        }
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > width { size = view.sizeThatFits(.init(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                alignRow()
                start = result.count
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            result.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        alignRow()
        return result
    }
}

public struct PrimaryCapsuleStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View { CapsuleButtonLabel(configuration: configuration, primary: true) }
}

public struct SecondaryCapsuleStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View { CapsuleButtonLabel(configuration: configuration, primary: false) }
}

public struct DestructiveCapsuleStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        CapsuleButtonLabel(configuration: configuration, primary: true, tint: VeilTheme.danger)
    }
}

struct AnyCapsuleStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View { CapsuleButtonLabel(configuration: configuration, primary: primary, wraps: true) }
}

struct CapsuleButtonLabel: View {
    let configuration: ButtonStyleConfiguration
    let primary: Bool
    var tint: Color? = nil
    var wraps = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .circular)
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .lineLimit(wraps ? nil : 1)
            .fixedSize(horizontal: !wraps, vertical: wraps)
            .foregroundStyle(primary ? Color.white : VeilTheme.primaryText)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(tint ?? (primary ? VeilTheme.accent : VeilTheme.rowSelected), in: shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
            .contentShape(shape)
    }
}
