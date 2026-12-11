import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Block-level Markdown as agents write it: paragraphs, headings, fenced code,
/// lists, quotes, rules and pipe tables. Inline syntax is left to
/// `AttributedString`. An unterminated fence (still streaming) is a code block
/// that runs to the end, so output never jumps when the fence closes.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case code(language: String?, code: String)
    case list([MarkdownListItem])
    case quote([MarkdownBlock])
    case rule
    case table(header: [String], rows: [[String]])
}

public struct MarkdownListItem: Equatable, Sendable {
    /// The source marker ("3.", "-"); ordered lists keep the author's numbers.
    public var marker: String
    public var text: String
    public var depth: Int
    /// `- [ ]` / `- [x]` task items.
    public var checked: Bool?

    public init(marker: String, text: String, depth: Int, checked: Bool? = nil) {
        self.marker = marker
        self.text = text
        self.depth = depth
        self.checked = checked
    }

    public var isOrdered: Bool { marker.first?.isNumber == true }
}

public enum MarkdownParser {
    private static let maxQuoteDepth = 32

    public static func blocks(_ source: String) -> [MarkdownBlock] {
        parseTopLevel(source).blocks
    }

    static func parseTopLevel(_ source: String) -> (blocks: [MarkdownBlock], startIndices: [String.Index]) {
        var starts: [String.Index] = []
        let parsed = blocks(source, depth: 0, startIndices: &starts)
        return (parsed, starts)
    }

    private static func splitLines(_ source: String) -> [(text: String, start: String.Index)] {
        let utf8 = source.utf8
        var lines: [(String, String.Index)] = []
        var lineStart = utf8.startIndex
        var cursor = lineStart
        while cursor < utf8.endIndex {
            if utf8[cursor] == 0x0A {
                var lineEnd = cursor
                if lineEnd > lineStart, utf8[utf8.index(before: lineEnd)] == 0x0D {
                    lineEnd = utf8.index(before: lineEnd)
                }
                lines.append((String(decoding: utf8[lineStart..<lineEnd], as: UTF8.self), lineStart))
                cursor = utf8.index(after: cursor)
                lineStart = cursor
            } else {
                cursor = utf8.index(after: cursor)
            }
        }
        lines.append((String(decoding: utf8[lineStart..<utf8.endIndex], as: UTF8.self), lineStart))
        return lines
    }

    private static func blocks(_ source: String, depth: Int) -> [MarkdownBlock] {
        var unusedStarts: [String.Index]?
        return blocksImpl(source, depth: depth, startIndices: &unusedStarts)
    }

    private static func blocks(_ source: String, depth: Int, startIndices: inout [String.Index]) -> [MarkdownBlock] {
        var collected: [String.Index]? = []
        let result = blocksImpl(source, depth: depth, startIndices: &collected)
        if let collected { startIndices = collected }
        return result
    }

    private static func blocksImpl(_ source: String, depth: Int, startIndices: inout [String.Index]?) -> [MarkdownBlock] {
        let lines = splitLines(source)
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var paragraphStart: String.Index?
        var items: [MarkdownListItem] = []
        var listStart: String.Index?
        var index = 0

        func appendBlock(_ block: MarkdownBlock, start: String.Index) {
            blocks.append(block)
            startIndices?.append(start)
        }

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            appendBlock(.paragraph(paragraph.joined(separator: "\n")), start: paragraphStart ?? source.startIndex)
            paragraph = []
            paragraphStart = nil
        }
        func flushList() {
            guard !items.isEmpty else { return }
            appendBlock(.list(items), start: listStart ?? source.startIndex)
            items = []
            listStart = nil
        }
        func flush() {
            flushParagraph()
            flushList()
        }

        while index < lines.count {
            let line = lines[index].text
            let lineStart = lines[index].start
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let fence = Fence(line) {
                flush()
                var body: [String] = []
                index += 1
                while index < lines.count, !fence.closes(lines[index].text) {
                    body.append(fence.strip(lines[index].text))
                    index += 1
                }
                index += 1
                appendBlock(.code(language: fence.language, code: body.joined(separator: "\n")), start: lineStart)
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                // A blank line ends a list unless the next line continues it.
                if !items.isEmpty, !(index + 1 < lines.count && (listItem(lines[index + 1].text) != nil || indent(of: lines[index + 1].text) >= 2)) {
                    flushList()
                }
                index += 1
                continue
            }
            if let heading = heading(line) {
                flush()
                appendBlock(heading, start: lineStart)
                index += 1
                continue
            }
            if isRule(trimmed) {
                flush()
                appendBlock(.rule, start: lineStart)
                index += 1
                continue
            }
            if trimmed.hasPrefix(">") && depth < maxQuoteDepth {
                flush()
                var quoted: [String] = []
                while index < lines.count {
                    let current = lines[index].text.trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    var content = current.dropFirst()
                    if content.first == " " { content = content.dropFirst() }
                    quoted.append(String(content))
                    index += 1
                }
                appendBlock(.quote(Self.blocks(quoted.joined(separator: "\n"), depth: depth + 1)), start: lineStart)
                continue
            }
            if line.contains("|"), index + 1 < lines.count, isTableSeparator(lines[index + 1].text) {
                flush()
                let header = cells(line)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, lines[index].text.contains("|"), !lines[index].text.trimmingCharacters(in: .whitespaces).isEmpty {
                    var row = cells(lines[index].text)
                    if row.count < header.count { row += Array(repeating: "", count: header.count - row.count) }
                    rows.append(Array(row.prefix(header.count)))
                    index += 1
                }
                appendBlock(.table(header: header, rows: rows), start: lineStart)
                continue
            }
            if let item = listItem(line) {
                flushParagraph()
                if items.isEmpty { listStart = lineStart }
                items.append(item)
                index += 1
                continue
            }
            if !items.isEmpty {
                // Continuation (indented or lazy) of the last list item.
                items[items.count - 1].text += "\n" + trimmed
                index += 1
                continue
            }
            if trimmed.allSatisfy({ $0 == "=" }), !paragraph.isEmpty {
                let text = paragraph.joined(separator: "\n")
                let start = paragraphStart ?? lineStart
                paragraph = []
                paragraphStart = nil
                appendBlock(.heading(level: 1, text: text), start: start)
                index += 1
                continue
            }
            if paragraph.isEmpty { paragraphStart = lineStart }
            paragraph.append(line)
            index += 1
        }
        flush()
        return blocks
    }

    private struct Fence {
        let marker: Character
        let length: Int
        let indent: Int
        let language: String?

        init?(_ line: String) {
            let indent = MarkdownParser.indent(of: line)
            let rest = line.drop { $0 == " " || $0 == "\t" }
            guard let first = rest.first, first == "`" || first == "~" else { return nil }
            let length = rest.prefix { $0 == first }.count
            guard length >= 3 else { return nil }
            let info = rest.dropFirst(length).trimmingCharacters(in: .whitespaces)
            if first == "`", info.contains("`") { return nil }
            marker = first
            self.length = length
            self.indent = indent
            language = info.split(separator: " ").first.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
        }

        func closes(_ line: String) -> Bool {
            let rest = line.trimmingCharacters(in: .whitespaces)
            return rest.count >= length && rest.allSatisfy { $0 == marker }
        }

        /// Removes the fence's own indentation (fences nested in list items).
        func strip(_ line: String) -> String {
            var remaining = indent
            var start = line.startIndex
            while remaining > 0, start < line.endIndex, line[start] == " " {
                start = line.index(after: start)
                remaining -= 1
            }
            return String(line[start...])
        }
    }

    static func indent(of line: String) -> Int {
        var count = 0
        for character in line {
            if character == " " { count += 1 } else if character == "\t" { count += 4 } else { break }
        }
        return count
    }

    static func heading(_ line: String) -> MarkdownBlock? {
        guard indent(of: line) <= 3 else { return nil }
        let rest = line.trimmingCharacters(in: .whitespaces)
        let hashes = rest.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let after = rest.dropFirst(hashes)
        guard after.isEmpty || after.first == " " else { return nil }
        var text = after.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        return .heading(level: hashes, text: text.trimmingCharacters(in: .whitespaces))
    }

    static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { $0 != " " }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    static func listItem(_ line: String) -> MarkdownListItem? {
        let depth = indent(of: line) / 2
        let rest = line.drop { $0 == " " || $0 == "\t" }
        var marker: String
        var body: Substring
        if let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            marker = String(first)
            body = rest.dropFirst(2)
        } else {
            let digits = rest.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9 else { return nil }
            let after = rest.dropFirst(digits.count)
            guard let punctuation = after.first, punctuation == "." || punctuation == ")", after.dropFirst().first == " " else { return nil }
            marker = String(digits) + "."
            body = after.dropFirst(2)
        }
        var checked: Bool?
        if !marker.first!.isNumber {
            if body.hasPrefix("[ ] ") { checked = false; body = body.dropFirst(4) }
            else if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") { checked = true; body = body.dropFirst(4) }
        }
        if marker == "*" || marker == "+" { marker = "-" }
        return MarkdownListItem(marker: marker, text: body.trimmingCharacters(in: .whitespaces), depth: depth, checked: checked)
    }

    static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        let parts = cells(trimmed)
        return !parts.isEmpty && parts.allSatisfy { cell in
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 3 && core.allSatisfy { $0 == "-" }
        }
    }

    static func cells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|"), !trimmed.hasSuffix("\\|") { trimmed.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in trimmed {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

// MARK: - Views

@MainActor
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

    static let shared = MarkdownRenderingCache()
    private static let streamStateLimit = 16
    private let blocks = NSCache<NSString, Blocks>()
    private let inline = NSCache<NSString, Attributed>()
    private let highlights = NSCache<NSString, Attributed>()
    private var streamStates: [StreamState] = []

    private init() {
        blocks.countLimit = 1024
        blocks.totalCostLimit = 16 * 1024 * 1024
        inline.countLimit = 8192
        inline.totalCostLimit = 32 * 1024 * 1024
        highlights.countLimit = 512
        highlights.totalCostLimit = 16 * 1024 * 1024
    }

    private static func utf8StartsWith(_ source: String, sourceCount: Int, prefix: String, prefixCount: Int) -> Bool {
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

/// Agent-authored Markdown. Text is shown, never executed (SEC-06); links open
/// only when clicked.
public struct MarkdownView: View, Equatable {
    let text: String
    let fontSize: CGFloat
    let muted: Bool

    public init(_ text: String, fontSize: CGFloat = 14, muted: Bool = false) {
        self.text = text
        self.fontSize = fontSize
        self.muted = muted
    }

    public var body: some View {
        let blocks = MarkdownRenderingCache.shared.blocks(for: text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, fontSize: fontSize, muted: muted)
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
            InlineText(text, size: fontSize, muted: muted)
                .equatable()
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
        Text(Self.attributed(text, size: size, enableFileLinks: openFileLink != nil))
            .font(.system(size: size, weight: weight))
            .lineSpacing(3)
            .foregroundStyle(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
            .tint(VeilTheme.link)
            .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func containsInlineSyntax(_ text: String) -> Bool {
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
        if let cached = MarkdownRenderingCache.shared.inline(text, size: size, enableFileLinks: enableFileLinks) {
            return cached
        }
        guard containsInlineSyntax(text) else {
            let plain = AttributedString(text)
            MarkdownRenderingCache.shared.storeInline(plain, source: text, size: size, enableFileLinks: enableFileLinks)
            return plain
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard var attributed = try? AttributedString(markdown: text, options: options) else {
            let plain = AttributedString(text)
            MarkdownRenderingCache.shared.storeInline(plain, source: text, size: size, enableFileLinks: enableFileLinks)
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
        MarkdownRenderingCache.shared.storeInline(attributed, source: text, size: size, enableFileLinks: enableFileLinks)
        return attributed
    }
}

/// A fenced code block: language header, copy and wrap controls (§16.2).
public struct CodeBlockView: View {
    private struct HighlightKey: Equatable {
        let language: String?
        let code: String
    }

    private struct Highlighted {
        let key: HighlightKey
        let text: AttributedString
    }

    let language: String?
    let code: String
    @State private var wrap = false
    @State private var copied = false
    @State private var highlighted: Highlighted?

    public init(language: String?, code: String) {
        self.language = language
        self.code = code
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 10, weight: .semibold))
                if let name = CodeLanguage.displayName(language) {
                    Text(verbatim: name)
                } else {
                    Text("code.language.none", bundle: .module)
                }
                Spacer()
                Button { wrap.toggle() } label: {
                    Image(systemName: "arrow.right.to.line").foregroundStyle(wrap ? VeilTheme.accent : VeilTheme.secondaryText)
                }
                .help(Text("code.wrap", bundle: .module))
                Button(action: copy) {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                }
                .help(Text(copied ? "code.copied" : "code.copy", bundle: .module))
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)

            let key = HighlightKey(language: language, code: code)
            let rendered = if let highlighted, highlighted.key == key {
                highlighted.text
            } else {
                AttributedString(code)
            }
            Group {
                if wrap {
                    Text(rendered)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(rendered).fixedSize()
                    }
                }
            }
            .font(.system(size: 12.5, design: .monospaced))
            .lineSpacing(2)
            .foregroundStyle(VeilTheme.primaryText)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: HighlightKey(language: language, code: code)) {
            let key = HighlightKey(language: language, code: code)
            if let cached = MarkdownRenderingCache.shared.highlight(code, language: language) {
                highlighted = Highlighted(key: key, text: cached)
                return
            }
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                CodeHighlighter.highlight(code, language: language)
            }.value
            guard !Task.isCancelled else { return }
            MarkdownRenderingCache.shared.storeHighlight(result, code: code, language: language)
            highlighted = Highlighted(key: key, text: result)
        }
    }

    private func copy() {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = code
        #endif
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

enum CodeLanguage {
    private static let names: [String: String] = [
        "bash": "Bash", "sh": "Bash", "shell": "Bash", "console": "Bash", "zsh": "Zsh", "fish": "Fish", "json": "JSON", "jsonc": "JSON",
        "js": "JavaScript", "javascript": "JavaScript", "jsx": "JSX", "ts": "TypeScript", "typescript": "TypeScript", "tsx": "TSX",
        "swift": "Swift", "py": "Python", "python": "Python", "rb": "Ruby", "ruby": "Ruby", "go": "Go", "rs": "Rust", "rust": "Rust",
        "c": "C", "h": "C", "cpp": "C++", "c++": "C++", "objc": "Objective-C", "java": "Java", "kt": "Kotlin", "kotlin": "Kotlin",
        "yaml": "YAML", "yml": "YAML", "toml": "TOML", "xml": "XML", "html": "HTML", "css": "CSS", "scss": "SCSS", "sql": "SQL",
        "diff": "Diff", "patch": "Diff", "md": "Markdown", "markdown": "Markdown", "proto": "Protobuf", "ini": "INI", "dockerfile": "Dockerfile",
        "make": "Makefile", "makefile": "Makefile", "lua": "Lua", "php": "PHP", "dart": "Dart", "text": "Text", "txt": "Text", "plaintext": "Text",
    ]

    static func displayName(_ language: String?) -> String? {
        guard let language, !language.isEmpty else { return nil }
        return names[language.lowercased()] ?? language
    }

    static func lineComment(_ language: String?) -> String? {
        switch language?.lowercased() {
        case "bash", "sh", "shell", "console", "zsh", "fish", "py", "python", "rb", "ruby", "yaml", "yml", "toml", "make", "makefile", "dockerfile", "ini":
            "#"
        case "sql", "lua":
            "--"
        case nil, "json", "text", "txt", "plaintext", "diff", "patch", "md", "markdown", "html", "xml", "css":
            nil
        default:
            "//"
        }
    }
}

/// Light, language-agnostic coloring: strings, comments and numbers, plus
/// added and removed lines in diffs. Built in one pass; large blocks stay plain.
enum CodeHighlighter {
    static func highlight(_ code: String, language: String?) -> AttributedString {
        guard code.utf8.count <= 40_000 else { return AttributedString(code) }
        var output = AttributedString()
        let lower = language?.lowercased()
        if lower == "diff" || lower == "patch" {
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                var segment = AttributedString(String(line) + (index < lines.count - 1 ? "\n" : ""))
                if line.hasPrefix("+"), !line.hasPrefix("+++") {
                    segment.foregroundColor = VeilTheme.added
                } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                    segment.foregroundColor = VeilTheme.removed
                } else if line.hasPrefix("@@") {
                    segment.foregroundColor = VeilTheme.secondaryText
                }
                output.append(segment)
            }
            return output
        }

        let comment = CodeLanguage.lineComment(language).map(Array.init)
        let characters = Array(code)
        var plain = ""
        func flushPlain() {
            guard !plain.isEmpty else { return }
            output.append(AttributedString(plain))
            plain = ""
        }
        func emit(_ range: Range<Int>, _ color: Color) {
            flushPlain()
            var segment = AttributedString(String(characters[range]))
            segment.foregroundColor = color
            output.append(segment)
        }

        var index = 0
        var lineStart = true
        while index < characters.count {
            let character = characters[index]
            if let comment, characters[index...].starts(with: comment), lineStart || characters[index - 1].isWhitespace {
                let end = characters[index...].firstIndex(of: "\n") ?? characters.count
                emit(index..<end, VeilTheme.secondaryText)
                index = end
                continue
            }
            if character == "\"" || character == "'" || character == "`" {
                var end = index + 1
                while end < characters.count, characters[end] != character, characters[end] != "\n" {
                    if characters[end] == "\\", end + 1 < characters.count, characters[end + 1] != "\n" {
                        end += 2
                    } else {
                        end += 1
                    }
                }
                if end < characters.count, characters[end] == character {
                    end += 1
                }
                emit(index..<end, VeilTheme.added)
                index = end
                lineStart = false
                continue
            }
            if character.isNumber, index == 0 || !(characters[index - 1].isLetter || characters[index - 1] == "_") {
                var end = index
                while end < characters.count, characters[end].isNumber || characters[end] == "." || characters[end] == "_" { end += 1 }
                if end == characters.count || !characters[end].isLetter {
                    emit(index..<end, VeilTheme.warning)
                } else {
                    plain.append(contentsOf: characters[index..<end])
                }
                index = end
                lineStart = false
                continue
            }
            if character == "\n" {
                lineStart = true
            } else if !character.isWhitespace {
                lineStart = false
            }
            plain.append(character)
            index += 1
        }
        flushPlain()
        return output
    }
}

struct TableBlockView: View {
    @Environment(\.veilOpenFileLink) private var openFileLink
    @Environment(\.veilOpenWebURL) private var openWebURL
    let header: [String]
    let rows: [[String]]
    let fontSize: CGFloat
    let muted: Bool

    var body: some View {
        let enableFileLinks = openFileLink != nil
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                        Text(InlineText.attributed(cell, size: fontSize - 1, enableFileLinks: enableFileLinks))
                            .font(.system(size: fontSize - 1, weight: .semibold))
                    }
                }
                Rectangle().fill(VeilTheme.separator).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(InlineText.attributed(cell, size: fontSize - 1, enableFileLinks: enableFileLinks))
                                .font(.system(size: fontSize - 1))
                        }
                    }
                }
            }
            .foregroundStyle(muted ? VeilTheme.secondaryText : VeilTheme.primaryText)
            .tint(VeilTheme.link)
            .interceptMarkdownFileLinks(openFileLink, webURL: openWebURL)
            .textSelection(.enabled)
            .padding(12)
        }
        .background(VeilTheme.codeBackground.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
