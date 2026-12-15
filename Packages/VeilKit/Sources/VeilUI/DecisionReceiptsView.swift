import SwiftUI
import VeilProtocol

/// APR-03/05. Decisions stay read-only after the request closes, even if the
/// transport is uncertain. Keep the summary independent of the answer payload.
public struct DecisionReceiptsView: View {
    private let receipts: [VPDecisionReceipt]
    @State private var expanded = false

    public init(_ receipts: [VPDecisionReceipt]) {
        self.receipts = receipts
    }

    public var body: some View {
        if let first = receipts.first {
            let problem = receipts.first { $0.delivery == .failed || $0.delivery == .uncertain }
            VStack(alignment: .leading, spacing: 6) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        Text("receipt.recent", bundle: .module)
                        Text(verbatim: receipts.count.formatted()).monospacedDigit()
                        Spacer(minLength: 4)
                        if !expanded { status((problem ?? first).delivery) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if expanded {
                    ForEach(receipts, id: \.requestID) { receipt in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            let time = Date(timeIntervalSince1970: Double(receipt.resolvedAtMs) / 1000)
                            Text(time, format: .dateTime.hour().minute().second()).monospacedDigit()
                            Text(verbatim: VeilLabels.receiptKind(receipt.kind))
                            Divider().frame(height: 11)
                            Text(verbatim: VeilLabels.decision(.with { $0.kind = receipt.decision }))
                            Spacer(minLength: 4)
                            status(receipt.delivery)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if problem != nil {
                        Text("receipt.problem", bundle: .module).foregroundStyle(VeilTheme.warning)
                    }
                    if receipts.contains(where: { $0.delivery == .sent }) {
                        Text("receipt.sent_detail", bundle: .module)
                    }
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private func status(_ delivery: VPDecisionDelivery) -> some View {
        switch delivery {
        case .pending:
            Label { Text("receipt.pending", bundle: .module) } icon: { Image(systemName: "clock") }
        case .sent:
            Label { Text("receipt.sent", bundle: .module) } icon: { Image(systemName: "paperplane") }
        case .confirmed:
            Label { Text("receipt.confirmed", bundle: .module) } icon: { Image(systemName: "checkmark.circle") }
        case .failed:
            Label { Text("receipt.failed", bundle: .module) } icon: { Image(systemName: "exclamationmark.circle") }
                .foregroundStyle(VeilTheme.danger)
        default:
            Label { Text("receipt.uncertain", bundle: .module) } icon: { Image(systemName: "questionmark.circle") }
                .foregroundStyle(VeilTheme.warning)
        }
    }
}

extension VeilLabels {
    static func receiptKind(_ kind: VPRequestKind) -> String {
        switch kind {
        case .commandApproval: string("receipt.kind.command")
        case .fileChangeApproval: string("receipt.kind.file_change")
        case .permissionApproval: string("receipt.kind.permission")
        case .surfaceAccess: string("receipt.kind.surface_access")
        case .switchSuggestion: string("receipt.kind.switch")
        case .question: string("receipt.kind.question")
        case .browserHandoff: string("receipt.kind.handoff")
        case .browserPermission, .browserSite, .gate, .mcpElicitation: requestKind(kind)
        default: string("receipt.kind.other")
        }
    }
}
