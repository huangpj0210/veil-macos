import SwiftUI
import AppKit

final class MarkdownRenderingCache {
    private final class Blocks: NSObject {
        let value: [MarkdownBlock]
        init(_ value: [MarkdownBlock]) { self.value = value }
    }

    private final class Attributed: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private struct StreamState {
        var guardPrefix: String
        var guardPrefixUTF8Count: Int
        var reparseUTF8Offset: Int
        var stableBlocks: [MarkdownBlock]
        var lastSource: String
        var lastSourceUTF8Count: Int
        var lastBlocks: [MarkdownBlock]
    }

    @MainActor static let shared = MarkdownRenderingCache()
    private static let streamStateLimit = 16
    private let blocks = NSCache<NSString, Blocks>()
    private let inline = NSCache<NSString, Attributed>()
    private let highlights = NSCache<NSString, Attributed>()
    private var streamStates: [StreamState] = []

    init() {
        blocks.countLimit = 1024
        blocks.totalCostLimit = 16 * 1024 * 1024
        inline.countLimit = 8192
        inline.totalCostLimit = 32 * 1024 * 1024
        highlights.countLimit = 512
        highlights.totalCostLimit = 16 * 1024 * 1024
    }

    fileprivate static func utf8StartsWith(_ source: String, sourceCount: Int, prefix: String, prefixCount: Int) -> Bool {
        guard sourceCount >= prefixCount else { return false }
        guard prefixCount > 0 else { return true }
        if let matched = source.utf8.withContiguousStorageIfAvailable({ srcBuf -> Bool? in
            prefix.utf8.withContiguousStorageIfAvailable { preBuf in
                guard srcBuf.count >= prefixCount, preBuf.count == prefixCount else { return false }
                return memcmp(srcBuf.baseAddress!, preBuf.baseAddress!, prefixCount) == 0
            }
        }), let result = matched {
            return result
        }
        var contiguousSource = source
        contiguousSource.makeContiguousUTF8()
        var contiguousPrefix = prefix
        contiguousPrefix.makeContiguousUTF8()
        return contiguousSource.utf8.withContiguousStorageIfAvailable { srcBuf in
            contiguousPrefix.utf8.withContiguousStorageIfAvailable { preBuf in
                guard srcBuf.count >= prefixCount, preBuf.count == prefixCount else { return false }
                return memcmp(srcBuf.baseAddress!, preBuf.baseAddress!, prefixCount) == 0
            } ?? false
        } ?? false
    }

    private static func sliceUTF8(_ source: String, from startOffset: Int, to endOffset: Int? = nil) -> String {
        if let sliced = source.utf8.withContiguousStorageIfAvailable({ buf -> String in
            let upper = endOffset ?? buf.count
            return String(decoding: buf[startOffset..<upper], as: UTF8.self)
        }) {
            return sliced
        }
        var contiguous = source
        contiguous.makeContiguousUTF8()
        return contiguous.utf8.withContiguousStorageIfAvailable { buf in
            let upper = endOffset ?? buf.count
            return String(decoding: buf[startOffset..<upper], as: UTF8.self)
        } ?? source
    }

    // Only completed immutable results cross from the worker to the main actor.
    // Streaming parse state stays on its original executor.
    func cachedBlocks(_ source: String) -> [MarkdownBlock]? {
        blocks.object(forKey: source as NSString)?.value
    }

    func storeBlocks(_ value: [MarkdownBlock], source: String) {
        blocks.setObject(Blocks(value), forKey: source as NSString, cost: source.utf8.count)
    }

    func blocks(for rawSource: String) -> [MarkdownBlock] {
        var source = rawSource
        source.makeContiguousUTF8()
        let sourceCount = source.utf8.count
        if let exactIndex = streamStates.firstIndex(where: {
            $0.lastSourceUTF8Count == sourceCount
                && Self.utf8StartsWith(source, sourceCount: sourceCount, prefix: $0.lastSource, prefixCount: sourceCount)
        }) {
            let hit = streamStates.remove(at: exactIndex)
            streamStates.insert(hit, at: 0)
            return hit.lastBlocks
        }

        var bestIndex: Int?
        var bestPrefixBytes = 0
        for (index, state) in streamStates.enumerated() {
            let prefixCount = state.guardPrefixUTF8Count
            if prefixCount > bestPrefixBytes,
               Self.utf8StartsWith(source, sourceCount: sourceCount, prefix: state.guardPrefix, prefixCount: prefixCount) {
                bestIndex = index
                bestPrefixBytes = prefixCount
            }
        }

        if let bestIndex {
            var state = streamStates.remove(at: bestIndex)
            let tailSource = Self.sliceUTF8(source, from: state.reparseUTF8Offset)
            let tail = MarkdownParser.parseTopLevel(tailSource)
            let combined = state.stableBlocks + tail.blocks
            if tail.blocks.count >= 3 {
                let keepCount = tail.blocks.count - 2
                state.stableBlocks.append(contentsOf: tail.blocks[..<keepCount])
                let rebaseDelta = tailSource.utf8.distance(from: tailSource.utf8.startIndex, to: tail.startIndices[keepCount])
                let guardDelta = tailSource.utf8.distance(from: tailSource.utf8.startIndex, to: tail.startIndices[tail.blocks.count - 1])
                let newGuardCount = state.reparseUTF8Offset + guardDelta
                state.reparseUTF8Offset += rebaseDelta
                var newGuard = Self.sliceUTF8(source, from: 0, to: newGuardCount)
                newGuard.makeContiguousUTF8()
                state.guardPrefix = newGuard
                state.guardPrefixUTF8Count = newGuardCount
            }
            state.lastSource = source
            state.lastSourceUTF8Count = sourceCount
            state.lastBlocks = combined
            streamStates.insert(state, at: 0)
            return combined
        }

        let key = source as NSString
        if let cached = blocks.object(forKey: key) { return cached.value }

        let parsed = MarkdownParser.parseTopLevel(source)
        blocks.setObject(Blocks(parsed.blocks), forKey: key, cost: sourceCount)
        if parsed.blocks.count >= 3, sourceCount >= 512 {
            let count = parsed.blocks.count
            let reparseOffset = source.utf8.distance(from: source.utf8.startIndex, to: parsed.startIndices[count - 2])
            let guardCount = source.utf8.distance(from: source.utf8.startIndex, to: parsed.startIndices[count - 1])
            var guardPrefix = Self.sliceUTF8(source, from: 0, to: guardCount)
            guardPrefix.makeContiguousUTF8()
            let entry = StreamState(
                guardPrefix: guardPrefix,
                guardPrefixUTF8Count: guardCount,
                reparseUTF8Offset: reparseOffset,
                stableBlocks: Array(parsed.blocks[..<(count - 2)]),
                lastSource: source,
                lastSourceUTF8Count: sourceCount,
                lastBlocks: parsed.blocks
            )
            streamStates.insert(entry, at: 0)
            if streamStates.count > Self.streamStateLimit {
                streamStates.removeLast(streamStates.count - Self.streamStateLimit)
            }
        }
        return parsed.blocks
    }

    func inline(_ source: String, size: CGFloat, enableFileLinks: Bool) -> AttributedString? {
        inline.object(forKey: Self.inlineKey(source, size, enableFileLinks))?.value
    }

    func storeInline(_ value: AttributedString, source: String, size: CGFloat, enableFileLinks: Bool) {
        inline.setObject(Attributed(value), forKey: Self.inlineKey(source, size, enableFileLinks), cost: source.utf8.count)
    }

    func highlight(_ code: String, language: String?) -> AttributedString? {
        highlights.object(forKey: Self.highlightKey(code, language))?.value
    }

    func storeHighlight(_ value: AttributedString, code: String, language: String?) {
        highlights.setObject(Attributed(value), forKey: Self.highlightKey(code, language), cost: code.utf8.count)
    }

    private static func inlineKey(_ source: String, _ size: CGFloat, _ enableFileLinks: Bool) -> NSString {
        "\(size)\u{0}\(enableFileLinks ? 1 : 0)\u{0}\(source)" as NSString
    }

    private static func highlightKey(_ code: String, _ language: String?) -> NSString {
        "\(language ?? "")\u{0}\(code)" as NSString
    }
}

/// Keep the mutable incremental cache isolated from the short, synchronous
/// path. A long paragraph cannot hold a lock needed by the main actor.
actor MarkdownRenderWorker {
    static let shared = MarkdownRenderWorker()
    private let cache = MarkdownRenderingCache()

    @MainActor static func renderBlocks(_ text: String) async -> [MarkdownBlock] {
        let value = await shared.blocks(text)
        if !Task.isCancelled { MarkdownRenderingCache.shared.storeBlocks(value, source: text) }
        return value
    }

    @MainActor static func renderInline(_ text: String, size: CGFloat, links: Bool) async -> AttributedString {
        let value = await shared.inline(text, size: size, fileLinks: links)
        if !Task.isCancelled {
            MarkdownRenderingCache.shared.storeInline(value, source: text, size: size, enableFileLinks: links)
        }
        return value
    }

    func blocks(_ source: String) -> [MarkdownBlock] {
        guard !Task.isCancelled else { return [] }
        return cache.blocks(for: source)
    }

    func inline(_ source: String, size: CGFloat, fileLinks: Bool) -> AttributedString {
        guard !Task.isCancelled else { return AttributedString() }
        return InlineText.render(source, size: size, enableFileLinks: fileLinks, cache: cache)
    }
}

/// One active render plus the latest pending source per visible block. Faster
/// token arrival cannot starve the renderer by repeatedly cancelling its work.
private struct DeferredMarkdown<Value: Sendable, Content: View>: View {
    let source: String
    let render: @Sendable (String) async -> Value
    @ViewBuilder let content: (Value?) -> Content
    @State private var result: (String, Value)?
    @State private var updates: AsyncStream<String>.Continuation?

    private var display: Value? {
        guard let (previous, rendered) = result,
              MarkdownRenderingCache.utf8StartsWith(source, sourceCount: source.utf8.count,
                                                     prefix: previous, prefixCount: previous.utf8.count) else { return nil }
        return rendered
    }

    var body: some View {
        content(display)
            .onChange(of: source) { _, next in updates?.yield(next) }
            .task {
                let stream = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
                updates = stream.continuation
                defer { stream.continuation.finish() }
                stream.continuation.yield(source)
                for await text in stream.stream {
                    guard !Task.isCancelled else { return }
                    let rendered = await render(text)
                    guard !Task.isCancelled else { return }
                    result = (text, rendered)
                }
            }
    }
}

/// Agent-authored Markdown. Text is shown, never executed (SEC-06); links open
/// only when clicked.
public struct MarkdownView: View, Equatable {
    @Environment(\.veilFontScale) private var fontScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let text: String
    let fontSize: CGFloat
    let muted: Bool

    public init(_ text: String, fontSize: CGFloat = 14, muted: Bool = false) {
        self.text = text
        self.fontSize = fontSize
        self.muted = muted
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.fontSize == rhs.fontSize && lhs.muted == rhs.muted
    }

    private var effectiveFontSize: CGFloat {
        fontSize * fontScale * VeilDynamicType.multiplier(for: dynamicTypeSize)
    }

    public var body: some View {
        if text.utf8.count < 2048 {
            rendered(MarkdownRenderingCache.shared.blocks(for: text))
        } else {
            DeferredMarkdown(source: text, render: { await MarkdownRenderWorker.renderBlocks($0) }) { blocks in
                if let blocks = MarkdownRenderingCache.shared.cachedBlocks(text) ?? blocks {
                    rendered(blocks)
                } else {
                    ProgressView { Text("markdown.rendering", bundle: .module) }
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func rendered(_ blocks: [MarkdownBlock]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, fontSize: effectiveFontSize, muted: muted)
                    .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let fontSize: CGFloat
    let muted: Bool

    var body: some View {
        switch block {
        case let .heading(level, text):
            InlineText(text, size: level == 1 ? fontSize + 4 : level == 2 ? fontSize + 2 : fontSize, weight: .semibold, muted: muted)
                .equatable()
                .padding(.top, level <= 2 ? 4 : 2)
        case let .paragraph(text):
            let remoteImages = MarkdownRemoteImages.extract(from: text)
            if remoteImages.isEmpty {
                InlineText(text, size: fontSize, muted: muted)
                    .equatable()
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    InlineText(text, size: fontSize, muted: muted)
                        .equatable()
                    ForEach(remoteImages, id: \.url) { image in
                        MarkdownRemoteImageCard(image: image)
                    }
                }
            }
        case let .code(language, code):
            CodeBlockView(language: language, code: code)
        case let .list(items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        marker(item)
                        InlineText(item.text, size: fontSize, muted: muted)
                            .equatable()
                    }
                    .padding(.leading, CGFloat(item.depth) * 18)
                }
            }
        case let .quote(blocks):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(VeilTheme.tick).frame(width: 3)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, inner in
                        MarkdownBlockView(block: inner, fontSize: fontSize, muted: muted)
                            .equatable()
                    }
                }
                .foregroundStyle(VeilTheme.secondaryText)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Rectangle().fill(VeilTheme.separator).frame(height: 1).padding(.vertical, 4)
        case let .table(header, rows):
            TableBlockView(header: header, rows: rows, fontSize: fontSize, muted: muted)
        }
    }

    @ViewBuilder private func marker(_ item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: fontSize - 1))
                .foregroundStyle(checked ? VeilTheme.accent : VeilTheme.secondaryText)
        } else if item.isOrdered {
            Text(verbatim: item.marker)
                .font(.system(size: fontSize).monospacedDigit())
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(minWidth: 16, alignment: .trailing)
        } else {
            Text(verbatim: item.depth == 0 ? "•" : "◦")
                .font(.system(size: fontSize))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(minWidth: 10, alignment: .center)
        }
    }
}

private extension View {
    @ViewBuilder
    func interceptMarkdownFileLinks(_ action: MarkdownFileLinkAction?, webURL: MarkdownWebLinkAction? = nil) -> some View {
        if action != nil || webURL != nil {
            environment(\.openURL, OpenURLAction { url in
                if let action, let ref = MarkdownFileLinks.parseURL(url) {
                    action(ref)
                    return .handled
                }
                if let webURL, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                   webURL(url) {
                    return .handled
                }
                // `file:` links must never reach `.systemAction`: opening an
                // executable that way runs it outside any approval flow. Route
                // them through the same file-link handler as `veil-file` refs;
                // where no handler exists the click is simply inert.
                if url.scheme?.lowercased() == "file" {
                    if let action {
                        action(MarkdownFileReference(path: url.path, line: nil))
                    }
                    return .handled
                }
                return .systemAction
            })
        } else {
            self
        }
    }
}

/// Inline Markdown (emphasis, code, links) with code spans drawn as chips.
public struct InlineText: View, Equatable {
    @Environment(\.veilOpenFileLink) private var openFileLink
    @Environment(\.veilOpenWebURL) private var openWebURL
    let text: String
    let size: CGFloat
    let weight: Font.Weight
    let muted: Bool

    public init(_ text: String, size: CGFloat, weight: Font.Weight = .regular, muted: Bool = false) {
        self.text = text
        self.size = size
        self.weight = weight
        self.muted = muted
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.size == rhs.size && lhs.weight == rhs.weight && lhs.muted == rhs.muted
    }

    public var body: some View {
        let links = openFileLink != nil
        Group {
            if text.utf8.count < 1024 {
                content(Self.attributed(text, size: size, enableFileLinks: links))
            } else {
                DeferredMarkdown(source: text, render: { [size] source in
                    await MarkdownRenderWorker.renderInline(source, size: size, links: links)
                }) { rendered in
                    if let value = MarkdownRenderingCache.shared.inline(text, size: size, enableFileLinks: links) ?? rendered {
                        content(value)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .id(InlineStyle(size: size, fileLinks: links))
            }
        }
            .font(.system(size: size, weight: weight))
            .lineSpacing(3)
            .foregroundStyle(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
            .tint(VeilTheme.link)
            .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func content(_ value: AttributedString) -> some View {
        if value.runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) {
            SelectableMarkdown(value: value, size: size, weight: weight, muted: muted)
        } else {
            Text(value)
        }
    }

    private struct InlineStyle: Hashable {
        let size: CGFloat
        let fileLinks: Bool
    }

    nonisolated private static func containsInlineSyntax(_ text: String) -> Bool {
        for byte in text.utf8 {
            switch byte {
            case 0x60, 0x2A, 0x5F, 0x5B, 0x21, 0x7E, 0x3C, 0x5C, 0x26, 0x3A:
                return true
            default:
                continue
            }
        }
        return false
    }

    public static func attributed(_ text: String, size: CGFloat, enableFileLinks: Bool = false) -> AttributedString {
        render(text, size: size, enableFileLinks: enableFileLinks, cache: .shared)
    }

    nonisolated static func render(_ text: String, size: CGFloat, enableFileLinks: Bool,
                                   cache: MarkdownRenderingCache) -> AttributedString {
        if let cached = cache.inline(text, size: size, enableFileLinks: enableFileLinks) {
            return cached
        }
        guard containsInlineSyntax(text) else {
            let plain = AttributedString(text)
            cache.storeInline(plain, source: text, size: size, enableFileLinks: enableFileLinks)
            return plain
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard var attributed = try? AttributedString(markdown: text, options: options) else {
            let plain = AttributedString(text)
            cache.storeInline(plain, source: text, size: size, enableFileLinks: enableFileLinks)
            return plain
        }
        for run in attributed.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                attributed[run.range].font = .system(size: size - 1, design: .monospaced)
                attributed[run.range].backgroundColor = VeilTheme.inlineCode
                if enableFileLinks, run.link == nil {
                    let raw = String(attributed[run.range].characters)
                    if let ref = MarkdownFileLinks.parseCandidate(raw),
                       let url = MarkdownFileLinks.url(for: ref) {
                        attributed[run.range].link = url
                        attributed[run.range].foregroundColor = VeilTheme.link
                    }
                }
            }
            if run.link != nil { attributed[run.range].foregroundColor = VeilTheme.link }
        }
        cache.storeInline(attributed, source: text, size: size, enableFileLinks: enableFileLinks)
        return attributed
    }
}

// Grid measures ideal sizes without a width in a horizontal ScrollView.
// Constrain the text during measurement so wrapped lines contribute to row height.
private struct TableCellLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let cell = subviews.first else { return .zero }
        let maxWidth: CGFloat = 320
        let width = min(proposal.width ?? maxWidth, maxWidth)
        return cell.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

struct TableBlockView: View {
    @Environment(\.veilOpenFileLink) private var openFileLink
    @Environment(\.veilOpenWebURL) private var openWebURL
    let header: [String]
    let rows: [[String]]
    let fontSize: CGFloat
    let muted: Bool

    @State private var contentWidth: CGFloat = 0
    @State private var viewportWidth: CGFloat = 0

    static func overflows(content: CGFloat, viewport: CGFloat) -> Bool {
        viewport > 0 && content > viewport + 1
    }

    private enum EdgeID { case start, end }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                if Self.overflows(content: contentWidth, viewport: viewportWidth) {
                    HStack(spacing: 8) {
                        Label { Text("markdown.scroll", bundle: .module) } icon: { Image(systemName: "arrow.left.and.right") }
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button { proxy.scrollTo(EdgeID.start, anchor: .leading) } label: { Image(systemName: "chevron.left.to.line") }
                            .accessibilityLabel(Text("markdown.first", bundle: .module))
                        Button { proxy.scrollTo(EdgeID.end, anchor: .trailing) } label: { Image(systemName: "chevron.right.to.line") }
                            .accessibilityLabel(Text("markdown.last", bundle: .module))
                    }
                    .controlSize(.small).padding(.horizontal, 12).padding(.top, 8).fixedSize(horizontal: false, vertical: true)
                }
                table.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
            }
        }
        .background(VeilTheme.codeBackground.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func tableCell(_ text: String, weight: Font.Weight) -> some View {
        TableCellLayout {
            Text(InlineText.attributed(text, size: fontSize - 1, enableFileLinks: openFileLink != nil))
                .font(.system(size: fontSize - 1, weight: weight))
                .lineLimit(nil)
        }
    }

    private var table: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                Color.clear.frame(width: 1, height: 1).id(EdgeID.start)
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 7) {
                    GridRow {
                        ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                            tableCell(cell, weight: .semibold)
                        }
                    }
                    Rectangle().fill(VeilTheme.separator).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                tableCell(cell, weight: .regular)
                            }
                        }
                    }
                }
                .foregroundStyle(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
                .tint(VeilTheme.link)
                .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
                .textSelection(.enabled)
                .padding(12)
                Color.clear.frame(width: 1, height: 1).id(EdgeID.end)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        }
        .scrollIndicators(.visible, axes: .horizontal)
    }
}
