import SwiftUI
import Testing
@testable import VeilUI

@MainActor
@Suite struct SelectableMarkdownTests {
    @Test func copyInlineCommand() throws {
        _ = NSApplication.shared
        let source = "✅ 可以运行 `brew uninstall opencode` 完成，或用 `other`。"
        let host = NSHostingView(rootView: InlineText(source, size: 14).frame(width: 200))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 120),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func findTextView(in node: NSView) -> NSTextView? {
            if let view = node as? NSTextView { return view }
            for child in node.subviews {
                if let view = findTextView(in: child) { return view }
            }
            return nil
        }
        let view = try #require(findTextView(in: host))
        #expect(view.isSelectable && !view.isEditable)
        #expect(view.frame.height > 30)
        let text = view.string as NSString
        let command = text.range(of: "brew uninstall opencode")
        let word = text.range(of: "uninstall")
        let selection = view.selectionRange(forProposedRange: NSRange(location: word.location, length: 0),
                                            granularity: .selectByWord)
        #expect(selection == command)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for range in [selection, word, text.range(of: "运行 brew")] {
            view.setSelectedRange(view.selectionRange(forProposedRange: range, granularity: .selectByCharacter))
            #expect(view.selectedRange() == range)
            #expect(view.writeSelection(to: board, types: view.writablePasteboardTypes))
            #expect(board.string(forType: .string) == text.substring(with: range))
        }
    }
}
