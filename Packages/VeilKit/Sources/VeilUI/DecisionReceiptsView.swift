import SwiftUI
import VeilProtocol

/// ThreadModel supplies newest-first receipts, including late updates to older decisions.
struct ReceiptSummary {
    let latest: VPDecisionDelivery
    let earlierProblems: Int

    init?(_ receipts: [VPDecisionReceipt]) {
        guard let first = receipts.first else { return nil }
        latest = first.delivery
        earlierProblems = receipts.dropFirst().filter { $0.delivery == .failed || $0.delivery == .uncertain }.count
    }

    var hasProblem: Bool { earlierProblems > 0 || latest == .failed || latest == .uncertain }
}

/// APR-03/05. Decisions stay read-only after the request closes, even if the
/// transport is uncertain. Keep the summary independent of the answer payload.
public struct DecisionReceiptsView: View {
    private let receipts: [VPDecisionReceipt]
    @State private var expanded = false

    public init(_ receipts: [VPDecisionReceipt]) {
        self.receipts = receipts
    }

    public var body: some View {
        if let summary = ReceiptSummary(receipts) {
            VStack(alignment: .leading, spacing: 6) {
                Button { expanded.toggle() } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        RequestButtonLayout(spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                Text("receipt.recent", bundle: .module)
                                Text(verbatim: receipts.count.formatted()).monospacedDigit()
                            }
                            if !expanded { status(summary.latest) }
                        }
                        if !expanded && summary.earlierProblems > 0 {
                            HStack(spacing: 4) {
                                Text("receipt.earlier_problems", bundle: .module)
                                Text(verbatim: summary.earlierProblems.formatted())
                            }.foregroundStyle(VeilTheme.warning)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if expanded {
                    ForEach(receipts, id: \.requestID) { receipt in
                        RequestButtonLayout(spacing: 6) {
                            let time = Date(timeIntervalSince1970: Double(receipt.resolvedAtMs) / 1000)
                            Text(time, format: .dateTime.hour().minute().second()).monospacedDigit()
                            Text(verbatim: VeilLabels.receiptKind(receipt.kind))
                            Text(verbatim: VeilLabels.decision(.with { $0.kind = receipt.decision }))
                            status(receipt.delivery)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if summary.hasProblem {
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
