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
            let normalized = "/" + target.components.joined(separator: "/")
            var matched: String?
            for root in [wsRoot, privateSystemAlias(for: wsRoot)].compactMap({ $0 }) {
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

    /// `/tmp`, `/var` and `/etc` are stable macOS symlinks into `/private`.
    /// Other `/private` paths have no unconditional root-level alias.
    private static func privateSystemAlias(for root: String) -> String? {
        for name in ["/tmp", "/var", "/etc"] {
            if root == name || root.hasPrefix(name + "/") { return "/private" + root }
            let privateName = "/private" + name
            if root == privateName || root.hasPrefix(privateName + "/") {
                return String(root.dropFirst("/private".count))
            }
        }
        return nil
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
        "ls", "cat", "head", "tail", "wc", "grep", "egrep", "fgrep",
        "stat", "file", "which", "where", "type", "pwd", "echo", "printf", "date", "uname",
        "ps", "pgrep", "lsof", "du", "df", "tr", "cut", "uniq", "diff", "cmp",
        "md5", "shasum", "sha256sum", "nm", "otool", "strings", "sleep", "true", "false",
        "test", "[", "cd", "dirname", "basename", "realpath", "readlink",
    ]

    private static let readOnlyGitSubcommands: Set<String> = [
        "status", "diff", "log", "show", "ls-files", "ls-tree", "rev-parse", "describe",
        "blame", "shortlog", "for-each-ref", "cat-file", "check-ignore", "grep",
    ]

    private static let readOnlyToolNames: Set<String> = [
        "read", "read file", "read_file", "readfile", "open_file", "file_read", "view_file", "view_file_outline", "view_code_item",
        "grep", "grep_search", "ripgrep", "rg", "glob", "find_by_name", "find_files", "list_dir", "list_directory", "list_files",
        "ls", "search", "search_code", "code_search", "search_files", "file_search",
        "web_search", "websearch", "search_web", "web search", "web_fetch", "webfetch", "fetch_url", "fetch url", "fetch", "tool load", "tool_load",
        "todo_read", "todoread", "task_list", "listing background tasks", "get_diagnostics", "read_url_content",
        "read shell", "read_shell", "reading shell", "read_terminal", "read terminal", "command_status",
        "bash_output", "bashoutput", "task_output", "taskoutput",
        "list_mcp_tools", "mcp_list_tools", "list_mcp_resources", "listmcpresourcestool",
        "toolsearch", "tool_search", "tool search",
        "imageview", "image_view", "view_image",
        "notebookread", "notebook_read",
        "skill", "load_skill", "read_skill",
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
        for prefix in ["called ", "calling ", "call "] where candidate.hasPrefix(prefix) {
            let remainder = String(candidate.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if let fromRange = remainder.range(of: " from ", options: .backwards) {
                let parsedTool = String(remainder[..<fromRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let parsedServer = String(remainder[fromRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !parsedTool.isEmpty, !parsedTool.contains(where: \.isWhitespace), parsedServer == "veil",
                   server == nil || server?.isEmpty == true || server == "veil" {
                    candidate = parsedTool
                }
            }
            break
        }
        for wrapper in ["mcp tool:", "mcp tool "] where candidate.hasPrefix(wrapper) {
            candidate = String(candidate.dropFirst(wrapper.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        if candidate.hasPrefix("veil_veil_") {
            let name = String(candidate.dropFirst("veil_".count))
            if server == nil || server?.isEmpty == true || server == "veil" {
                return name
            }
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
        for prefix in [
            "file ", "reading ", "searching ", "loading ",
            "fetched ", "fetching ", "searched web ", "searching web ",
            "searched the web ", "searching the web ", "listed mcp tools", "listing mcp tools",
        ] where lowerTool.hasPrefix(prefix) {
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
                } else if ch == "`" || (ch == "$" && i + 1 < chars.count && chars[i + 1] == "(")
                    || (ch == "$" && i + 2 < chars.count && chars[i + 1] == "{" && chars[i + 2] == "(") {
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
            // zsh additionally runs commands inside `=(...)` process substitution; its
            // `${(flags)name}` expansion can re-evaluate the value as shell code with the
            // `e` flag, even when the command substitutions in the value were quoted away
            // or assembled by concatenation; and its glob qualifiers `pattern(e:code:)`
            // evaluate embedded code while the glob expands (the delimiter after `e` varies,
            // and `(+cmd)` runs a command per match). Quotes are stripped before zsh parses
            // the qualifiers, so the letters can hide inside quoted fragments.
            if ch == "`" || (ch == "$" && i + 1 < chars.count && chars[i + 1] == "(")
                || (ch == "$" && i + 2 < chars.count && chars[i + 1] == "{" && chars[i + 2] == "(")
                || ((ch == "<" || ch == ">" || ch == "=") && i + 1 < chars.count && chars[i + 1] == "(") {
                return nil
            }
            // Any other unquoted parenthesis is unverifiable too: zsh parses glob
            // qualifiers after quote removal, so the `e`/`+` can be quoted or assembled
            // by concatenation; in bash a bare paren is either a subshell or an error.
            if ch == "(" {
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
                let isRedirectionAmpersand = ch == "&"
                    && (current.last == ">" || (i + 1 < chars.count && chars[i + 1] == ">"))
                if ch == "|" || !isRedirectionAmpersand {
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
                if isDangerousEnvAssignment(tok) { return true }
                idx += 1
                continue
            }
            let base = ((tok as NSString).lastPathComponent).lowercased()
            if ["env", "nohup", "time", "command", "builtin"].contains(base) {
                idx += 1
                while idx < tokens.count && (tokens[idx].hasPrefix("-") || isEnvAssignment(tokens[idx])) {
                    if isDangerousEnvAssignment(tokens[idx]) { return true }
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
        case "find":
            let mutatingFlags: Set<String> = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprintf", "-fls"]
            return args.contains { mutatingFlags.contains($0) }
        case "sed":
            return sedMayMutate(args)
        case "rg":
            return hasLongFileOption(args, name: "pre")
        case "fd":
            return hasShortOrLongFlag(args, short: "x", long: "exec")
                || hasShortOrLongFlag(args, short: "X", long: "exec-batch")
        case "ag":
            return hasShortOrLongFlag(args, short: "P", long: "pager")
        case "ack":
            return hasLongFileOption(args, name: "output")
                || hasLongFileOption(args, name: "pager")
                || hasLongFileOption(args, name: "regex")
        case "bat":
            return hasLongFileOption(args, name: "pager")
        case "sort", "tree":
            return hasOutputFileOption(args)
        case "yq", "jq":
            return hasShortOrLongFlag(args, short: "i", long: "inplace") || hasShortOrLongFlag(args, short: "i", long: "in-place")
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



    /// `sort -o` and `tree -o` write directly without a shell redirection.
    private static func hasOutputFileOption(_ args: [String]) -> Bool {
        for arg in args {
            if arg == "--" { break }
            if arg == "-o" || arg == "--output" || arg.hasPrefix("--output=") { return true }
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("o") { return true }
        }
        return false
    }

    private static func hasLongFileOption(_ args: [String], name: String) -> Bool {
        for arg in args {
            if arg == "--" { break }
            if arg == "--\(name)" || arg.hasPrefix("--\(name)=") { return true }
        }
        return false
    }

    private static func hasShortOrLongFlag(_ args: [String], short: Character, long: String) -> Bool {
        for arg in args {
            if arg == "--" { break }
            if arg == "--\(long)" || arg.hasPrefix("--\(long)=") { return true }
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains(short) { return true }
        }
        return false
    }

    /// Whether a sed invocation can write files. `-i` and script files are obvious;
    /// scripts themselves can also contain `w` commands or substitution `w` flags.
    private static func sedMayMutate(_ args: [String]) -> Bool {
        var scripts: [String] = []
        var expectsExpression = false
        var sawExpression = false
        var scriptAssigned = false
        var endOfOptions = false
        var index = 0
        while index < args.count {
            let arg = args[index]
            if expectsExpression {
                guard !arg.isEmpty else { return true }
                scripts.append(arg)
                sawExpression = true
                expectsExpression = false
                index += 1
                continue
            }
            if !endOfOptions {
                if arg == "--" {
                    endOfOptions = true
                    index += 1
                    continue
                }
                if arg == "--help" || arg == "--version" { return false }
                if arg == "--in-place" || arg.hasPrefix("--in-place=") { return true }
                if arg == "--file" || arg.hasPrefix("--file=") { return true }
                if arg == "--expression" {
                    expectsExpression = true
                    index += 1
                    continue
                }
                if arg.hasPrefix("--expression=") {
                    let script = String(arg.dropFirst("--expression=".count))
                    guard !script.isEmpty else { return true }
                    scripts.append(script)
                    sawExpression = true
                    index += 1
                    continue
                }
                if arg.hasPrefix("--") { return true }
                if arg.hasPrefix("-"), arg != "-" {
                    let flags = Array(arg.dropFirst())
                    var flagIndex = 0
                    while flagIndex < flags.count {
                        switch flags[flagIndex] {
                        case "i", "f":
                            return true
                        case "e":
                            if flagIndex + 1 < flags.count {
                                scripts.append(String(flags[(flagIndex + 1)...]))
                                sawExpression = true
                            } else {
                                expectsExpression = true
                            }
                            flagIndex = flags.count
                        default:
                            flagIndex += 1
                        }
                    }
                    index += 1
                    continue
                }
            }
            if !sawExpression && !scriptAssigned {
                scripts.append(arg)
                scriptAssigned = true
            }
            index += 1
        }
        if expectsExpression { return true }
        guard !scripts.isEmpty else { return true }
        return scripts.contains(where: sedScriptMayWrite)
    }

    private static func sedScriptMayWrite(_ script: String) -> Bool {
        let chars = Array(script)
        var i = 0
        while i < chars.count {
            while i < chars.count && (chars[i] == ";" || chars[i] == "\n" || chars[i] == "{" || chars[i] == "}" || chars[i].isWhitespace) {
                i += 1
            }
            guard i < chars.count else { return false }
            if chars[i] == "#" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }

            var consumedAddress = true
            while consumedAddress {
                consumedAddress = false
                while i < chars.count && (chars[i].isWhitespace || chars[i] == "," || chars[i] == "!") { i += 1 }
                guard i < chars.count else { break }
                if chars[i].isNumber {
                    while i < chars.count && chars[i].isNumber { i += 1 }
                    consumedAddress = true
                    continue
                }
                if chars[i] == "$" {
                    i += 1
                    consumedAddress = true
                    continue
                }
                if (chars[i] == "+" || chars[i] == "~"), i + 1 < chars.count, chars[i + 1].isNumber {
                    i += 1
                    while i < chars.count && chars[i].isNumber { i += 1 }
                    consumedAddress = true
                    continue
                }
                if chars[i] == "/" {
                    guard let end = skipSedDelimitedBody(chars, start: i + 1, delimiter: "/") else { return false }
                    i = end
                    consumedAddress = true
                    continue
                }
                if chars[i] == "\\", i + 1 < chars.count {
                    let delimiter = chars[i + 1]
                    guard let end = skipSedDelimitedBody(chars, start: i + 2, delimiter: delimiter) else { return false }
                    i = end
                    consumedAddress = true
                    continue
                }
            }
            while i < chars.count && (chars[i].isWhitespace || chars[i] == "!") { i += 1 }
            guard i < chars.count else { return false }
            let command = chars[i]
            i += 1
            if command == "w" || command == "W" || command == "e" || command == "E" { return true }
            if command == "{" || command == "}" { continue }
            if command == "s" {
                guard i < chars.count else { return false }
                let delimiter = chars[i]
                guard let patternEnd = skipSedDelimitedBody(chars, start: i + 1, delimiter: delimiter),
                      let replacementEnd = skipSedDelimitedBody(chars, start: patternEnd, delimiter: delimiter) else { return false }
                i = replacementEnd
                while i < chars.count && chars[i] != ";" && chars[i] != "\n" && chars[i] != "{" && chars[i] != "}" {
                    if chars[i] == "w" || chars[i] == "W" || chars[i] == "e" || chars[i] == "E" { return true }
                    i += 1
                }
                continue
            }
            if command == "y" {
                guard i < chars.count else { return false }
                let delimiter = chars[i]
                guard let firstEnd = skipSedDelimitedBody(chars, start: i + 1, delimiter: delimiter),
                      let secondEnd = skipSedDelimitedBody(chars, start: firstEnd, delimiter: delimiter) else { return false }
                i = secondEnd
            }
            while i < chars.count && chars[i] != ";" && chars[i] != "\n" && chars[i] != "{" && chars[i] != "}" {
                i += 1
            }
        }
        return false
    }

    /// Returns the index just after a delimiter-terminated sed body, or nil when it is unterminated.
    private static func skipSedDelimitedBody(_ chars: [Character], start: Int, delimiter: Character) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == delimiter { return i + 1 }
            i += 1
        }
        return nil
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
        if readOnlyGitSubcommands.contains(sub) {
            if ["diff", "log", "show", "blame", "shortlog"].contains(sub), hasLongFileOption(rest, name: "output") {
                return true
            }
            return false
        }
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
        if target == "/dev/null" { return true }
        // Variables and globs are expanded by the shell after this lexical pass,
        // so their final location cannot be proven to stay inside the temp root.
        if target.contains("$") || target.contains("*") || target.contains("?")
            || target.contains("[") || target.contains("]") || target.contains("{") || target.contains("}")
            || target.contains("#") || target.contains("^") || target.contains("<") || target.contains(">")
            || target.contains("@(") || target.contains("+(") || target.contains("!(") {
            return false
        }
        guard let normalized = normalizedAbsolutePath(target) else { return false }
        let resolved = resolveExistingSymlinks(in: normalized)
        guard resolved == "/tmp" || resolved.hasPrefix("/tmp/")
            || resolved == "/private/tmp" || resolved.hasPrefix("/private/tmp/") else {
            return false
        }
        var st = stat()
        if lstat(resolved, &st) == 0,
           st.st_mode & S_IFMT != S_IFDIR,
           st.st_nlink > 1 {
            return false
        }
        return true
    }

    /// Redirection targets usually do not exist yet, and even a broken symlink
    /// still decides where the shell creates the file. Resolve every existing
    /// symlink component explicitly, then compare the final real location with
    /// the temporary-directory allowance.
    private static func resolveExistingSymlinks(in path: String) -> String {
        guard var components = normalizedAbsolutePath(path)?.split(separator: "/").map(String.init) else { return path }
        var resolved = "/"
        var index = 0
        var hops = 0
        while index < components.count {
            resolved = (resolved as NSString).appendingPathComponent(components[index])
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: resolved) else {
                index += 1
                continue
            }
            hops += 1
            guard hops <= 64 else { return "/" }
            let remainder = Array(components.dropFirst(index + 1))
            let parent = (resolved as NSString).deletingLastPathComponent
            let absolute = destination.hasPrefix("/") ? destination : (parent as NSString).appendingPathComponent(destination)
            components = (normalizedAbsolutePath(absolute) ?? absolute).split(separator: "/").map(String.init) + remainder
            resolved = "/"
            index = 0
        }
        return resolved
    }

    /// Lexical absolute-path normalization for redirection targets. In particular,
    /// `/tmp/../outside` must not inherit `/tmp`'s safe treatment.
    private static func normalizedAbsolutePath(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var components: [String] = []
        for piece in path.split(separator: "/", omittingEmptySubsequences: true) {
            if piece == "." { continue }
            if piece == ".." {
                if !components.isEmpty { components.removeLast() }
            } else {
                components.append(String(piece))
            }
        }
        return "/" + components.joined(separator: "/")
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { return false }
        let name = token[..<eq]
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// Environment prefixes that turn an otherwise read-only command into code execution:
    /// dynamic loader injection, and shell startup files a child shell would source.
    private static func isDangerousEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "=") else { return false }
        let name = token[..<eq].uppercased()
        if name.hasPrefix("DYLD_") || name.hasPrefix("LD_") { return true }
        // Injected or redirected git configuration can name executable hooks: a
        // `core.fsmonitor` command runs even inside a read-only `git status`.
        if name.hasPrefix("GIT_CONFIG") || name == "GIT_DIR" { return true }
        return ["BASH_ENV", "ENV", "ZSHENV"].contains(name)
    }
}
