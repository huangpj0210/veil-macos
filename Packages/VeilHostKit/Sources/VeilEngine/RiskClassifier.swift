import Foundation

/// Heuristic risk grading for approvals (requirements §5.2). It only ever
/// raises the authentication bar for remote approval; it never approves
/// anything by itself. Anything it cannot parse or place is high risk.
public enum RiskClassifier {
    private static let readOnlyTools: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "pwd", "echo", "rg", "grep", "fd", "find", "tree", "stat", "file",
        "which", "less", "diff", "sort", "uniq", "cut", "du", "df", "date", "true", "printf", "basename", "dirname",
        "realpath", "nl", "tr", "column", "jq", "test", "[",
    ]
    private static let readOnlyGit: Set<String> = ["status", "diff", "log", "show", "rev-parse", "ls-files", "blame"]
    private static let stateChangingTools: Set<String> = [
        "npm", "pnpm", "yarn", "bun", "npx", "node", "deno", "pip", "pip3", "python", "python3", "uv", "poetry",
        "cargo", "rustc", "go", "swift", "xcodebuild", "make", "cmake", "ninja", "gradle", "mvn", "bundle", "ruby",
        "mkdir", "touch", "cp", "mv", "sed", "awk", "tsc", "jest", "vitest", "pytest", "eslint", "prettier", "gh",
    ]
    private static let dangerousTools: Set<String> = ["sudo", "su", "doas", "dd", "mkfs", "diskutil", "launchctl", "csrutil", "chown", "shutdown", "reboot", "security", "printenv"]

    public static func classify(kind: RequestKind, command: String?, paths: [String], workspace: String?) -> Risk {
        switch kind {
        case .commandApproval:
            return classify(command: command, workspace: workspace)
        case .fileChangeApproval:
            guard let workspace, !paths.isEmpty else { return .high }
            return paths.allSatisfy { isInside(resolve($0, in: workspace), workspace) } ? .low : .high
        case .permissionApproval:
            return .high
        case .browserSite, .browserPermission, .surfaceAccess:
            return .medium
        case .mcpElicitation, .question, .switchSuggestion, .gate, .browserHandoff:
            return .medium
        }
    }

    static func classify(command: String?, workspace: String?) -> Risk {
        guard let command = command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty,
              let segments = ShellLexer.segments(command), !segments.isEmpty
        else { return .high }
        var risk = Risk.low
        for segment in segments {
            for target in segment.redirections where target != "/dev/null" {
                risk = max(risk, isOutside(target, workspace) || touchesSecrets(target) ? .high : .medium)
            }
            risk = max(risk, classify(words: segment.words, workspace: workspace))
            if risk == .high { return .high }
        }
        return risk
    }

    static func classify(words: [String], workspace: String?) -> Risk {
        var remaining = words
        while let head = remaining.first, ["(", ")", "{", "}"].contains(head) || (!head.hasPrefix("-") && head.contains("=")) {
            remaining.removeFirst()
        }
        guard let first = remaining.first else { return .low }
        let tool = lastComponent(first)
        let arguments = Array(remaining.dropFirst())
        // `zsh -lc '…'` / `bash -ec '…'` → classify the inner command line.
        if ["sh", "bash", "zsh"].contains(tool) {
            var idx = 0
            while idx < arguments.count {
                let flag = arguments[idx]
                if flag == "-c" || (flag.hasPrefix("-") && !flag.hasPrefix("--") && flag.dropFirst().contains("c")) {
                    if idx + 1 < arguments.count {
                        return classify(command: arguments[idx + 1], workspace: workspace)
                    }
                    return .high
                }
                if flag.hasPrefix("-") {
                    idx += 1
                    continue
                }
                break
            }
        }
        if tool == "env" || tool == "command" {
            let inner = Array(arguments.drop { $0.contains("=") || $0.hasPrefix("-") })
            return inner.isEmpty ? .high : classify(words: inner, workspace: workspace)
        }

        if dangerousTools.contains(tool) || ["rm", "rmdir", "chmod", "curl", "wget", "scp", "ssh", "rsync", "eval", "exec", "xargs"].contains(tool) {
            return .high
        }
        if arguments.contains(where: touchesSecrets) { return .high }
        if arguments.contains(where: { $0 == "-delete" || $0 == "-exec" || $0 == "-execdir" || $0 == "-ok" || $0 == "-okdir" }) { return .high }
        // `fd` runs a command per match with `-x`/`--exec` and per batch with `-X`/`--exec-batch`;
        // `rg` pipes every match through the `--pre` binary. Both turn a read-only search
        // into execution of whatever the arguments name.
        if tool == "fd", arguments.contains(where: { $0 == "-x" || $0 == "-X" || $0 == "--exec" || $0 == "--exec-batch" || $0.hasPrefix("--exec=") || $0.hasPrefix("--exec-batch=") }) { return .high }
        if tool == "rg", arguments.contains(where: { $0 == "--pre" || $0.hasPrefix("--pre=") }) { return .high }
        let outside = arguments.contains { isOutside($0, workspace) }

        if tool == "git" {
            let (sub, subArgs, injectsConfig) = gitSubcommand(arguments) ?? ("", [], false)
            if injectsConfig { return .high }
            if sub == "push", subArgs.contains(where: { arg in
                arg == "-f" || arg.hasPrefix("--force") || arg.hasPrefix("+")
                    || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.dropFirst().contains("f"))
            }) { return .high }
            if ["reset", "clean", "filter-branch", "filter-repo", "gc", "prune", "update-ref"].contains(sub) { return .high }
            if isReadOnlyGit(sub: sub, arguments: subArgs) { return outside ? .medium : .low }
            return outside ? .high : .medium
        }
        if Self.hasInlineScriptExecution(tool: tool, arguments: arguments) { return .high }
        // `sed` writes with -i/--in-place or a `w` command in its expression.
        if tool == "sed" {
            let writes = arguments.contains(where: { $0.hasPrefix("-i") || $0.hasPrefix("--in-place") })
                || Self.sedContainsWriteCommand(arguments)
            if !writes { return outside ? .medium : .low }
            return outside ? .high : .medium
        }
        if readOnlyTools.contains(tool) { return outside ? .medium : .low }
        if stateChangingTools.contains(tool) { return outside ? .high : .medium }
        return .high
    }

    private static func hasInlineScriptExecution(tool: String, arguments: [String]) -> Bool {
        switch tool {
        case "python", "python3", "ruby":
            return arguments.contains { $0 == "-c" || $0 == "-e" || $0.hasPrefix("-c") || $0.hasPrefix("-e") }
        case "node", "deno", "bun":
            return arguments.contains { $0 == "-e" || $0 == "-p" || $0 == "--eval" || $0.hasPrefix("--eval=") }
        case "swift":
            return arguments.contains { $0 == "-e" }
        case "awk":
            return true
        default:
            return false
        }
    }

    private static func sedContainsWriteCommand(_ arguments: [String]) -> Bool {
        var sawScript = false
        var expectScript = false
        for arg in arguments {
            if expectScript {
                expectScript = false
                sawScript = true
                if arg.range(of: #"(?:^|[;\n])\s*(?:[0-9,$/.+-]+\s*)?[ws]\b|\bw\s+\S+"#, options: .regularExpression) != nil,
                   arg.range(of: #"(?:^|[;\n])\s*(?:[0-9,$/.+-]+\s*)?w\s+\S+"#, options: .regularExpression) != nil {
                    return true
                }
                continue
            }
            if arg == "-e" {
                expectScript = true
                continue
            }
            if arg == "-f" || arg.hasPrefix("--file") {
                return true
            }
            if arg.hasPrefix("-") { continue }
            if !sawScript {
                sawScript = true
                if arg.range(of: #"(?:^|[;\n])\s*(?:[0-9,$/.+-]+\s*)?w\s+\S+"#, options: .regularExpression) != nil {
                    return true
                }
            }
        }
        return false
    }

    private static let secretMarkers = [".env", ".ssh", "id_rsa", "id_ed25519", ".aws", ".gnupg", ".netrc", ".npmrc", "keychain", "credentials", ".pem", ".p8", ".p12"]

    private static func touchesSecrets(_ word: String) -> Bool {
        let lower = word.lowercased()
        return secretMarkers.contains { lower.contains($0) }
    }

    private static func isOutside(_ word: String, _ workspace: String?) -> Bool {
        let raw = unquote(word)
        if checkPathOutside(raw, workspace) { return true }
        // Handle flag-attached paths: `--output=/etc/hosts`, `-C/tmp`, `-f/etc/passwd`.
        if let eq = raw.firstIndex(of: "="), raw.hasPrefix("-") {
            let rhs = unquote(String(raw[raw.index(after: eq)...]))
            if checkPathOutside(rhs, workspace) { return true }
        }
        if raw.hasPrefix("-"), !raw.hasPrefix("--"), raw.count > 2 {
            let tail = String(raw.dropFirst(2))
            if checkPathOutside(tail, workspace) { return true }
        }
        return false
    }

    private static func checkPathOutside(_ path: String, _ workspace: String?) -> Bool {
        if path.hasPrefix("~") || path == ".." || path.hasPrefix("../") || path.contains("/../")
            || path.contains("$HOME") || path.contains("${HOME}") || path.contains("$TMPDIR") || path.contains("${TMPDIR}") {
            return true
        }
        guard path.hasPrefix("/") else { return false }
        guard let workspace else { return true }
        return !isInside(path, workspace)
    }

    private static func lastComponent(_ word: String) -> String { (word as NSString).lastPathComponent }

    private static func unquote(_ text: String) -> String {
        var value = text
        for quote in ["'", "\""] where value.hasPrefix(quote) && value.hasSuffix(quote) && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }

    private static func gitSubcommand(_ arguments: [String]) -> (String, [String], Bool)? {
        let valuedFlags: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env"]
        var index = 0
        var injectsConfig = false
        while index < arguments.count {
            let word = arguments[index]
            if word == "-c" || word.hasPrefix("-c") && word.count > 2 || word == "--config-env" || word.hasPrefix("--config-env=") {
                injectsConfig = true
            }
            if valuedFlags.contains(word) {
                index += 2
                continue
            }
            if word.hasPrefix("-") {
                index += 1
                continue
            }
            return (word, Array(arguments[(index + 1)...]), injectsConfig)
        }
        return nil
    }

    private static func isReadOnlyGit(sub: String, arguments: [String]) -> Bool {
        if readOnlyGit.contains(sub) { return true }
        if sub == "branch" {
            let mutating: Set<String> = ["-d", "-D", "-m", "-M", "-c", "-C", "-f", "--delete", "--move", "--copy", "--force",
                                         "--set-upstream-to", "--unset-upstream", "--edit-description"]
            if arguments.contains(where: { arg in mutating.contains(arg) || arg.hasPrefix("--set-upstream-to=") }) { return false }
            let listFlags: Set<String> = ["-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose", "-l", "--list",
                                          "--show-current", "--merged", "--no-merged", "--contains", "--no-contains"]
            return arguments.allSatisfy { listFlags.contains($0) || $0.hasPrefix("--contains=") || $0.hasPrefix("--merged=") }
        }
        if sub == "remote" {
            guard let action = arguments.first else { return true }
            return ["-v", "--verbose", "show", "get-url"].contains(action)
        }
        return false
    }

    /// Agents may report paths relative to the workspace. Purely lexical (no filesystem I/O).
    static func resolve(_ path: String, in root: String) -> String {
        if path.hasPrefix("/") || path.hasPrefix("~") { return path }
        let base = root.hasSuffix("/") ? String(root.dropLast()) : root
        return base + "/" + path
    }

    static func isInside(_ path: String, _ root: String) -> Bool {
        guard !path.hasPrefix("~"), !root.hasPrefix("~") else { return false }
        let normalized = normalizeLexicalPath(path)
        let base = normalizeLexicalPath(root)
        return normalized == base || normalized.hasPrefix(base == "/" ? "/" : base + "/")
    }

    private static func normalizeLexicalPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let isAbsolute = path.hasPrefix("/")
        var stack: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !stack.isEmpty && stack.last != ".." {
                    stack.removeLast()
                } else if !isAbsolute {
                    stack.append("..")
                }
            } else {
                stack.append(component)
            }
        }
        let joined = stack.joined(separator: "/")
        return isAbsolute ? "/" + joined : joined
    }
}

/// Splits a shell command line into pipeline segments, respecting quotes and
/// escapes. Returns nil for anything it cannot reason about statically:
/// command substitution, unbalanced quotes, here-documents.
enum ShellLexer {
    struct Segment: Equatable {
        var words: [String] = []
        /// Targets of `>`, `>>`, `<` (fd duplications like `2>&1` are dropped).
        var redirections: [String] = []
    }

    static func segments(_ line: String) -> [Segment]? {
        // Private-use sentinels mark unquoted braces inside words so brace
        // expansion can tell them apart from quoted/literal braces.
        guard !line.contains("\u{E000}"), !line.contains("\u{E001}") else { return nil }
        var segments: [Segment] = []
        var current = Segment()
        var word = ""
        var inWord = false
        var pendingRedirect = false
        var expansionFailed = false
        var expansionBudget = 64
        var quote: Character?
        var ansiCQuote = false
        var characters = Array(line)[...]

        func finishWord() {
            guard inWord else { return }
            guard let expanded = expandBraces(word, budget: &expansionBudget) else {
                expansionFailed = true
                word = ""
                inWord = false
                return
            }
            if pendingRedirect {
                for piece in expanded where !piece.hasPrefix("&") { current.redirections.append(piece) }
                pendingRedirect = false
            } else {
                current.words.append(contentsOf: expanded)
            }
            word = ""
            inWord = false
        }
        func finishSegment() {
            finishWord()
            if !current.words.isEmpty || !current.redirections.isEmpty { segments.append(current) }
            current = Segment()
        }

        while let character = characters.popFirst() {
            if ansiCQuote {
                if character == "'" {
                    ansiCQuote = false
                } else if character == "\\" {
                    guard let decoded = decodeANSICEscape(&characters) else { return nil }
                    word.append(decoded)
                } else {
                    word.append(character)
                }
                continue
            }
            if let open = quote {
                if character == open {
                    quote = nil
                } else if open == "\"", character == "\\", let next = characters.popFirst() {
                    if next != "\n" { word.append(next) }
                } else if open == "\"", character == "`" || (character == "$" && characters.first == "(") {
                    return nil
                } else {
                    word.append(character)
                }
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
                inWord = true
            case "\\":
                guard let next = characters.popFirst() else { return nil }
                // Backslash-newline is a line continuation: both characters vanish
                // before the shell tokenizes, so `r\\<newline>m` is the word `rm`.
                if next != "\n" { word.append(next) }
                inWord = true
            case "`":
                return nil
            case "$" where characters.first == "(":
                return nil
            case "$" where characters.first == "'":
                // ANSI-C quoting: `$'\\x2f'` is the character `/`; decode escapes so
                // downstream matching sees what the shell would execute.
                characters.removeFirst()
                ansiCQuote = true
                inWord = true
            case "$" where characters.first == "\"":
                // Locale quoting `$"..."` behaves as double quoting in the C locale;
                // translations cannot invent attacker-controlled content.
                inWord = true
            case " ", "\t":
                finishWord()
            case "\n", ";":
                finishSegment()
            case "(", ")":
                finishWord()
                current.words.append(String(character))
            case "{", "}":
                word.append(character == "{" ? "\u{E000}" : "\u{E001}")
                inWord = true
            case "&", "|":
                if characters.first == character {
                    characters.removeFirst()
                    finishSegment()
                    continue
                }
                if character == "&", pendingRedirect && !inWord {
                    word.append(character)
                    inWord = true
                    continue
                }
                finishSegment()
            case ">", "<":
                if characters.first == "(" { return nil }
                if character == "<", characters.first == "<" { return nil }
                if inWord, word.allSatisfy(\.isNumber) { word = ""; inWord = false } else { finishWord() }
                if characters.first == ">" { characters.removeFirst() }
                pendingRedirect = true
            default:
                word.append(character)
                inWord = true
            }
        }
        guard quote == nil, !ansiCQuote else { return nil }
        finishSegment()
        guard !expansionFailed, !pendingRedirect else { return nil }
        return segments
    }

    /// Expands unquoted brace groups (marked with private-use sentinels) the way
    /// zsh/bash would: comma lists and numeric/letter ranges, cartesian-producted.
    /// Expansion deliberately over-approximates (quoted commas count as separators),
    /// so the output is a superset of what the shell can produce — safe for scanning.
    /// Returns nil when the expansion exceeds the budget.
    private static func expandBraces(_ word: String, budget: inout Int) -> [String]? {
        guard word.contains("\u{E000}") else { return [word] }
        // Literal and unmatched groups also recurse, without consuming output budget.
        guard word.utf8.count <= 16_384, word.lazy.filter({ $0 == "\u{E000}" }).prefix(65).count <= 64 else { return nil }
        guard let expanded = expandBraceWord(word, budget: &budget) else { return nil }
        return expanded.map { piece in
            piece.replacingOccurrences(of: "\u{E000}", with: "{").replacingOccurrences(of: "\u{E001}", with: "}")
        }
    }

    private static func expandBraceWord(_ word: String, budget: inout Int) -> [String]? {
        let characters = Array(word)
        guard let openIndex = characters.firstIndex(of: "\u{E000}") else { return [word] }
        var depth = 0
        var closeIndex: Int?
        var index = openIndex
        while index < characters.count {
            if characters[index] == "\u{E000}" { depth += 1 }
            if characters[index] == "\u{E001}" {
                depth -= 1
                if depth == 0 { closeIndex = index; break }
            }
            index += 1
        }
        guard let close = closeIndex else {
            // Unmatched open brace: literal per shell rules; keep scanning the rest.
            let head = String(characters[0 ..< openIndex]) + "{"
            guard let rest = expandBraceWord(String(characters[(openIndex + 1)...]), budget: &budget) else { return nil }
            return rest.map { head + $0 }
        }
        let inner = Array(characters[(openIndex + 1) ..< close])
        let alternatives = braceAlternatives(inner)
        let prefix = String(characters[0 ..< openIndex])
        let suffix = String(characters[(close + 1)...])
        guard let suffixExpanded = expandBraceWord(suffix, budget: &budget) else { return nil }
        guard let alternatives else {
            // No comma or range: the group is literal; continue after it.
            let literal = prefix + "{" + String(inner).replacingOccurrences(of: "\u{E000}", with: "{").replacingOccurrences(of: "\u{E001}", with: "}") + "}"
            return suffixExpanded.map { literal + $0 }
        }
        // An empty range signals an invalid or unrepresentable expansion.
        guard !alternatives.isEmpty, alternatives.count <= budget else { return nil }
        var output: [String] = []
        for alternative in alternatives {
            guard let alternativeExpanded = expandBraceWord(alternative, budget: &budget) else { return nil }
            for piece in alternativeExpanded {
                for tail in suffixExpanded {
                    budget -= 1
                    guard budget >= 0 else { return nil }
                    output.append(prefix + piece + tail)
                }
            }
        }
        return output
    }

    /// Splits brace-group content into alternatives at depth-zero commas, or expands
    /// a numeric/letter range. Returns nil when the content is neither (literal group).
    private static func braceAlternatives(_ inner: [Character]) -> [String]? {
        var depth = 0
        var parts: [String] = []
        var currentPart = ""
        var hasComma = false
        for character in inner {
            if character == "\u{E000}" { depth += 1; currentPart.append(character); continue }
            if character == "\u{E001}" { depth -= 1; currentPart.append(character); continue }
            if character == ",", depth == 0 {
                parts.append(currentPart)
                currentPart = ""
                hasComma = true
                continue
            }
            currentPart.append(character)
        }
        if hasComma {
            parts.append(currentPart)
            return parts
        }
        let content = String(inner)
        if let range = braceRange(content) { return range }
        return nil
    }

    private static func braceRange(_ content: String) -> [String]? {
        let pattern = #"^(-?\d+)\.\.(-?\d+)(?:\.\.(-?\d+))?$|^([a-zA-Z])\.\.([a-zA-Z])(?:\.\.(-?\d+))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)) else { return nil }
        func group(_ index: Int) -> String? {
            let range = match.range(at: index)
            guard range.location != NSNotFound, let swiftRange = Range(range, in: content) else { return nil }
            return String(content[swiftRange])
        }
        let numeric = group(1) != nil
        let start: Int, end: Int
        var width = 0
        if let a = group(1), let b = group(2) {
            guard let from = Int(a), let to = Int(b) else { return [] }
            start = from
            end = to
            if [a, b].contains(where: { $0.hasPrefix("-0") || ($0.hasPrefix("0") && $0.count > 1) }) {
                width = max(a.count, b.count)
            }
        } else {
            guard let a = group(4)?.first?.asciiValue, let b = group(5)?.first?.asciiValue else { return [] }
            start = Int(a)
            end = Int(b)
        }
        guard let step = Int(group(numeric ? 3 : 6) ?? "1"), step != 0, step != .min else { return [] }
        let (distance, overflow) = end.subtractingReportingOverflow(start)
        guard !overflow, distance.magnitude < 1024 else { return [] }
        let stride = abs(step)
        let count = abs(distance) / stride + 1
        guard count <= 64 else { return [] }
        // Every value lies between the endpoints. Never step past the last value.
        return (0..<count).map { index in
            let value = start + index * (distance >= 0 ? stride : -stride)
            if !numeric { return String(Unicode.Scalar(UInt8(value))) }
            let sign = value < 0 ? "-" : ""
            let digits = String(value.magnitude)
            return sign + String(repeating: "0", count: max(0, width - sign.count - digits.count)) + digits
        }
    }

    /// Decodes one escape sequence after a backslash inside `$'...'`.
    /// Only hex/octal/unicode escapes can produce attacker-chosen printable bytes;
    /// unknown escapes decode to the character itself, which is never worse.
    private static func decodeANSICEscape(_ characters: inout ArraySlice<Character>) -> Character? {
        guard let escaped = characters.popFirst() else { return nil }
        switch escaped {
        case "a": return "\u{7}"
        case "b": return "\u{8}"
        case "e", "E": return "\u{1b}"
        case "f": return "\u{c}"
        case "n": return "\n"
        case "r": return "\r"
        case "t": return "\t"
        case "v": return "\u{b}"
        case "\\", "'", "\"", "?": return escaped
        case "x":
            var hex = ""
            while hex.count < 2, let digit = characters.first, digit.isHexDigit {
                hex.append(characters.popFirst()!)
            }
            guard !hex.isEmpty, let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else { return nil }
            return Character(scalar)
        case "u", "U":
            var hex = ""
            if characters.first == "{" {
                characters.removeFirst()
                while let digit = characters.first, digit != "}" {
                    hex.append(characters.popFirst()!)
                    guard hex.count <= 8 else { return nil }
                }
                guard characters.popFirst() == "}" else { return nil }
            } else {
                let limit = escaped == "u" ? 4 : 8
                while hex.count < limit, let digit = characters.first, digit.isHexDigit {
                    hex.append(characters.popFirst()!)
                }
            }
            guard !hex.isEmpty, let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else { return nil }
            return Character(scalar)
        case "c":
            guard let control = characters.popFirst(), let ascii = control.asciiValue else { return nil }
            let value: UInt32 = control == "?" ? 0x7f : UInt32(ascii & 0x1f)
            guard let scalar = Unicode.Scalar(value) else { return nil }
            return Character(scalar)
        case "0"..."7":
            var octal = String(escaped)
            while octal.count < 3, let digit = characters.first, digit >= "0", digit <= "7" {
                octal.append(characters.popFirst()!)
            }
            guard let value = UInt32(octal, radix: 8), let scalar = Unicode.Scalar(value) else { return nil }
            return Character(scalar)
        default:
            return escaped
        }
    }
}

/// Filesystem- and branch-safe short names (§9.2).
public enum Slug {
    public static func make(_ text: String?, maxLength: Int = 24, fallback: String = "thread") -> String {
        guard let text else { return fallback }
        var output = ""
        var lastWasDash = false
        for scalar in text.lowercased().unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                output.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !output.isEmpty {
                output.append("-")
                lastWasDash = true
            }
            if output.count >= maxLength { break }
        }
        while output.hasSuffix("-") { output.removeLast() }
        return output.isEmpty ? fallback : output
    }
}
