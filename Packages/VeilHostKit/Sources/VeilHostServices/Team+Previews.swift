import Foundation
import VeilEngine
import VeilProtocol

/// The latest message of each chat, for the conversation list (MA-50). The
/// host keeps it on the chat and sends it with `team.subscribe`, so a client
/// never reads a chat's timeline just to label a row.
extension TeamService {
    static let previewLength = 140
    /// Enough of the timeline's tail to find the latest message past tool output and notes.
    static let previewWindow = 40

    /// One line of at most `previewLength` characters; empty when nothing is said.
    static func previewText(_ text: String) -> String {
        String(text.prefix(previewLength * 2).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(previewLength))
    }

    /// The chats whose latest message may have changed with these events: a
    /// message came in or was withdrawn, or "start fresh" cut everything off.
    func chatsWithNewMessages(in events: [StoredEvent]) async -> Set<ThreadID> {
        var touched: Set<ThreadID> = []
        for event in events {
            switch event.payload {
            case let .item(item) where [.userMessage, .assistantMessage].contains(item.kind) && item.status != .inProgress:
                touched.insert(item.threadID)
            case let .thread(thread):
                if let reset = thread.chat?.resetOrdinal, let shown = previewOrdinals[thread.id.rawValue], reset >= shown {
                    touched.insert(thread.id)
                }
            default:
                break
            }
        }
        guard !touched.isEmpty else { return [] }
        let candidates = touched
        return await processor.read { state in candidates.filter { state.threads[$0]?.chat != nil } }
    }

    /// Every chat's preview, read again from its timeline.
    func refreshAllPreviews() async {
        for chat in (try? chats()) ?? [] {
            guard let id = ThreadID(validating: chat.id) else { continue }
            await refreshPreview(id)
        }
    }

    /// Reads the chat's latest message again and publishes it when it changed.
    func refreshPreview(_ threadID: ThreadID) async {
        guard let store, let reset = await processor.read({ $0.threads[threadID]?.chat.map { $0.resetOrdinal ?? 0 } }) else { return }
        let preview = Self.preview(store: store, threadID: threadID, after: reset)
        // Read the chat only now: an edit made while the engine was asked must not be undone.
        guard var chat = try? chat(threadID: threadID) else { return }
        previewOrdinals[chat.id] = preview?.ordinal
        guard chat.hasLastMessage != (preview != nil) || (preview.map { $0 != chat.lastMessage } ?? false) else { return }
        if let preview { chat.lastMessage = preview } else { chat.clearLastMessage() }
        do {
            try save(chat)
            broadcast(updatedChat: [chat])
        } catch {}
    }

    /// The latest message after `reset` that a person would call the chat's
    /// last word: the user's, or a member's reply; never a rule's instruction.
    static func preview(store: EngineStore, threadID: ThreadID, after reset: UInt64) -> VPChatPreview? {
        guard let page = try? store.items(in: threadID, before: nil, limit: previewWindow, maxTextBytes: 1024) else { return nil }
        let candidates = page.items.filter {
            $0.item.ordinal > reset && $0.item.status == .completed && [.userMessage, .assistantMessage].contains($0.item.kind)
        }
        let turns = Dictionary(((try? store.turns(ids: Set(candidates.compactMap(\.item.turnID)))) ?? []).map { ($0.id, $0) },
                               uniquingKeysWith: { $1 })
        for entry in candidates.reversed() {
            let turn = entry.item.turnID.flatMap { turns[$0] }
            if entry.item.kind == .userMessage, turn?.cause?.kind == .rule { continue }
            let text = previewText(entry.text)
            guard !text.isEmpty else { continue }
            return VPChatPreview.with {
                $0.text = text
                $0.memberID = entry.item.kind == .userMessage ? "" : turn?.role?.member?.id ?? ""
                $0.atMs = VPMap.millis(entry.item.createdAt)
                $0.ordinal = entry.item.ordinal
            }
        }
        return nil
    }
}
