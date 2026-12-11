import Foundation

/// Pure lexical normalization of paths reported by agents or workspace tools
/// into workspace-relative paths without touching the filesystem.
public enum WorkspacePathNormalizer {
    public static func relativePath(_ rawPath: String, workspace: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let unescaped: String
        if trimmed.hasPrefix("file://") {
            if let url = URL(string: trimmed), url.isFileURL {
                unescaped = url.path
            } else {
                let raw = String(trimmed.dropFirst("file://".count))
                unescaped = raw.removingPercentEncoding ?? raw
            }
        } else {
            unescaped = trimmed
        }

        guard let target = normalizeLexical(unescaped) else { return nil }
        let rel: String
        if target.isAbsolute {
            guard let ws = normalizeLexical(workspace), ws.isAbsolute else { return nil }
            let wsRoot = "/" + ws.components.joined(separator: "/")
            let alias = wsRoot.hasPrefix("/private/")
                ? String(wsRoot.dropFirst("/private".count))
                : "/private" + wsRoot
            let normalized = "/" + target.components.joined(separator: "/")
            var matched: String?
            for root in [wsRoot, alias] {
                let prefix = root == "/" ? "/" : root + "/"
                if normalized.hasPrefix(prefix) {
                    matched = String(normalized.dropFirst(prefix.count))
                    break
                }
            }
            guard let matched else { return nil }
            rel = matched
        } else {
            rel = target.components.joined(separator: "/")
        }

        guard !rel.isEmpty, rel != ".git", !rel.hasPrefix(".git/") else { return nil }
        return rel
    }

    private static func normalizeLexical(_ path: String) -> (isAbsolute: Bool, components: [String])? {
        let isAbsolute = path.hasPrefix("/")
        var components: [String] = []
        for piece in path.split(separator: "/", omittingEmptySubsequences: true) {
            if piece == "." { continue }
            if piece == ".." {
                if !components.isEmpty {
                    components.removeLast()
                } else if !isAbsolute {
                    return nil
                }
            } else {
                components.append(String(piece))
            }
        }
        return (isAbsolute, components)
    }
}

/// Conservative classifier used on shared checkouts to avoid attributing external
/// disk changes during phases where the agent only ran read-only commands/tools.
public enum CommandMutationClassifier {
    private static let alwaysReadOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "rg", "ag", "ack", "fd",
        "stat", "file", "which", "where", "type", "pwd", "echo", "printf", "date", "uname",
        "ps", "pgrep", "lsof", "du", "df", "tr", "cut", "sort", "uniq", "diff", "cmp",
        "md5", "shasum", "sha256sum", "nm", "otool", "strings", "sleep", "true", "false",
        "test", "[", "cd", "dirname", "basename", "realpath", "readlink", "tree", "bat", "jq", "yq",
    ]

    private static let readOnlyGitSubcommands: Set<String> = [
        "status", "diff", "log", "show", "ls-files", "ls-tree", "rev-parse", "describe",
        "blame", "shortlog", "for-each-ref", "cat-file", "check-ignore", "grep",
    ]

    private static let readOnlyToolNames: Set<String> = [
        "read", "read file", "read_file", "readfile", "open_file", "file_read", "view_file", "view_file_outline", "view_code_item",
        "grep", "grep_search", "ripgrep", "rg", "glob", "find_by_name", "find_files", "list_dir", "list_directory", "list_files",
        "ls", "search", "search_code", "code_search", "search_files", "file_search",
        "web_search", "websearch", "web_fetch", "webfetch", "fetch_url", "fetch url", "fetch", "tool load", "tool_load",
        "todo_read", "todoread", "task_list", "listing background tasks", "get_diagnostics", "read_url_content",
    ]

    public static func mayMutateWorkspace(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let subcommands = splitSubcommands(trimmed) else { return true }
        for subcommand in subcommands {
            if subcommandMayMutate(subcommand) { return true }
        }
        return false
    }

    private static func canonicalVeilToolName(server: String?, tool: String) -> String? {
        var candidate = tool
        if candidate.hasSuffix("?") {
            candidate = String(candidate.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        for wrapper in ["mcp tool:", "mcp tool "] where candidate.hasPrefix(wrapper) {
            candidate = String(candidate.dropFirst(wrapper.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        if (server == nil || server?.isEmpty == true || server == "veil"), candidate.hasPrefix("veil_") {
            return candidate
        }
        for prefix in ["@veil/", "mcp__veil__", "mcp_veil_", "veil.", "veil:", "veil/", "veil__"]
        where candidate.hasPrefix(prefix) {
            let name = String(candidate.dropFirst(prefix.count))
            if name.hasPrefix("veil_") { return name }
        }
        return nil
    }

    public static func toolMayMutateWorkspace(server: String?, tool: String) -> Bool {
        let lowerTool = tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerServer = server?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let canonicalVeil = canonicalVeilToolName(server: lowerServer, tool: lowerTool) {
            return canonicalVeil == "veil_secret_exec"
        }
        if readOnlyToolNames.contains(lowerTool) {
            return false
        }
        for prefix in ["file ", "reading ", "searching ", "loading "] where lowerTool.hasPrefix(prefix) {
            return false
        }
        return true
    }

    private static func splitSubcommands(_ command: String) -> [String]? {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if quote == "'" {
                if ch == "'" { quote = nil }
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\\" {
                escaped = true
                current.append(ch)
                i += 1
                continue
            }
            if quote == "\"" {
                if ch == "\"" {
                    quote = nil
                } else if ch == "`" || (ch == "$" && i + 1 < chars.count && chars[i + 1] == "(") {
                    return nil
                }
                current.append(ch)
                i += 1
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                current.append(ch)
                i += 1
                continue
            }
            if ch == "`" || (ch == "$" && i + 1 < chars.count && chars[i + 1] == "(") {
                return nil
            }
            if ch == ";" || ch == "\n" {
                parts.append(current)
                current = ""
                i += 1
                continue
            }
            if ch == "|" || ch == "&" {
                if i + 1 < chars.count && chars[i + 1] == ch {
                    parts.append(current)
                    current = ""
                    i += 2
                    continue
                }
                if ch == "|" {
                    parts.append(current)
                    current = ""
                    i += 1
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        if quote != nil || escaped { return nil }
        parts.append(current)
        return parts
    }

    private static func subcommandMayMutate(_ subcommand: String) -> Bool {
        let trimmed = subcommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let rawTokens = tokenize(trimmed) else { return true }
        var tokens: [String] = []
        var i = 0
        while i < rawTokens.count {
            let token = rawTokens[i]
            if token.hasUnquotedGT,
               let redirectTarget = unquotedRedirectionTarget(
                   token: token.text,
                   next: i + 1 < rawTokens.count ? rawTokens[i + 1].text : nil,
                   consumedNext: &i
               ) {
                if !isSafeRedirectionTarget(redirectTarget) {
                    return true
                }
                i += 1
                continue
            }
            tokens.append(token.text)
            i += 1
        }

        // Strip leading VAR=val assignments and transparent wrappers.
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            if isEnvAssignment(tok) {
                idx += 1
                continue
            }
            let base = ((tok as NSString).lastPathComponent).lowercased()
            if ["env", "nohup", "time", "command", "builtin"].contains(base) {
                idx += 1
                while idx < tokens.count && (tokens[idx].hasPrefix("-") || isEnvAssignment(tokens[idx])) {
                    idx += 1
                }
                continue
            }
            break
        }
        guard idx < tokens.count else { return false }
        let cmdToken = tokens[idx]
        let base = ((cmdToken as NSString).lastPathComponent).lowercased()
        let args = Array(tokens.dropFirst(idx + 1))

        if alwaysReadOnlyCommands.contains(base) { return false }
        switch base {
        case "plutil":
            return !args.contains("-p")
        case "defaults":
            return args.first != "read"
        case "sqlite3":
            return !args.contains("-readonly")
        case "find":
            let mutatingFlags: Set<String> = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprintf", "-fls"]
            return args.contains { mutatingFlags.contains($0) }
        case "sed":
            for arg in args {
                if arg == "--" { break }
                if arg == "-i" || arg == "--in-place" || arg.hasPrefix("--in-place=") { return true }
                if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("i") {
                    return true
                }
            }
            return false
        case "git":
            return gitMayMutate(args)
        case "swift":
            return swiftMayMutate(args)
        case "xcodebuild":
            return false
        default:
            return true
        }
    }

    private static func gitMayMutate(_ args: [String]) -> Bool {
        var i = 0
        let takesValue: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env"]
        while i < args.count {
            let arg = args[i]
            if takesValue.contains(arg) {
                i += 2
                continue
            }
            if arg.hasPrefix("-") {
                i += 1
                continue
            }
            break
        }
        guard i < args.count else { return false }
        let sub = args[i]
        let rest = Array(args.dropFirst(i + 1))
        if readOnlyGitSubcommands.contains(sub) { return false }
        if sub == "remote" {
            return !(rest.isEmpty || rest.contains("-v") || rest.contains("--verbose") || rest.first == "get-url")
        }
        if sub == "branch" {
            let readOnlyFlags: Set<String> = ["--list", "-l", "--show-current", "-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose"]
            return !rest.allSatisfy { readOnlyFlags.contains($0) }
        }
        return true
    }

    private static func swiftMayMutate(_ args: [String]) -> Bool {
        guard let first = args.first else { return false }
        if ["build", "test", "--version", "-version", "--help"].contains(first) { return false }
        if first == "package", args.count >= 2 {
            return !["dump-package", "describe", "show-dependencies"].contains(args[1])
        }
        return true
    }

    private struct ShellToken {
        var text: String
        var hasUnquotedGT: Bool
    }

    private static func tokenize(_ text: String) -> [ShellToken]? {
        var result: [ShellToken] = []
        var current = ""
        var inToken = false
        var hasUnquotedGT = false
        var quote: Character?
        var escaped = false
        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
                inToken = true
                continue
            }
            if quote == "'" {
                if ch == "'" { quote = nil } else { current.append(ch) }
                inToken = true
                continue
            }
            if ch == "\\" {
                escaped = true
                inToken = true
                continue
            }
            if quote == "\"" {
                if ch == "\"" { quote = nil } else { current.append(ch) }
                inToken = true
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                inToken = true
                continue
            }
            if ch.isWhitespace {
                if inToken {
                    result.append(ShellToken(text: current, hasUnquotedGT: hasUnquotedGT))
                    current = ""
                    inToken = false
                    hasUnquotedGT = false
                }
                continue
            }
            if ch == ">" && !inToken {
                current.append(ch)
                inToken = true
                hasUnquotedGT = true
                continue
            }
            if ch == ">" && inToken && !current.allSatisfy(\.isNumber) && current != ">" && current != "&" {
                result.append(ShellToken(text: current, hasUnquotedGT: hasUnquotedGT))
                current = ">"
                hasUnquotedGT = true
                continue
            }
            if ch == ">" { hasUnquotedGT = true }
            current.append(ch)
            inToken = true
        }
        if quote != nil || escaped { return nil }
        if inToken { result.append(ShellToken(text: current, hasUnquotedGT: hasUnquotedGT)) }
        return result
    }

    private static func unquotedRedirectionTarget(token: String, next: String?, consumedNext: inout Int) -> String? {
        if token == "2>&1" || token == ">&2" || token == "1>&2" || token == ">&1" {
            return "/dev/null"
        }
        guard let gt = token.firstIndex(of: ">") else { return nil }
        let prefix = token[..<gt]
        guard prefix.isEmpty || prefix.allSatisfy(\.isNumber) || prefix == "&" else { return nil }
        var after = String(token[gt...])
        if after.hasPrefix(">>") {
            after = String(after.dropFirst(2))
        } else if after.hasPrefix(">&") {
            after = String(after.dropFirst(2))
            if after.allSatisfy(\.isNumber), !after.isEmpty { return "/dev/null" }
        } else {
            after = String(after.dropFirst(1))
        }
        if !after.isEmpty { return after }
        if let next {
            consumedNext += 1
            return next
        }
        return ""
    }

    private static func isSafeRedirectionTarget(_ target: String) -> Bool {
        target == "/dev/null"
            || target == "/tmp" || target.hasPrefix("/tmp/")
            || target == "/private/tmp" || target.hasPrefix("/private/tmp/")
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { return false }
        let name = token[..<eq]
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}
