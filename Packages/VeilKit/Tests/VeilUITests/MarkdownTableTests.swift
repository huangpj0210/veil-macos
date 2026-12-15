import SwiftUI
import Testing
@testable import VeilUI

@Suite @MainActor struct MarkdownTableTests {
    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    @Test(arguments: [CGSize(width: 896, height: 583), CGSize(width: 1024, height: 664)], [false, true])
    func wrappedRowsSurviveStreamingScrollingAndReopening(size: CGSize, inChat: Bool) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let start = """
        | 场景 | 操作步骤 | 预期 | 判定边界 |
        | --- | --- | --- | --- |
        | 创建 | 连续两次创建成员并检查每一次提交后的结果是否稳定且没有出现错误 | 两次均创建成功，从提交到结果稳定期间均没有出现重名红字。 |
        """
        let detail = String(repeating: "每次切换会话后，草稿内容应完整保留。", count: 7)
        let streaming = start + detail
        let complete = streaming + "|\n| 切换 | 重新打开对话 | 正常 | \(detail) |"

        func message(_ source: String) -> some View {
            Group {
                if inChat {
                    ChatMessageFrame(author: MessageAuthor(name: "苏"), ms: 1, grouping: .init(), wide: true) {
                        MarkdownView(source, fontSize: ChatLayout.bodySize)
                            .chatBubble(sent: false, grouping: .init())
                    } actions: { EmptyView() }
                } else {
                    MarkdownView(source)
                }
            }
                .frame(width: inChat ? 325 : size.width - 320)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
        }

        func measure(_ host: NSView) async throws -> CGFloat {
            host.layoutSubtreeIfNeeded()
            let scroll = try #require(scrollView(in: host))
            let document = try #require(scroll.documentView)
            let height = document.frame.height
            #expect(document.frame.width > scroll.contentSize.width)
            document.scroll(NSPoint(x: document.frame.width, y: 0))
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            #expect(scroll.documentVisibleRect.minX > 0)
            #expect(abs(scroll.documentVisibleRect.maxX - document.frame.width) <= 1)
            #expect(document.frame.height == height)
            return height
        }

        let host = NSHostingView(rootView: message(start))
        window.contentView = host
        window.orderBack(nil)
        let initial = try await measure(host)
        host.rootView = message(streaming)
        let partial = try await measure(host)
        #expect(partial > initial + 40)
        host.rootView = message(complete)
        let finished = try await measure(host)
        #expect(finished > partial + 60)

        let reopened = NSHostingView(rootView: message(complete))
        window.contentView = reopened
        let restored = try await measure(reopened)
        #expect(restored == finished)
    }
}
