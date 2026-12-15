import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct DelegationReviewBar: View {
    @Environment(HostStore.self) private var host
    let thread: VPThreadSummary
    let checkpoint: String
    let didApply: () -> Void
    @State private var confirming = false
    @State private var applying = false
    @State private var completed = false

    var body: some View {
        HStack {
            Image(systemName: "arrow.triangle.merge")
            if let parent = host.shell.threads[thread.parentThreadID] {
                Text(verbatim: VeilLabels.title(parent)).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("orchestration.apply") { confirming = true }
                .disabled(applying || completed || host.shell.threads[thread.parentThreadID]?.status.isActive == true)
        }
        .font(.callout)
        .padding(10)
        .confirmationDialog("orchestration.apply_title", isPresented: $confirming, titleVisibility: .visible) {
            Button("orchestration.apply_confirm") {
                let reviewed = VPDelegationApplyRequest.with {
                    $0.threadID = thread.id
                    $0.parentThreadID = thread.parentThreadID
                    $0.checkpoint = checkpoint
                }
                applying = true
                Task {
                    defer { applying = false }
                    if await host.call(.delegationApply, reviewed, as: VPDelegationApplyResponse.self) != nil {
                        completed = true
                        didApply()
                    }
                }
            }
        } message: {
            Text("orchestration.apply_detail")
        }
    }
}
