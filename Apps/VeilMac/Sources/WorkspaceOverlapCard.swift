import SwiftUI
import VeilProtocol
import VeilUI

/// WS-10. Overlap is a review hint, never an automatic merge decision.
struct WorkspaceOverlapCard: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary

    var body: some View {
        PanelCard(title: "workspace.overlap.title", floating: true) {
            ForEach(thread.workspaceOverlaps, id: \.peerID) { row in
                Button { window.go(.thread(row.peerID)) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: host.shell.threads[row.peerID].map(VeilLabels.title) ?? row.peerID)
                            .lineLimit(1).foregroundStyle(VeilTheme.primaryText)
                        Text("workspace.overlap.card \(Int(row.paths))").foregroundStyle(VeilTheme.warning)
                        Text(verbatim: row.examplePath).font(.caption.monospaced())
                            .lineLimit(1).truncationMode(.middle)
                        Text(row.peerFirst ? "workspace.overlap.peer_first" : "workspace.overlap.self_first")
                    }
                    .font(.caption).foregroundStyle(VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if thread.overlapScanPartial {
                Text("workspace.overlap.partial").font(.caption).foregroundStyle(VeilTheme.secondaryText)
            }
        }
    }
}
