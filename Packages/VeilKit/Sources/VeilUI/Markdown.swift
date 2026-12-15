import SwiftUI
import AppKit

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
