import Foundation

/// A line-anchored review comment drafted in the Diff view (WS-04) and attached
/// to the next outgoing user message.
public struct ReviewComment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var path: String
    public var lineNumber: UInt32
    /// `"old"` or `"new"`.
    public var side: String
    public var snippet: String
    public var body: String

    public init(id: UUID = UUID(), path: String, lineNumber: UInt32, side: String, snippet: String, body: String) {
        self.id = id
        self.path = path
        self.lineNumber = lineNumber
        self.side = side
        self.snippet = snippet
        self.body = body
    }

    public var chipLabel: String {
        let name = (path as NSString).lastPathComponent
        return lineNumber > 0 ? "\(name):\(lineNumber)" : name
    }
}

/// NSTextView passes UTF-16 offsets. Treat CRLF as one line and preserve
/// composed characters when a multi-line selection is clipped for the chip.
public struct FileCommentSelection: Sendable, Equatable {
    public let number: UInt32
    public let snippet: String

    public init?(text: String, range: NSRange) {
        let string = text as NSString
        guard range.location >= 0, range.length >= 0, range.location < string.length,
              range.length <= string.length - range.location else { return nil }
        let span = string.lineRange(for: range)
        var line = 1
        var index = 0
        while index < span.location {
            var end = index
            string.getLineStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: index, length: 0))
            guard end > index else { return nil }
            index = end
            line += 1
        }
        self.number = UInt32(clamping: line)
        self.snippet = String(string.substring(with: span).prefix(200)).trimmingCharacters(in: .newlines)
    }
}

public enum ReviewCommentsFormatter {
    private static let closingDelimiter = try! NSRegularExpression(pattern: "<(/?veil_review_comments)", options: .caseInsensitive)

    public static func format(_ comments: [ReviewComment]) -> String {
        let nonEmpty = comments.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return "" }
        var lines: [String] = ["<veil_review_comments>"]
        for comment in nonEmpty {
            let loc = comment.lineNumber > 0 ? "\(comment.path):\(comment.lineNumber) (\(comment.side))" : comment.path
            lines.append("- \(neutralize(loc))")
            let clippedSnippet = String(comment.snippet.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            if !clippedSnippet.isEmpty {
                lines.append("  Code: `\(neutralize(clippedSnippet))`")
            }
            lines.append("  Comment: \(neutralize(comment.body.trimmingCharacters(in: .whitespacesAndNewlines)))")
        }
        lines.append("</veil_review_comments>")
        return lines.joined(separator: "\n")
    }

    private static func neutralize(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return closingDelimiter.stringByReplacingMatches(in: text, range: range, withTemplate: "&lt;$1")
    }
}

public enum BrowserContextFormatter {
    private static let closingDelimiter = try! NSRegularExpression(pattern: "<(/?veil_browser_context)", options: .caseInsensitive)

    public static func format(pages: [DraftBrowserPageRef], annotations: [DraftBrowserAnnotation]) -> String {
        guard !pages.isEmpty || !annotations.isEmpty else { return "" }
        var lines: [String] = ["<veil_browser_context>"]
        for page in pages {
            lines.append("- Page \(neutralize(page.label)): title=\"\(neutralize(page.title))\" url=\"\(neutralize(page.url))\"")
        }
        for annotation in annotations {
            let head = annotation.label.isEmpty ? annotation.surfaceID : annotation.label
            lines.append("- Element on \(neutralize(head)) (\(neutralize(annotation.url))):")
            if !annotation.sourceLocation.isEmpty {
                lines.append("  Source: `\(neutralize(annotation.sourceLocation))`")
            }
            if !annotation.selector.isEmpty { lines.append("  Selector: `\(neutralize(annotation.selector))`") }
            if !annotation.summary.isEmpty { lines.append("  Element: \(neutralize(String(annotation.summary.prefix(200))))") }
            let note = annotation.note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { lines.append("  Note: \(neutralize(note))") }
        }
        lines.append("</veil_browser_context>")
        return lines.joined(separator: "\n")
    }

    private static func neutralize(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return closingDelimiter.stringByReplacingMatches(in: text, range: range, withTemplate: "&lt;$1")
    }
}
