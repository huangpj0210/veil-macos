import AppKit
import UniformTypeIdentifiers
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct TreeEntryRow: View {
    let entry: VPFileEntry
    let depth: Int
    let workspace: String
    let expanded: Bool
    let loadingChildren: Bool
    let selected: Bool
    let onActivate: () -> Void
    let onEdit: () -> Void
    let onCopyPath: () -> Void

    private var absolute: String { (workspace as NSString).appendingPathComponent(entry.path) }

    var body: some View {
        Button(action: onActivate) {
            HStack(spacing: 6) {
                if entry.isDirectory {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .frame(width: 11)
                    Image(systemName: expanded ? "folder.fill" : "folder")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.accent)
                        .frame(width: 15)
                } else {
                    Spacer().frame(width: 11)
                    Image(systemName: WorkspaceImageKind.isImagePath(entry.path) ? "photo" : "doc.text")
                        .font(.system(size: 12))
                        .foregroundStyle(selected ? VeilTheme.accent : VeilTheme.secondaryText)
                        .frame(width: 15)
                }

                Text(verbatim: entry.name)
                    .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if loadingChildren {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.leading, CGFloat(10 + depth * 14))
            .padding(.trailing, 10)
            .padding(.vertical, 5.5)
            .background(selected ? VeilTheme.accent.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text(verbatim: entry.path))
        .contextMenu {
            if !entry.isDirectory, !WorkspaceImageKind.isRasterImagePath(entry.path) {
                Button("inspector.files.edit", action: onEdit)
            }
            if !workspace.isEmpty {
                Button("inspector.files.open") {
                    guard FileManager.default.fileExists(atPath: absolute) else { return }
                    SafeExternalOpen.open(absolute)
                }
                Button("inspector.files.reveal") { Finder.reveal(absolute) }
            }
            Button("inspector.files.copy_path", action: onCopyPath)
        }
    }
}

struct SearchFileRow: View {
    let path: String
    let workspace: String
    let selected: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void
    let onCopyPath: () -> Void

    private var absolute: String { (workspace as NSString).appendingPathComponent(path) }
    private var name: String { (path as NSString).lastPathComponent }
    private var directory: String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                Image(systemName: WorkspaceImageKind.isImagePath(path) ? "photo" : "doc.text")
                    .font(.system(size: 12))
                    .foregroundStyle(selected ? VeilTheme.accent : VeilTheme.secondaryText)
                    .frame(width: 17)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: name)
                        .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    if !directory.isEmpty {
                        Text(verbatim: directory)
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6.5)
            .background(selected ? VeilTheme.accent.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text(verbatim: path))
        .contextMenu {
            if !WorkspaceImageKind.isRasterImagePath(path) {
                Button("inspector.files.edit", action: onEdit)
            }
            if !workspace.isEmpty {
                Button("inspector.files.open") {
                    guard FileManager.default.fileExists(atPath: absolute) else { return }
                    SafeExternalOpen.open(absolute)
                }
                Button("inspector.files.reveal") { Finder.reveal(absolute) }
            }
            Button("inspector.files.copy_path", action: onCopyPath)
        }
    }
}

/// Native AppKit monospaced text editor for lightweight file inspection and editing.
struct LightweightCodeTextView: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let focusToken: Int
    var comment: ((UInt32, String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = .textColor
        textView.insertionPointColor = .textColor
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text
        textView.isSelectable = true
        textView.isEditable = isEditable

        if isEditable, focusToken > 0 {
            context.coordinator.lastFocusToken = focusToken
            scheduleFocus(for: textView)
        }

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.isSelectable = true
        textView.isEditable = isEditable
        // Never overwrite while IME composition is active (I18N-07).
        if !textView.hasMarkedText(), textView.string != text {
            let selectedRange = textView.selectedRange()
            textView.string = text
            let maxLocation = (text as NSString).length
            let clamped = NSRange(
                location: min(selectedRange.location, maxLocation),
                length: min(selectedRange.length, max(0, maxLocation - min(selectedRange.location, maxLocation)))
            )
            textView.setSelectedRange(clamped)
        }
        if focusToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusToken
            if isEditable {
                scheduleFocus(for: textView)
            }
        }
    }

    private func scheduleFocus(for textView: NSTextView) {
        DispatchQueue.main.async { [weak textView] in
            guard let textView, textView.isEditable else { return }
            textView.window?.makeFirstResponder(textView)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: LightweightCodeTextView
        var lastFocusToken = 0

        init(_ parent: LightweightCodeTextView) {
            self.parent = parent
        }

        private var line: FileCommentSelection?

        func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            guard parent.comment != nil, !textView.hasMarkedText() else { return menu }
            let selected = textView.selectedRange()
            let range = NSLocationInRange(charIndex, selected) ? selected : NSRange(location: charIndex, length: 0)
            guard let selection = FileCommentSelection(text: textView.string, range: range) else { return menu }
            line = selection
            let item = NSMenuItem(title: String(localized: "review.comment.file"), action: #selector(addComment), keyEquivalent: "")
            item.target = self
            menu.insertItem(.separator(), at: 0)
            menu.insertItem(item, at: 0)
            return menu
        }

        @MainActor @objc private func addComment() {
            if let line { parent.comment?(line.number, line.snippet) }
            line = nil
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if !textView.hasMarkedText() {
                parent.text = textView.string
            }
        }
    }
}

struct FilesPanelConflictBanner: View {
    let savingFile: Bool
    let onReload: () -> Void
    let onOverwrite: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.warning)
            Text("inspector.files.conflict.message")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("inspector.files.conflict.reload", action: onReload)
                .buttonStyle(SecondaryCapsuleStyle())
            Button("inspector.files.conflict.overwrite", action: onOverwrite)
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(savingFile)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(VeilTheme.warning.opacity(0.10))
    }
}

struct FilesPanelFooter: View {
    let file: VPFileReadResponse
    let draftContent: String
    let isShowingImagePreview: Bool
    let decodedImage: DecodedFileImage?
    let imageViewportSize: CGSize
    @Binding var imageZoom: FileImageZoomMode
    let isEffectivelyEditing: Bool
    let savingFile: Bool
    let savedBadge: Bool
    let fileFailure: VPVeilError?
    let conflictError: Bool

    var body: some View {
        let lineCount = draftContent.isEmpty ? 0 : draftContent.split(separator: "\n", omittingEmptySubsequences: false).count
        let byteCount = Int64(draftContent.utf8.count)
        let formattedSize = ByteCountFormatter.string(
            fromByteCount: file.isBinary || file.tooLarge ? Int64(file.sizeBytes) : byteCount,
            countStyle: .file
        )

        if isShowingImagePreview {
            let formatBadge = WorkspaceImageKind.formatLabel(mediaType: file.mediaType, path: file.path)
            HStack(spacing: 10) {
                if let decoded = decodedImage {
                    if let px = decoded.pixelDimensions {
                        Text("inspector.files.footer.dimensions \(Int64(px.width)) \(Int64(px.height))")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                    } else if let vec = decoded.vectorDimensions {
                        Text("inspector.files.footer.vector_dimensions \(Int64(vec.width)) \(Int64(vec.height))")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                }
                Text(verbatim: formattedSize)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                Text(verbatim: formatBadge)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(VeilTheme.tertiaryText)
                Spacer(minLength: 0)
                if savingFile {
                    ProgressView().controlSize(.mini)
                } else if savedBadge {
                    Text("inspector.files.saved")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.added)
                }
                if let decoded = decodedImage {
                    FileImageZoomControls(
                        displaySize: decoded.displaySize,
                        viewportSize: imageViewportSize,
                        zoom: $imageZoom
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        } else {
            HStack(spacing: 10) {
                if !file.isBinary && !file.tooLarge {
                    Text("inspector.files.footer.lines \(lineCount)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Text(verbatim: formattedSize)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                if !file.isBinary {
                    Text("inspector.files.encoding.utf8")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                if !file.isBinary && !file.tooLarge {
                    if file.readOnly {
                        Text("inspector.files.read_only")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.warning)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(VeilTheme.warning.opacity(0.12), in: Capsule())
                    } else if isEffectivelyEditing {
                        Text("inspector.files.editing")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                    } else {
                        Text("inspector.files.read_only")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(VeilTheme.secondaryText.opacity(0.12), in: Capsule())
                            .help(Text("inspector.files.read_only.hint"))
                    }
                }
                Spacer(minLength: 0)
                if savingFile {
                    ProgressView().controlSize(.mini)
                } else if savedBadge {
                    Text("inspector.files.saved")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.added)
                } else if let fileFailure, conflictError {
                    Text(verbatim: ErrorText.describe(fileFailure))
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.danger)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

/// Files whose default "open" action executes code — `.command` in Terminal or
/// application bundles — must never launch from a file reference: the user
/// clicked to view, not to run. Reveal those in Finder instead (THR-04).
enum SafeExternalOpen {
    static func open(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if executesOnOpen(path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Non-file URLs (mailto:, ssh:, …) open as usual; `file:` links — which
    /// terminal output can mint without any approval — get the execution guard.
    static func open(_ url: URL) {
        if url.isFileURL {
            open(url.path)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Empirically (macOS 27): `.command` and extension-less executables run in
    /// Terminal, app bundles launch, but `.sh`/`.py` open as text — so neither
    /// the extension nor shellScript conformance alone is a safe discriminator.
    /// The system type identifier catches extension-less `public.unix-executable`
    /// files that a purely extension-based lookup would miss entirely.
    private static func executesOnOpen(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if let identifier = try? url.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier,
           let type = UTType(identifier) {
            if type.conforms(to: .application) || type.conforms(to: .unixExecutable) {
                return true
            }
            if type.identifier == "com.apple.terminal.shell-script" {
                return true
            }
        }
        let ext = (path as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        if type.conforms(to: .application) { return true }
        return type.identifier == "com.apple.terminal.shell-script"
    }
}
