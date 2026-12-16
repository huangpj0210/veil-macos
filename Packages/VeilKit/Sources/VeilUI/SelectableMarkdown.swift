import AppKit
import SwiftUI

/// Keep inline code and surrounding prose in a single native selection.
struct SelectableMarkdown: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    let value: AttributedString
    let size: CGFloat
    let weight: Font.Weight
    let muted: Bool

    func makeNSView(context: Context) -> MarkdownTextView {
        let view = MarkdownTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = false
        view.linkTextAttributes = [.foregroundColor: NSColor(VeilTheme.link)]
        return view
    }

    func updateNSView(_ view: MarkdownTextView, context: Context) {
        view.openLink = { [openURL] url in openURL(url) }
        let rendered = attributedText()
        guard view.attributedString() != rendered else { return }
        view.textStorage?.setAttributedString(rendered)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        container.containerSize = CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    func attributedText() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let foreground = NSColor(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
        for run in value.runs {
            let intent = run.inlinePresentationIntent ?? []
            let bold = intent.contains(.stronglyEmphasized)
            var font = NSFont.systemFont(ofSize: size, weight: bold ? .bold : weight == .semibold ? .semibold : .regular)
            var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph, .foregroundColor: foreground]
            if intent.contains(.code) {
                font = .monospacedSystemFont(ofSize: size - 1, weight: bold ? .bold : .regular)
                attributes[.backgroundColor] = NSColor(VeilTheme.inlineCode)
                attributes[.inlineCode] = true
            }
            if intent.contains(.emphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            attributes[.font] = font
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: String(value[run.range].characters), attributes: attributes))
        }
        return result
    }
}

private extension NSAttributedString.Key {
    static let inlineCode = Self("VeilInlineCode")
}

final class MarkdownTextView: NSTextView {
    var openLink: ((URL) -> Void)?

    // Use the same file and web routing as SwiftUI Markdown links.
    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL { openLink?(url) }
    }

    override func selectionRange(forProposedRange range: NSRange, granularity: NSSelectionGranularity) -> NSRange {
        if granularity == .selectByWord, let storage = textStorage, range.location < storage.length {
            var code = NSRange()
            if storage.attribute(.inlineCode, at: range.location, longestEffectiveRange: &code,
                                 in: NSRange(location: 0, length: storage.length)) != nil,
               NSMaxRange(range) <= NSMaxRange(code) {
                return code
            }
        }
        return super.selectionRange(forProposedRange: range, granularity: granularity)
    }
}
