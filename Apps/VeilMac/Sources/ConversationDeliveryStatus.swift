import SwiftUI
import VeilClientRuntime
import VeilUI

/// Lives outside the editor so its selection and IME composition survive
/// both acknowledgements and failures.
struct ConversationDeliveryStatus: View {
    @Environment(HostStore.self) private var host
    let draft: ThreadDraftModel
    let store: ThreadStore
    let retry: (OutgoingMessage) -> Void

    private var acknowledgedID: String? {
        guard let message = draft.pending else { return nil }
        let id = message.request.message.clientMessageID
        return store.timeline.userMessages.last(where: { $0.clientMessageID == id }) == nil ? nil : message.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if host.connection != .connected {
                HStack {
                    Label("conversation.offline", systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer(minLength: 4)
                    if let failure = host.connectionError {
                        Text(verbatim: ErrorText.describe(failure)).fixedSize(horizontal: false, vertical: true)
                    }
                    Button("host.retry") { host.retryNow() }
                        .disabled(host.connection == .connecting)
                }
            }
            if let message = draft.pending, acknowledgedID == nil {
                HStack(spacing: 8) {
                    if draft.isSending { ProgressView().controlSize(.small) }
                    Text(draft.isSending ? LocalizedStringKey("conversation.sending") : "conversation.unconfirmed")
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text(verbatim: message.contents.text.isEmpty
                         ? message.contents.attachments.first?.name ?? String(message.request.message.text.prefix(100))
                         : String(message.contents.text.prefix(100)))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !draft.isSending {
                        Button("conversation.restore") { draft.restoreFailed() }
                            .disabled(!draft.attachments.allSatisfy(\.isReady))
                        Button("conversation.retry") { if let message = draft.retry() { retry(message) } }
                            .disabled(host.connection != .connected)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 10))
            }
            if !draft.saved.isEmpty || draft.saveFailed {
                HStack {
                    if draft.saveFailed {
                        Text("conversation.draft_unsaved")
                        Button("conversation.retry") { Task { await host.flushDrafts() } }
                            .disabled(host.connection != .connected)
                    }
                    Spacer()
                    if !draft.saved.isEmpty {
                        Button("conversation.restore_saved") { draft.restoreSaved() }
                            .disabled(!draft.attachments.allSatisfy(\.isReady))
                    }
                }
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .onChange(of: acknowledgedID, initial: true) { _, id in
            if let id { draft.finish(id, accepted: true) }
        }
    }
}
