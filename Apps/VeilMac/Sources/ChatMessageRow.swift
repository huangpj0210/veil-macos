import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct ChatPresentation: Equatable {
    var author: MessageAuthor?
    var prompt: String?
    var group = false
    var grouping = ChatGrouping()
    var chatID: String? = nil
    var authorMemberID: String? = nil
}

/// MA-50. Only the message row observes streamed text. The timeline continues
/// to own search, folds, tool activity, page loading and the scroll anchor.
struct ChatMessageRow<Details: View>: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.veilFontScale) private var fontScale
    @Environment(\.dynamicTypeSize) private var typeSize
    let chat: ChatPresentation
    let item: VPItem
    let store: ThreadStore
    var metadata: AssistantMessageMeta?
    var edit: ((VPItem) -> Void)?
    @ViewBuilder let details: Details
    @State private var hovering = false
    @State private var copied = false
    @State private var expanded = false
    @State private var showingDetails = false
    @State private var showingConvertToTask = false

    private var sent: Bool { item.kind == .userMessage }
    private var timestamp: Int64 { item.createdAtMs > 0 ? item.createdAtMs : item.updatedAtMs }
    private var canAct: Bool { item.status != .inProgress && !item.text.isEmpty }
    private var long: Bool { item.text.count > 600 || item.text.split(separator: "\n").count > 10 }

    var body: some View {
        let wide = !sent && ((item.text.contains("|") && item.text.contains("\n")) || item.text.contains("```") || item.text.contains("~~~"))
        ChatMessageFrame(author: chat.author, ms: timestamp, grouping: chat.grouping,
                         active: item.status == .inProgress, wide: wide,
                         actionsVisible: canAct && (hovering || copied || showingDetails || showingConvertToTask)) {
            if sent { outgoing } else { incoming }
        } actions: {
            if canAct {
                ViewThatFits(in: .horizontal) {
                    toolbar.fixedSize()
                    Menu { menuActions } label: {
                        Image(systemName: copied ? "checkmark" : "ellipsis")
                            .foregroundStyle(VeilTheme.chatInk)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 28, height: 28)
                    .accessibilityLabel(Text("topbar.actions"))
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .popover(isPresented: $showingDetails) { details.padding(12) }
        .popover(isPresented: $showingConvertToTask) {
            if let chatID = chat.chatID, let teamChat = host.team.chat(id: chatID) {
                let members = (teamChat.kind == .group ? teamChat.memberIds : [teamChat.memberID]).compactMap { host.team.member(id: $0) }
                ChatToTaskPopover(
                    chat: teamChat,
                    messageItemID: item.id,
                    messageText: item.text,
                    authorMemberID: sent ? nil : chat.authorMemberID,
                    members: members.isEmpty ? host.team.members : members
                )
            }
        }
        .contextMenu { if canAct { menuActions } }
        .accessibilityActions { if canAct { menuActions } }
    }

    @ViewBuilder private var menuActions: some View {
        Button("team.chat.reply", action: reply)
        if chat.chatID != nil {
            Button("chat.action.convert_to_task") { showingConvertToTask = true }
        }
        Button(VeilLabels.string("message.copy"), action: copy)
        if let edit { Button(VeilLabels.string("message.edit_resend")) { edit(item) } }
        if metadata != nil { Button("topbar.actions") { showingDetails = true } }
        ForEach(["👍", "❤️", "😂"], id: \.self) { emoji in
            Button("team.chat.insert \(emoji)") { insert(emoji) }
        }
    }

    private func insert(_ emoji: String) {
        host.draft(for: store.threadID).text += emoji
        window.focusComposer()
    }

    private var outgoing: some View {
        let parts = TeamPlan.replyParts(item.text)
        return VStack(alignment: .trailing, spacing: 5) {
            ForEach(Array(item.attachments.enumerated()), id: \.offset) { _, file in
                AttachmentChip(attachment: file)
            }
            ForEach(item.threadRefs, id: \.self) { ref in
                ThreadRefChip(title: host.shell.threads[ref]?.title)
            }
            if !item.text.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    if let quote = parts.quote {
                        Text(verbatim: quote)
                            .font(.system(size: 12.5))
                            .lineLimit(expanded ? nil : 3)
                            .textSelection(.enabled)
                            .padding(8)
                            .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }
                    Text(verbatim: parts.body)
                        .font(.system(size: ChatLayout.bodySize * fontScale * VeilDynamicType.multiplier(for: typeSize)))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(long && !expanded ? 8 : nil)
                        .textSelection(.enabled)
                    if long || parts.quote != nil {
                        Button(VeilLabels.string(expanded ? "user_message.show_less" : "user_message.show_more")) { expanded.toggle() }
                            .font(.caption)
                            .buttonStyle(.plain)
                    }
                    loadMore
                }
                .foregroundStyle(.white)
                .chatBubble(sent: true, grouping: chat.grouping)
            }
            ChatSourceTaskBadges(messageItemID: item.id, alignTrailing: true)
        }
    }

    private var incoming: some View {
        VStack(alignment: .leading, spacing: 5) {
            VStack(alignment: .leading, spacing: 8) {
                if let prompt = chat.prompt, !prompt.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("team.chat.you").fontWeight(.semibold)
                        Text(verbatim: prompt).lineLimit(2)
                    }
                    .font(.system(size: 12.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(VeilTheme.primaryText.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                }
                MarkdownView(item.text, fontSize: ChatLayout.bodySize).equatable()
                loadMore
            }
            .chatBubble(sent: false, grouping: chat.grouping)
            ChatSourceTaskBadges(messageItemID: item.id, alignTrailing: false)
        }
    }

    @ViewBuilder private var loadMore: some View {
        if item.textTruncated {
            Button(VeilLabels.string("timeline.show_full")) { Task { await store.loadFullText(itemID: item.id) } }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(sent ? Color.white : VeilTheme.chatAccent)
        }
    }

    private var detailsHelp: Text {
        guard let usage = metadata?.usage, TokenFormat.totalTokens(usage) > 0 else { return Text("topbar.actions") }
        let total = Text("team.chat.usage \(TokenFormat.compact(TokenFormat.totalTokens(usage)))")
        guard let hit = TokenFormat.cacheHitPercent(usage) else { return total }
        let cache = Text("team.chat.cache \((Double(hit) / 100).formatted(.percent))")
        return Text("\(total) · \(cache)")
    }

    private var toolbar: some View {
        HStack(spacing: 1) {
            ForEach(["👍", "❤️", "😂"], id: \.self) { emoji in
                Button {
                    insert(emoji)
                } label: {
                    Text(verbatim: emoji).frame(width: 28, height: 26)
                }
                .help(Text("team.chat.insert \(emoji)"))
                .accessibilityLabel(Text("team.chat.insert \(emoji)"))
            }
            icon("arrowshape.turn.up.left", title: Text("team.chat.reply"), action: reply)
            if chat.chatID != nil {
                icon("checklist", title: Text("chat.action.convert_to_task")) { showingConvertToTask = true }
            }
            icon(copied ? "checkmark" : "square.on.square",
                 title: Text(verbatim: VeilLabels.string(copied ? "message.copied" : "message.copy")), action: copy)
            if let edit {
                icon("pencil", title: Text(verbatim: VeilLabels.string("message.edit_resend"))) { edit(item) }
            }
            if metadata != nil {
                icon("ellipsis", title: Text("topbar.actions"), help: detailsHelp) { showingDetails.toggle() }
            }
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
        .padding(4)
        .background(VeilTheme.surfaceRaised, in: Capsule())
        .overlay(Capsule(style: .circular).stroke(VeilTheme.border))
        .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
    }

    private func icon(_ name: String, title: Text, help: Text? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.chatInk)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(help ?? title)
    }

    private func reply() {
        let draft = host.draft(for: store.threadID)
        var body = draft.text
        if body.isEmpty, chat.group, let author = chat.author, !author.removed, !author.name.isEmpty {
            body = "@\(author.name) "
        }
        draft.text = TeamPlan.quote(item.text, draft: body)
        window.focusComposer()
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            copied = false
        }
    }
}
