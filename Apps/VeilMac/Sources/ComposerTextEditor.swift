import AppKit
import SwiftUI

/// The system text view, so input methods compose normally (§19.4). Return
/// sends; Shift- or Option-Return inserts a newline; Return that confirms an
/// input-method candidate never sends.
struct ComposerTextView: NSViewRepresentable {
    /// Three lines of 14 pt text (17 pt each) plus the vertical insets: the
    /// empty prompt box is never a single cramped line.
    static let minHeight: CGFloat = 3 * 17 + 8
    static let maxHeight: CGFloat = 200

    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var focused: Bool
    @Binding var isComposing: Bool
    var minimumHeight: CGFloat = Self.minHeight
    var enabled: Bool = true
    let emojiTarget: ComposerEmojiTarget
    let focusRequest: Int
    var clickAcceptNonce: Int = 0
    let submit: () -> Void
    var submitBackground: (() -> Void)? = nil
    var pasteFiles: ([URL]) -> Void = { _ in }
    var pasteImage: (Data) -> Void = { _ in }
    var pasteLongText: (String) -> Void = { _ in }
    /// `@` / `/` completion (THR-04, THR-10): reports the active trigger & query
    /// while live, nil when it ends; keys the panel handles return true.
    var completionChanged: ((CompletionTrigger, String)?) -> Void = { _ in }
    var completionKey: (CompletionKey) -> Bool = { _ in false }
    var completionReplacement: () -> String = { "" }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PastingTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let textView = scroll.documentView as! NSTextView
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 14)
        textView.textColor = .labelColor
        textView.isEditable = enabled
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.string = text
        emojiTarget.editor = textView
        context.coordinator.textView = textView
        (textView as? PastingTextView)?.paster = context.coordinator
        (textView as? PastingTextView)?.compositionChanged = { [weak coordinator = context.coordinator] active in
            coordinator?.parent.isComposing = active
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let changedMinimum = coordinator.parent.minimumHeight != minimumHeight
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        if !textView.hasMarkedText(), changedMinimum || height < minimumHeight || (text.isEmpty && height != minimumHeight) {
            coordinator.measure()
        }
        if textView.isEditable != enabled {
            textView.isEditable = enabled
        }
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
            coordinator.measure()
            coordinator.updateCompletion()
        }
        if coordinator.focusRequest != focusRequest {
            coordinator.focusRequest = focusRequest
            Task { @MainActor in
                guard textView.isEditable else { return }
                textView.window?.makeFirstResponder(textView)
            }
        }
        if coordinator.clickAcceptNonce != clickAcceptNonce {
            coordinator.clickAcceptNonce = clickAcceptNonce
            Task { @MainActor in coordinator.acceptSelectedFromPanel() }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, ComposerPaster {
        var parent: ComposerTextView
        weak var textView: NSTextView?
        var focusRequest = -1
        var clickAcceptNonce = 0

        init(_ parent: ComposerTextView) { self.parent = parent }

        func focusChanged(_ focused: Bool) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.parent.focused = focused
                if !focused {
                    self.completionToken = nil
                    self.lastCompletion = nil
                    self.parent.completionChanged(nil)
                }
            }
        }

        func paste(files: [URL]) { parent.pasteFiles(files) }
        func paste(image: Data) { parent.pasteImage(image) }
        func paste(longText: String) { parent.pasteLongText(longText) }
        func submitWithCommand() -> Bool {
            guard let submitBackground = parent.submitBackground else { return false }
            submitBackground()
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            measure()
            updateCompletion()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            updateCompletion()
        }

        /// The live `@` token's range in the text view, if any. A token starts
        /// at `@` at the very start or after whitespace and runs to the cursor
        /// without whitespace; anything else is ordinary text (§19.4, THR-04).
        private var completionToken: NSRange?

        func updateCompletion() {
            guard let textView else { return }
            let cursor = textView.selectedRange().location
            let string = textView.string as NSString
            let scanned = !textView.hasMarkedText() ? CompletionTokenScanner.scan(string: string, cursor: cursor) : nil
            completionToken = scanned?.token
            let next: (CompletionTrigger, String)? = scanned.map { ($0.trigger, $0.query) }
            let same = switch (next, lastCompletion) {
            case (.none, .none): true
            case let (.some(a), .some(b)): a.0 == b.0 && a.1 == b.1
            default: false
            }
            guard !same else { return }
            lastCompletion = next
            parent.completionChanged(next)
        }

        private var lastCompletion: (CompletionTrigger, String)?

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if completionToken != nil, !textView.hasMarkedText() {
                switch selector {
                case #selector(NSResponder.moveUp(_:)):
                    if parent.completionKey(.up) { return true }
                case #selector(NSResponder.moveDown(_:)):
                    if parent.completionKey(.down) { return true }
                case #selector(NSResponder.insertTab(_:)):
                    let replacement = parent.completionReplacement()
                    if parent.completionKey(.accept) { acceptCompletion(in: textView, replacement: replacement); return true }
                case #selector(NSResponder.cancelOperation(_:)):
                    if parent.completionKey(.cancel) { return true }
                case #selector(NSResponder.insertNewline(_:)):
                    let flags = NSApp.currentEvent?.modifierFlags ?? []
                    if !flags.contains(.shift), !flags.contains(.option) {
                        let replacement = parent.completionReplacement()
                        if parent.completionKey(.accept) {
                            acceptCompletion(in: textView, replacement: replacement)
                            return true
                        }
                    }
                default:
                    break
                }
            }
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.submit()
            }
            return true
        }

        /// The panel accepted a row: `@` removes the token (turned into a chip),
        /// while `/` replaces it with the chosen command. Insertion keeps undo intact.
        private func acceptCompletion(in textView: NSTextView, replacement: String) {
            guard let token = completionToken, token.location + token.length <= (textView.string as NSString).length else { return }
            if replacement.hasPrefix("/"), replacement.last?.isWhitespace != true {
                lastCompletion = (.slash, String(replacement.dropFirst()))
            }
            textView.insertText(replacement, replacementRange: token)
        }

        func acceptSelectedFromPanel() {
            guard let textView, completionToken != nil, !textView.hasMarkedText() else { return }
            let replacement = parent.completionReplacement()
            if parent.completionKey(.accept) {
                acceptCompletion(in: textView, replacement: replacement)
            }
        }

        /// Starts at three lines, grows to about eleven,
        /// then scrolls.
        func measure() {
            guard let textView else { return }
            let width = max(textView.bounds.width, 100)
            let font = textView.font ?? .systemFont(ofSize: 14)
            var string = textView.string.isEmpty ? " " : textView.string
            if string.hasSuffix("\n") { string += " " }
            let bounds = (string as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                           options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
            let natural = ceil(bounds.height) + textView.textContainerInset.height * 2
            let next = min(max(natural, parent.minimumHeight), ComposerTextView.maxHeight)
            textView.enclosingScrollView?.hasVerticalScroller = natural > ComposerTextView.maxHeight
            guard abs(next - parent.height) > 0.5 else { return }
            Task { @MainActor [weak self] in self?.parent.height = next }
        }
    }
}

@MainActor protocol ComposerPaster: AnyObject {
    func focusChanged(_ focused: Bool)
    func measure()
    func paste(files: [URL])
    func paste(image: Data)
    func paste(longText: String)
    func submitWithCommand() -> Bool
}

/// Pasted files and images become attachments, and so does text too long to
/// read in the prompt box (THR-04). Everything else pastes as usual.
final class PastingTextView: NSTextView {
    private weak var paletteAnchor: NSView?
    private var paletteDeadline: TimeInterval = 0

    func showEmojiPalette(at anchor: NSView?) {
        // AppKit requests the insertion rect asynchronously after opening the palette.
        paletteAnchor = anchor
        paletteDeadline = ProcessInfo.processInfo.systemUptime + 0.5
        NSApp.orderFrontCharacterPalette(nil)
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let caret = super.firstRect(forCharacterRange: range, actualRange: actualRange)
        guard let anchor = paletteAnchor else { return caret }
        // Keep the anchor for repeated queries while the popover dismisses.
        guard ProcessInfo.processInfo.systemUptime < paletteDeadline,
              !hasMarkedText(), let window, anchor.window === window else { return caret }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        return NSRect(x: rect.midX, y: rect.minY, width: 0, height: rect.height)
    }

    static let longPasteCharacters = 4000
    static let longPasteLines = 80
    weak var paster: ComposerPaster?

    // Marked text can appear before textDidChange updates the draft.
    var compositionChanged: ((Bool) -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        compositionChanged?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        compositionChanged?(hasMarkedText())
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        compositionChanged?(hasMarkedText())
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           window?.firstResponder === self,
           !hasMarkedText(),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.keyCode == 36 || event.keyCode == 76,
           paster?.submitWithCommand() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        paster?.focusChanged(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        paster?.focusChanged(false)
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previousWidth = bounds.width
        super.setFrameSize(newSize)
        if bounds.width != previousWidth, !string.isEmpty { paster?.measure() }
    }

    override func paste(_ sender: Any?) {
        let board = NSPasteboard.general
        if let paster {
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                return paster.paste(files: urls)
            }
            if let png = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
                return paster.paste(image: png)
            }
            if let text = board.string(forType: .string),
               text.count > Self.longPasteCharacters || text.split(whereSeparator: \.isNewline).count > Self.longPasteLines {
                return paster.paste(longText: text)
            }
        }
        super.paste(sender)
    }
}

/// Keep insertion local to the originating composer, including in split panes.
@MainActor final class ComposerEmojiTarget {
    weak var editor: NSTextView?
    weak var anchor: NSView?

    func choose(_ emoji: String?) {
        // Let the popover release focus before restoring the text responder.
        DispatchQueue.main.async { [weak editor, weak anchor] in
            guard let editor, editor.isEditable, let window = editor.window,
                  window.makeFirstResponder(editor) else { return }
            if let emoji {
                editor.insertText(emoji, replacementRange: NSRange(location: NSNotFound, length: 0))
            } else {
                (editor as? PastingTextView)?.showEmojiPalette(at: anchor)
            }
        }
    }
}

/// A geometry reference only. The SwiftUI button owns all interaction.
struct ComposerEmojiAnchor: NSViewRepresentable {
    let target: ComposerEmojiTarget

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        target.anchor = view
    }
}
