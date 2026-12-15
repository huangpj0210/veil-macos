import Foundation
import VeilProtocol

extension ToolCallPresentation {
    private static let readToolNames: Set<String> = [
        "read", "read file", "read_file", "view_file", "readfile", "open_file", "file_read",
        "read_file_content", "notebookread", "notebook_read", "view_file_outline", "view_code_item", "read_file_lines",
    ]
    private static let fileSearchToolNames: Set<String> = [
        "glob", "find_by_name", "find_files", "list_dir", "ls", "list_files", "file_search",
        "list_directory", "list directory", "find files", "list files", "glob_search",
    ]
    private static let codeSearchToolNames: Set<String> = [
        "grep", "grep_search", "ripgrep", "rg", "search_code", "code_search", "search_files",
        "grep search", "search code", "search files", "find_in_files", "codebase_search", "text_search",
    ]
    private static let webSearchToolNames: Set<String> = [
        "web_search", "websearch", "search_web", "web search",
    ]
    private static let webFetchToolNames: Set<String> = [
        "webfetch", "web_fetch", "fetch_url", "fetch url", "fetch", "read_url_content",
    ]
    private static let pathArgRegex = try! NSRegularExpression(
        pattern: #""(?:file_path|path|Path|filePath|target_file|TargetFile|targetFile|filename)"\s*:\s*"([^"]+)""#
    )
    private static let queryArgRegex = try! NSRegularExpression(
        pattern: #""(?:pattern|glob|query|regex|text|directory)"\s*:\s*"([^"]+)""#
    )
    private static let truncatedFailureRegex = try! NSRegularExpression(
        pattern: #""(?:isError|is_error)"\s*:\s*true|"(?:ok|success)"\s*:\s*false"#
    )
    private static let failedStepRegex = try! NSRegularExpression(
        pattern: #""(?:failed|stopped)"\s*:\s*\{[^{}]*?"step"\s*:\s*(\d+)"#
    )
    static let urlArgRegex = try! NSRegularExpression(
        pattern: #""url"\s*:\s*"([^"\r\n]+)(?:"|$)"#
    )

    private static let knownStepKeys: [String] = [
        "click", "dblclick", "fill", "type", "paste", "press", "hover",
        "select", "check", "uncheck", "setChecked", "selectText",
        "scroll", "drag", "pointer", "upload", "dialog", "wait", "downloadMedia",
    ]
    private static let stepKeyRegex: NSRegularExpression = {
        let joined = knownStepKeys.joined(separator: "|")
        return try! NSRegularExpression(pattern: #""("# + joined + #")"\s*:"#)
    }()

    public static func category(for tool: VPToolCallInfo) -> ToolCategory {
        if let canonical = canonicalVeilTool(server: tool.server, tool: tool.tool) {
            return canonical.hasPrefix("veil_browser_") ? .browser : .host
        }
        let server = tool.server.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = tool.tool.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if server.isEmpty {
            if builtinTool(for: tool) != nil { return .builtin }
            if webSearchToolNames.contains(bare) || titleEmbeddedWebSearchQuery(tool.tool) != nil { return .webSearch }
            if webFetchToolNames.contains(bare) || titleEmbeddedFetchURL(tool.tool) != nil { return .webFetch }
            if readToolNames.contains(bare) || titleEmbeddedReadPath(tool.tool) != nil { return .read }
            if fileSearchToolNames.contains(bare) { return .fileSearch }
            if codeSearchToolNames.contains(bare) || bare == "searching" || titleEmbeddedSearchQuery(tool.tool) != nil {
                return .codeSearch
            }
        }
        return .external
    }

    public static func isBrowserTool(_ tool: VPToolCallInfo) -> Bool {
        category(for: tool) == .browser
    }

    /// Extracts the hostname from a browser tool's URL argument or result payload.
    public static func browserHost(for tool: VPToolCallInfo) -> String? {
        guard isBrowserTool(tool) else { return nil }
        for payload in [tool.argumentsSummary, tool.resultSummary] where !payload.isEmpty {
            if let args = jsonObject(from: payload), let host = extractHost(args["url"] as? String) {
                return host
            }
            if let rawURL = firstRegexCapture(urlArgRegex, in: payload), let host = extractHost(rawURL) {
                return host
            }
        }
        return nil
    }

    static func parseCalledFromTitle(_ raw: String) -> (server: String, tool: String)? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("?") {
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        var remainder: String?
        for prefix in ["called ", "calling ", "call "] where lower.hasPrefix(prefix) {
            remainder = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        guard let remainder,
              let fromRange = remainder.range(of: " from ", options: [.caseInsensitive, .backwards]) else {
            return nil
        }
        let tool = String(remainder[..<fromRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let server = String(remainder[fromRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tool.isEmpty, !server.isEmpty,
              !tool.contains(where: \.isWhitespace),
              !server.contains("\n") else {
            return nil
        }
        return (server, tool)
    }

    static func canonicalVeilTool(server: String, tool: String) -> String? {
        var trimmedTool = tool.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTool.hasSuffix("?") {
            trimmedTool = String(trimmedTool.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmedTool.isEmpty else { return nil }
        var trimmedServer = server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let called = parseCalledFromTitle(trimmedTool),
           trimmedServer.isEmpty || trimmedServer == called.server.lowercased() {
            trimmedServer = called.server.lowercased()
            trimmedTool = called.tool
        }

        let lowerTool = trimmedTool.lowercased()
        for wrapper in ["mcp tool:", "mcp tool "] where lowerTool.hasPrefix(wrapper) {
            trimmedTool = String(trimmedTool.dropFirst(wrapper.count)).trimmingCharacters(in: .whitespaces)
            break
        }

        for prefix in ["@veil/", "mcp__veil__", "mcp_veil_", "veil.", "veil:", "veil/", "veil__"]
        where trimmedTool.lowercased().hasPrefix(prefix) {
            let name = String(trimmedTool.dropFirst(prefix.count))
            if name.hasPrefix("veil_") { return name }
        }
        if trimmedServer == "veil" || trimmedServer.isEmpty {
            if trimmedTool.lowercased().hasPrefix("veil_veil_") {
                let name = String(trimmedTool.dropFirst("veil_".count))
                if name.hasPrefix("veil_") { return name }
            }
            if trimmedTool.hasPrefix("veil_") { return trimmedTool }
        }
        return nil
    }

    static func rawIdentifier(_ tool: VPToolCallInfo) -> String {
        tool.server.isEmpty ? tool.tool : "\(tool.server).\(tool.tool)"
    }

    static func externalDisplayName(_ tool: VPToolCallInfo) -> String {
        if !tool.server.isEmpty {
            return "\(tool.server) · \(tool.tool)"
        }
        if let called = parseCalledFromTitle(tool.tool) {
            return "\(called.server) · \(called.tool)"
        }
        var candidate = tool.tool.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasSuffix("?") {
            candidate = String(candidate.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lower = candidate.lowercased()
        for wrapper in ["mcp tool:", "mcp tool "] where lower.hasPrefix(wrapper) {
            candidate = String(candidate.dropFirst(wrapper.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        if candidate.hasPrefix("@"), let slash = candidate.firstIndex(of: "/") {
            let server = candidate[candidate.index(after: candidate.startIndex)..<slash]
            let name = candidate[candidate.index(after: slash)...]
            if !server.isEmpty && !name.isEmpty {
                return "\(server) · \(name)"
            }
        }
        if candidate.hasPrefix("mcp__") {
            let rest = candidate.dropFirst("mcp__".count)
            if let separator = rest.range(of: "__") {
                let server = rest[..<separator.lowerBound]
                let name = rest[separator.upperBound...]
                if !server.isEmpty && !name.isEmpty {
                    return "\(server) · \(name)"
                }
            }
        }
        if let slash = candidate.firstIndex(of: "/") {
            let server = candidate[..<slash]
            let name = candidate[candidate.index(after: slash)...]
            if !server.isEmpty && !name.isEmpty && !server.contains(" ") && !name.contains(" ") && !name.contains("/") {
                return "\(server) · \(name)"
            }
        }
        return candidate.isEmpty ? tool.tool : candidate
    }

    public static func readFilePath(for tool: VPToolCallInfo) -> String? {
        guard category(for: tool) == .read else { return nil }
        return extractPathArgument(from: tool.argumentsSummary) ?? titleEmbeddedReadPath(tool.tool)
    }

    public static func webSearchQuery(for tool: VPToolCallInfo) -> String? {
        if let args = jsonObject(from: tool.argumentsSummary) {
            for key in ["query", "q", "search_query"] {
                if let val = args[key] as? String {
                    let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return firstRegexCapture(queryArgRegex, in: tool.argumentsSummary)
            ?? titleEmbeddedWebSearchQuery(tool.tool)
    }

    static func builtinTool(for tool: VPToolCallInfo) -> BuiltinTool? {
        guard tool.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var cleanTitle = tool.tool.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanTitle.hasSuffix("?") {
            cleanTitle = String(cleanTitle.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let bare = cleanTitle.lowercased()
        switch bare {
        case "read shell", "read_shell", "reading shell", "read_terminal", "read terminal",
             "command_status", "bash_output", "bashoutput", "task_output", "taskoutput":
            return .shellRead
        case "write shell", "write_shell", "writing shell", "send_command_input":
            return .shellWrite
        case "kill shell", "kill_shell", "killshell", "stop_shell", "stop shell", "task_stop", "taskstop":
            return .shellStop
        case "list_mcp_tools", "mcp_list_tools", "list_mcp_resources", "listmcpresourcestool":
            let args = jsonObject(from: tool.argumentsSummary)
            let server = ((args?["server_name"] as? String) ?? (args?["server"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .mcpListTools(server: server?.isEmpty == false ? server : nil)
        case "toolsearch", "tool_search", "tool search", "tool load", "tool_load":
            return .toolSearch
        case "skill", "load_skill", "use_skill", "read_skill":
            let args = jsonObject(from: tool.argumentsSummary)
            let name = ((args?["skill"] as? String) ?? (args?["name"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .skill(name: name?.isEmpty == false ? name : nil)
        case "imageview", "image_view", "view_image":
            let path = extractPathArgument(from: tool.argumentsSummary) ?? plainSummaryPath(tool.argumentsSummary)
            return .imageView(path: path)
        case "imagegeneration", "image_generation", "generate_image":
            return .imageGeneration
        case "retry":
            return .retry
        case "todoread", "todo_read", "task_list", "tasklist", "list_tasks", "listing background tasks":
            return .todoRead
        case "todowrite", "todo_write", "update_plan", "write_todos":
            return .todoWrite
        case "enterplanmode", "enter_plan_mode":
            return .planModeEnter
        case "exitplanmode", "exit_plan_mode":
            return .planModeExit
        default:
            for prefix in ["listed mcp tools", "listing mcp tools"] where bare.hasPrefix(prefix) {
                let rest = String(cleanTitle.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                var server: String?
                if rest.lowercased().hasPrefix("for ") {
                    let candidate = String(rest.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty { server = candidate }
                }
                if server == nil {
                    let args = jsonObject(from: tool.argumentsSummary)
                    let argServer = ((args?["server_name"] as? String) ?? (args?["server"] as? String))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let argServer, !argServer.isEmpty { server = argServer }
                }
                return .mcpListTools(server: server)
            }
            return nil
        }
    }

    private static func plainSummaryPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.first != "{", trimmed.first != "[" else { return nil }
        return trimmed
    }

    static func titleEmbeddedReadPath(_ rawTool: String) -> String? {
        let trimmed = rawTool.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["File ", "Reading "] where trimmed.hasPrefix(prefix) {
            let candidate = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { continue }
            let lower = candidate.lowercased()
            if lower == "file" || lower == "files" { continue }
            if candidate.contains("/") || candidate.contains(".") || !candidate.contains(" ") {
                return candidate
            }
        }
        return nil
    }

    static func titleEmbeddedSearchQuery(_ rawTool: String) -> String? {
        let trimmed = rawTool.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("searching ") else { return nil }
        var query = String(trimmed.dropFirst("searching ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if query.lowercased().hasPrefix("for ") {
            query = String(query.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return query.isEmpty ? nil : query
    }

    static func titleEmbeddedWebSearchQuery(_ rawTool: String) -> String? {
        let trimmed = rawTool.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for prefix in ["searched web for ", "searching web for ", "searched the web for ", "searching the web for "]
        where lower.hasPrefix(prefix) {
            let query = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return query.isEmpty ? nil : query
        }
        return nil
    }

    static func titleEmbeddedFetchURL(_ rawTool: String) -> String? {
        let trimmed = rawTool.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for prefix in ["fetched ", "fetching "] where lower.hasPrefix(prefix) {
            let candidate = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateLower = candidate.lowercased()
            if candidateLower.hasPrefix("http://") || candidateLower.hasPrefix("https://") || extractHost(candidate) != nil {
                return candidate
            }
        }
        return nil
    }

    static func extractPathArgument(from raw: String) -> String? {
        let keys = ["file_path", "path", "Path", "filePath", "target_file", "TargetFile", "targetFile", "filename"]
        if let args = jsonObject(from: raw) {
            for key in keys {
                if let val = args[key] as? String {
                    let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return firstRegexCapture(pathArgRegex, in: raw)
    }

    static func extractFileSearchArgument(from raw: String, workspaceRoot: String?) -> String? {
        if let args = jsonObject(from: raw) {
            for key in ["pattern", "glob"] {
                if let val = args[key] as? String {
                    let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            for key in ["path", "directory"] {
                if let val = args[key] as? String {
                    let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return ActivityPathFormatter.relative(trimmed, workspaceRoot: workspaceRoot) }
                }
            }
        }
        guard let fallback = firstRegexCapture(queryArgRegex, in: raw) else { return nil }
        return fallback.contains("/") ? ActivityPathFormatter.relative(fallback, workspaceRoot: workspaceRoot) : fallback
    }

    static func extractCodeSearchArgument(from raw: String) -> String? {
        if let args = jsonObject(from: raw) {
            for key in ["pattern", "query", "regex", "text"] {
                if let val = args[key] as? String {
                    let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return firstRegexCapture(queryArgRegex, in: raw)
    }

    static func firstRegexCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        let captured = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return captured.isEmpty ? nil : captured
    }

    static func extractFailedActStep(from resultSummary: String, depth: Int = 0) -> Int? {
        guard depth <= 3 else { return nil }
        let trimmed = resultSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let jsonSlice = splitLeadingJSON(trimmed)?.json ?? (trimmed.first == "{" || trimmed.first == "[" ? trimmed : nil),
           let data = jsonSlice.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            if let dict = parsed as? [String: Any] {
                if let failedObj = dict["failed"] as? [String: Any], let step = failedObj["step"] as? Int {
                    return step
                }
                if let stoppedObj = dict["stopped"] as? [String: Any], let step = stoppedObj["step"] as? Int {
                    return step
                }
                if let content = dict["content"] as? [Any] {
                    for element in content {
                        if let entry = element as? [String: Any], let text = entry["text"] as? String,
                           let step = extractFailedActStep(from: text, depth: depth + 1) {
                            return step
                        }
                    }
                }
            } else if let array = parsed as? [Any] {
                for element in array {
                    if let entry = element as? [String: Any], let text = entry["text"] as? String,
                       let step = extractFailedActStep(from: text, depth: depth + 1) {
                        return step
                    }
                }
            }
        }
        if let raw = firstRegexCapture(failedStepRegex, in: trimmed), let step = Int(raw) {
            return step
        }
        return nil
    }

    static func stepFamily(_ key: String) -> StepFamily? {
        switch key {
        case "click", "dblclick": .click
        case "fill", "type", "paste": .fill
        case "press": .press
        case "scroll": .scroll
        case "hover": .hover
        case "select", "check", "uncheck", "setChecked", "selectText": .select
        case "upload": .upload
        case "dialog": .dialog
        case "wait": .wait
        case "downloadMedia": .download
        case "drag", "pointer": .pointer
        default: nil
        }
    }

    static func extractActStepKeys(args: [String: Any]?, rawArguments: String) -> [String] {
        if let steps = args?["steps"] as? [[String: Any]] {
            let keys = steps.compactMap { step in
                step.keys.first(where: { stepFamily($0) != nil }) ?? step.keys.first
            }
            if !keys.isEmpty { return keys }
        }
        let searchRange: Substring
        if let range = rawArguments.range(of: #""steps""#) {
            searchRange = rawArguments[range.upperBound...]
        } else {
            searchRange = rawArguments[...]
        }
        let slice = String(searchRange)
        let nsRange = NSRange(location: 0, length: (slice as NSString).length)
        return stepKeyRegex.matches(in: slice, range: nsRange).compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            return (slice as NSString).substring(with: match.range(at: 1))
        }
    }

    static func splitLeadingJSON(_ trimmed: String) -> (json: String, trailing: String)? {
        guard let first = trimmed.first, first == "{" || first == "[" else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                switch ch {
                case "\"":
                    inString = true
                case "{", "[":
                    depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 {
                        let end = trimmed.index(after: idx)
                        let jsonSlice = String(trimmed[..<end])
                        let rest = String(trimmed[end...])
                        if rest.isEmpty {
                            return (jsonSlice, "")
                        }
                        guard rest.first?.isWhitespace == true else { return nil }
                        let trailing = rest.trimmingCharacters(in: .whitespacesAndNewlines)
                        return (jsonSlice, trailing)
                    }
                default:
                    break
                }
            }
            idx = trimmed.index(after: idx)
        }
        return nil
    }

    static func jsonObject(from raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{" else { return nil }
        let candidate = splitLeadingJSON(trimmed)?.json ?? trimmed
        guard let data = candidate.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return parsed
    }

    static func extractHost(_ rawURL: String?) -> String? {
        guard let raw = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw), let host = url.host, !host.isEmpty
        else { return nil }
        return host
    }

    static func formattedPayload(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let split = splitLeadingJSON(trimmed),
              let data = split.json.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(json),
              let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let formatted = String(data: pretty, encoding: .utf8)
        else { return trimmed }
        return split.trailing.isEmpty ? formatted : formatted + "\n\n" + split.trailing
    }

    public static func resultIndicatesFailure(_ resultSummary: String) -> Bool {
        let trimmed = resultSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.first == "{" || trimmed.first == "[" {
            let candidate = splitLeadingJSON(trimmed)?.json ?? trimmed
            if let data = candidate.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) {
                return jsonIndicatesFailure(json, depth: 0)
            }
        }
        if trimmed.first == "{" {
            let ns = trimmed as NSString
            return truncatedFailureRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil
        }
        return false
    }

    private static func jsonIndicatesFailure(_ value: Any, depth: Int) -> Bool {
        guard depth <= 3 else { return false }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.first == "{" || trimmed.first == "[" else { return false }
            let candidate = splitLeadingJSON(trimmed)?.json ?? trimmed
            if let data = candidate.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data) {
                return jsonIndicatesFailure(nested, depth: depth + 1)
            }
            if trimmed.first == "{" {
                let ns = trimmed as NSString
                return truncatedFailureRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil
            }
            return false
        }
        if let array = value as? [Any] {
            for element in array {
                if jsonIndicatesFailure(element, depth: depth + 1) { return true }
                if let dict = element as? [String: Any] {
                    if let text = dict["text"] as? String, jsonIndicatesFailure(text, depth: depth + 1) { return true }
                    if let contentDict = dict["content"] as? [String: Any],
                       let text = contentDict["text"] as? String,
                       jsonIndicatesFailure(text, depth: depth + 1) {
                        return true
                    }
                }
            }
            return false
        }
        if let dict = value as? [String: Any] {
            if (dict["isError"] as? Bool) == true || (dict["is_error"] as? Bool) == true { return true }
            if (dict["ok"] as? Bool) == false || (dict["success"] as? Bool) == false { return true }
            if let err = dict["error"], !(err is NSNull) {
                if (err as? Bool) == true { return true }
                if let str = err as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
                if let obj = err as? [String: Any], !obj.isEmpty { return true }
            }
            if let structured = dict["structuredContent"], jsonIndicatesFailure(structured, depth: depth + 1) { return true }
            if let content = dict["content"], jsonIndicatesFailure(content, depth: depth + 1) { return true }
        }
        return false
    }
}
