import SwiftUI
import Testing
@testable import VeilUI

@Suite @MainActor struct ChatLayoutTests {
    @Test func groupsOnlyAdjacentMessagesWithinThreeMinutes() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let groups = ChatGrouping.groups([
            ("a", .user, 1, false), ("b", .user, 180_000, false), ("c", .user, 181_000, false),
            ("d", .user, 361_000, false), ("e", .member("1"), 362_000, false),
            ("f", .member("2"), 363_000, false), ("g", .member("2"), 364_000, true),
            ("tool", nil, 365_000, false), ("h", .member("2"), 366_000, false),
            ("i", .member("2"), 365_000, false), ("j", .member("2"), 86_399_999, false),
            ("k", .member("2"), 86_400_000, false), ("l", .member("2"), 86_400_001, false)
        ], calendar: calendar)
        #expect(Set(groups.keys) == ["a", "b", "c", "k", "l"])
        #expect(groups["a"]?.continues == false)
        #expect(groups["b"]?.continues == true && groups["b"]?.hasNext == true)
        #expect(groups["c"]?.hasNext == false)
        #expect(groups["l"]?.continues == true)
    }

    @Test(arguments: [285.0, 480, 576, 840])
    func reservesMenuAndLimitsReadingWidth(width: CGFloat) {
        let text = ChatLayout.messageWidth(available: width, sent: false, wide: false)
        let table = ChatLayout.messageWidth(available: width, sent: false, wide: true)
        let sent = ChatLayout.messageWidth(available: width, sent: true, wide: false)
        #expect(sent <= text && text <= table && table + 36 <= width)
        #expect(sent <= 600 && text <= 680)
        if width == 840 { #expect(table > text) }
    }

    private struct Marker: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @Test(arguments: [true, false])
    func measuredBubblesKeepActionsOutside(sent: Bool) {
        _ = NSApplication.shared
        func frames(_ text: String) -> (CGRect, CGRect) {
            let bubble = NSView(), menu = NSView()
            let row = ChatMessageFrame(author: sent ? nil : MessageAuthor(name: "小林"), ms: 1, grouping: .init()) {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
                    .chatBubble(sent: sent, grouping: .init()).background(Marker(view: bubble))
            } actions: {
                ViewThatFits(in: .horizontal) {
                    Color.clear.frame(width: 160, height: 28)
                    Color.clear.frame(width: 28, height: 28)
                }.background(Marker(view: menu))
            }.frame(width: 325, height: 600, alignment: .topLeading)
            let host = NSHostingView(rootView: row)
            host.frame.size = CGSize(width: 325, height: 600)
            host.layoutSubtreeIfNeeded()
            return (bubble.convert(bubble.bounds, to: host), menu.convert(menu.bounds, to: host))
        }
        let short = frames("收到")
        let long = frames(String(repeating: "中文长文本换行", count: 24))
        #expect(short.0.width > 0 && short.0.width < 100)
        #expect(long.0.height > short.0.height)
        #expect(short.1.width == 160 && long.1.width == (sent ? 160 : 28))
        for (body, menu) in [short, long] {
            #expect(menu.minX >= 0 && menu.maxX <= 325)
            if sent {
                #expect(menu.maxX == body.maxX)
                #expect(menu.minY > body.maxY)
            } else {
                #expect(body.maxX < menu.minX)
            }
            #expect(sent ? body.maxX == 325 : body.minX == ChatLayout.gutter)
        }
    }
}
