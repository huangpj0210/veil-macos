import SwiftUI
import AppKit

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

    /// Trojan-Source defense for rendering only: bidi/zero-width characters are
    /// shown as visible tags so the code on screen matches what a compiler sees.
    /// Copy still uses the untouched original.
    private var displayCode: String { HiddenControlVisuals.visualize(code) }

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

            let key = HighlightKey(language: language, code: displayCode)
            let rendered = if let highlighted, highlighted.key == key {
                highlighted.text
            } else {
                AttributedString(displayCode)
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
        .task(id: HighlightKey(language: language, code: displayCode)) {
            let key = HighlightKey(language: language, code: displayCode)
            if let cached = MarkdownRenderingCache.shared.highlight(displayCode, language: language) {
                highlighted = Highlighted(key: key, text: cached)
                return
            }
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let display = displayCode
            let result = await Task.detached(priority: .userInitiated) {
                CodeHighlighter.highlight(display, language: language)
            }.value
            guard !Task.isCancelled else { return }
            MarkdownRenderingCache.shared.storeHighlight(result, code: display, language: language)
            highlighted = Highlighted(key: key, text: result)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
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

