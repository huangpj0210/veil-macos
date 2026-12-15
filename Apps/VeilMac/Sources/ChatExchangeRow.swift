import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MA-54. The disclosure opens the real question thread in place. Leave the
/// subscription to the regular ThreadStore, shared with the side pane.
struct ChatExchangeRow: View {
    @Environment(HostStore.self) private var host
    let task: ReturnedTask
    let open: ((String) -> Void)?
    @State private var expanded = false

    var body: some View {
        let thread = host.shell.threads[task.threadID]
        let asker = host.team.member(id: task.memberID)?.author ?? MessageAuthor(name: String(localized: "team.member.former"), removed: true)
        let recipient = host.team.member(id: thread?.memberID ?? "")?.author ?? MessageAuthor(name: task.member)
        VStack(spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: task.kind == .answered ? "text.bubble" : "arrow.left.arrow.right")
                    MemberAvatarView(recipient, size: 16)
                    Text(task.kind == .answered ? "team.exchange.answered \(recipient.name)" : "team.exchange.with \(recipient.name)")
                        .lineLimit(1)
                    ChatStamp(ms: task.atMs).fixedSize()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                }
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.chatInk)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(VeilTheme.surface, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("team.exchange.\(task.threadID)")
            if expanded {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text(verbatim: asker.name).fontWeight(.semibold)
                        Image(systemName: "arrow.left.arrow.right").font(.caption2)
                        Text(verbatim: recipient.name).fontWeight(.semibold)
                        Spacer(minLength: 0)
                        if let open, thread != nil {
                            Button("team.exchange.open") { open(task.threadID) }
                                .foregroundStyle(VeilTheme.chatAccent)
                        }
                        Button { expanded = false } label: {
                            Image(systemName: "xmark").frame(width: 21, height: 21)
                        }
                        .help(Text("team.exchange.close"))
                        .accessibilityLabel(Text("team.exchange.close"))
                    }
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(VeilTheme.surface)
                    Divider()
                    if let thread, thread.isQuestion {
                        ExchangeTranscript(store: host.threadStore(for: task.threadID), asker: asker, recipient: recipient)
                    } else {
                        Text("team.exchange.unavailable").foregroundStyle(VeilTheme.chatInk).padding()
                    }
                }
                .background(VeilTheme.background)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(VeilTheme.border))
                .padding(12)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ExchangeTranscript: View {
    @Environment(HostStore.self) private var host
    let store: ThreadStore
    let asker: MessageAuthor
    let recipient: MessageAuthor

    var body: some View {
        ViewThatFits(in: .vertical) {
            messages.fixedSize(horizontal: false, vertical: true)
            ScrollView { messages }.frame(height: 340)
        }
        .frame(maxHeight: 340)
        .onAppear { host.threadAppeared(store.threadID) }
        .onDisappear { host.threadDisappeared(store.threadID) }
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.failed != nil {
                Text("team.exchange.unavailable").foregroundStyle(VeilTheme.chatInk)
            } else if store.timeline.rows.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                ForEach(store.timeline.rows, id: \.id) { row in
                    switch row.value {
                    case let .user(item): bubble(item, from: asker, question: true)
                    case let .assistant(item): bubble(item, from: recipient, question: false)
                    default: EmptyView()
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func bubble(_ item: VPItem, from author: MessageAuthor, question: Bool) -> some View {
        if !item.text.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    MessageAuthorView(author)
                    ChatStamp(ms: item.createdAtMs)
                }
                Group {
                    if question {
                        Text(verbatim: item.text)
                            .textSelection(.enabled)
                            .font(.system(size: 13.5))
                            .lineSpacing(4)
                    } else {
                        MarkdownView(item.text, fontSize: 13.5).equatable()
                    }
                }
                    .accessibilityIdentifier("team.exchange.message." + item.id)
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(question ? VeilTheme.chatSelected : VeilTheme.chatReceived, in: RoundedRectangle(cornerRadius: 15))
                if item.textTruncated {
                    Button(VeilLabels.string("timeline.show_full")) { Task { await store.loadFullText(itemID: item.id) } }
                        .buttonStyle(.link)
                }
            }
        }
    }
}
