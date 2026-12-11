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
        var segments: [Segment] = []
        var current = Segment()
        var word = ""
        var inWord = false
        var pendingRedirect = false
        var quote: Character?
        var characters = Array(line)[...]

        func finishWord() {
            guard inWord else { return }
            if pendingRedirect {
                if !word.hasPrefix("&") { current.redirections.append(word) }
                pendingRedirect = false
            } else {
                current.words.append(word)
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
            if let open = quote {
                if character == open {
                    quote = nil
                } else if open == "\"", character == "\\", let next = characters.popFirst() {
                    word.append(next)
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
                word.append(next)
                inWord = true
            case "`":
                return nil
            case "$" where characters.first == "(":
                return nil
            case " ", "\t":
                finishWord()
            case "\n", ";":
                finishSegment()
            case "(", ")", "{", "}":
                finishWord()
                current.words.append(String(character))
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
        guard quote == nil, !pendingRedirect || inWord else { return nil }
        finishSegment()
        return segments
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
