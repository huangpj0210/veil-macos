import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct ConversationModelTests {
    @Test func delayedPageDoesNotRegressLiveTurnOrEnableRetryWithAPreview() {
        var model = ThreadModel()
        model.turns["current"] = .with { $0.id = "current"; $0.status = .completed }
        model.prepend(.with {
            $0.turns = [.with { $0.id = "current"; $0.status = .running },
                        .with { $0.id = "old"; $0.status = .completed; $0.selection.model = "a" }]
            $0.items = [.with {
                $0.id = "prompt"; $0.turnID = "old"; $0.kind = .userMessage; $0.text = "partial"; $0.textTruncated = true
            }]
        })
        #expect(model.turns["current"]?.status == .completed)
        #expect(model.turns["old"]?.selection.model == "a")
        #expect(model.completeText(for: "prompt") == nil)
        #expect(model.completeText(for: "missing") == nil)
        model.setFullText("partial and the rest", for: "prompt")
        #expect(model.completeText(for: "prompt") == "partial and the rest")
    }

    @Test func repeatedMetadataCanCoalesceButFirstTokensAndStatusChangesCannot() {
        var model = ThreadModel()
        let item = VPItem.with { $0.id = "a"; $0.kind = .assistantMessage; $0.status = .inProgress }
        var delta = VPThreadDelta.with {
            $0.items = [item]
            $0.appends = [.with { $0.itemID = "a"; $0.text = "1" }]
        }
        #expect(!model.isTextStream(delta))
        model.apply(.with { $0.delta = delta }, seq: 1)
        delta.items[0].updatedAtMs = 55
        delta.appends[0].text = "2"
        #expect(model.isTextStream(delta))
        model.apply(.with { $0.delta = delta }, seq: 2)
        #expect(model.items["a"]?.text == "12")
        #expect(model.items["a"]?.updatedAtMs == 55)
        delta.items[0].status = .completed
        #expect(!model.isTextStream(delta))
        delta.items.removeAll()
        delta.requests = [.with { $0.id = "question" }]
        #expect(!model.isTextStream(delta))
    }

    @Test @MainActor func sendingKeepsTheNextDraftAndReusesTheExactRequestOnRetry() throws {
        let draft = ThreadDraftModel()
        draft.text = " first "
        draft.attachments = [.init(name: "a", isImage: false)]
        #expect(draft.beginSend(threadID: "t", delivery: .queue) == nil)
        draft.attachments[0].attachment = .with { $0.blobID = "a"; $0.fileName = "a" }
        let message = try #require(draft.beginSend(threadID: "t", delivery: .steer))
        #expect(message.request.message.text == "first")
        #expect(draft.text.isEmpty && draft.attachments.isEmpty)
        draft.text = "second"
        draft.finish(message.id, accepted: false)
        #expect(!draft.isSending && draft.text == "second")
        #expect(draft.retry() == message)
        draft.finish(message.id, accepted: true)
        #expect(draft.text == "second" && draft.pending == nil)
        draft.replacePreservingDraft(message.contents)
        #expect(draft.text == " first " && draft.attachments.first?.attachment?.blobID == "a")
        draft.restoreSaved()
        #expect(draft.text == "second")
    }

    @Test @MainActor func draftsRestoreReferencesAndCommentsButNeverBrowserContext() throws {
        let draft = ThreadDraftModel()
        draft.text = "original"
        draft.attachments = [.init(name: "f", isImage: false, attachment: .with { $0.fileName = "f"; $0.path = "/f" })]
        draft.threadRefs = [.init(id: "other", title: "Related")]
        draft.reviewComments = [.init(path: "a", lineNumber: 2, side: "new", snippet: "line", body: "review")]
        draft.browserAnnotations = [.init(id: UUID(), surfaceID: "s", label: "tab", url: "private", selector: "#x", summary: "", note: "")]
        draft.delivery = .steer
        let frozen = try #require(draft.persisted)
        #expect(try frozen.serializedData().range(of: Data("private".utf8)) == nil)
        let restored = ThreadDraftModel()
        restored.restore(frozen, keepingEdits: false)
        #expect(restored.persisted == frozen)
        #expect(restored.browserAnnotations.isEmpty)
        restored.text = "new local"
        restored.restore(frozen, keepingEdits: true)
        #expect(restored.text == "new local")
        restored.restoreSaved()
        #expect(restored.text == "original")
    }

    @Test func terminalCacheRespectsCursorMovesErasureAndEviction() {
        var screen = TerminalScreen(maxLines: 3)
        var reference = TerminalScreen(maxLines: 3)
        for chunk in ["first\nsecond\nthird", "\u{1b}[A\rX\u{1b}[K", "\u{1b}[B\nend", "\u{1b}[A\u{1b}[J", "\r\u{1b}[2Kfinish"] {
            screen.feed(Data(chunk.utf8))
            reference.feed(Data(chunk.utf8))
            let output = screen.renderedText()
            #expect(output == reference.text)
            #expect(screen == reference)
        }
    }
}
