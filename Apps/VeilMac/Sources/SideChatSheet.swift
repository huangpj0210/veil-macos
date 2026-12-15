import SwiftUI
import VeilProtocol
import VeilUI

struct SideChatSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let thread: VPThreadSummary
    @State private var question = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("sidechat.title").font(.headline)
            Text(verbatim: VeilLabels.title(thread)).lineLimit(1)
            Text("sidechat.detail").foregroundStyle(.secondary)
            TextField("sidechat.question", text: $question, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(3...8)
            HStack {
                Button("action.cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Spacer()
                Button("sidechat.start") {
                    busy = true
                    let request = VPSideChatRequest.with { $0.threadID = thread.id; $0.question = question }
                    Task {
                        defer { busy = false }
                        if let result: VPThreadCreateResponse = await host.call(.threadSideChat, request) {
                            dismiss()
                            window.go(.thread(result.threadID))
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 440).interactiveDismissDisabled(busy)
    }
}
