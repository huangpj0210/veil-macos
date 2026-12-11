import Foundation
import SwiftUI
import VeilProtocol

/// Semantic presentation, icon mapping, and expandable detail rendering for
/// tool calls in the conversation timeline and right-side sources panel.
public enum ToolCallPresentation {
    public enum ToolCategory: Equatable, Sendable {
        case browser
        case host
        case read
        case fileSearch
        case codeSearch
        case webFetch
        case external
    }

    private static let readToolNames: Set<String> = [
        "read", "read file", "read_file", "view_file", "readfile", "open_file", "file_read",
    ]
    private static let fileSearchToolNames: Set<String> = [
        "glob", "find_by_name", "find_files", "list_dir", "ls", "list_files", "file_search",
    ]
    private static let codeSearchToolNames: Set<String> = [
        "grep", "grep_search", "ripgrep", "rg", "search_code", "code_search", "search_files",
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
    private static let urlArgRegex = try! NSRegularExpression(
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
            if readToolNames.contains(bare) || titleEmbeddedReadPath(tool.tool) != nil { return .read }
            if fileSearchToolNames.contains(bare) { return .fileSearch }
            if codeSearchToolNames.contains(bare) || bare == "searching" || titleEmbeddedSearchQuery(tool.tool) != nil { return .codeSearch }
            if webFetchToolNames.contains(bare) { return .webFetch }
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

    static func canonicalVeilTool(server: String, tool: String) -> String? {
        var trimmedTool = tool.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTool.hasSuffix("?") {
            trimmedTool = String(trimmedTool.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmedTool.isEmpty else { return nil }
        let trimmedServer = server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let lowerTool = trimmedTool.lowercased()
        for wrapper in ["mcp tool:", "mcp tool "] where lowerTool.hasPrefix(wrapper) {
            trimmedTool = String(trimmedTool.dropFirst(wrapper.count)).trimmingCharacters(in: .whitespaces)
            break
        }

        if trimmedServer == "veil" || trimmedServer.isEmpty {
            if trimmedTool.hasPrefix("veil_") { return trimmedTool }
        }
        for prefix in ["@veil/", "mcp__veil__", "mcp_veil_", "veil.", "veil:", "veil/", "veil__"]
        where trimmedTool.lowercased().hasPrefix(prefix) {
            let name = String(trimmedTool.dropFirst(prefix.count))
            if name.hasPrefix("veil_") { return name }
        }
        return nil
    }

    public static func icon(for tool: VPToolCallInfo) -> String {
        switch category(for: tool) {
        case .browser, .webFetch:
            return "globe"
        case .read:
            return "eye"
        case .fileSearch, .codeSearch:
            return "magnifyingglass"
        case .host:
            let canonical = canonicalVeilTool(server: tool.server, tool: tool.tool) ?? tool.tool
            switch canonical {
            case "veil_thread_read": return "bubble.left.and.text.bubble.right"
            case "veil_wait_start", "veil_wait_list", "veil_wait_cancel", "veil_wait_transfer": return "clock"
            case "veil_window_run": return "gauge.with.needle"
            case "veil_share", "veil_share_show": return "square.and.arrow.up"
            case "veil_task_create", "veil_task_list", "veil_task_update", "veil_task_slots": return "checklist"
            case "veil_schedule_create", "veil_schedule_list", "veil_schedule_update", "veil_schedule_delete": return "calendar.badge.clock"
            case "veil_secret_exec": return "lock.shield"
            default: return "square.stack"
            }
        case .external:
            return "wrench.and.screwdriver"
        }
    }

    static func rawIdentifier(_ tool: VPToolCallInfo) -> String {
        tool.server.isEmpty ? tool.tool : "\(tool.server).\(tool.tool)"
    }

    static func externalDisplayName(_ tool: VPToolCallInfo) -> String {
        if !tool.server.isEmpty {
            return "\(tool.server) · \(tool.tool)"
        }
        if tool.tool.hasPrefix("@"), let slash = tool.tool.firstIndex(of: "/") {
            let server = tool.tool[tool.tool.index(after: tool.tool.startIndex)..<slash]
            let name = tool.tool[tool.tool.index(after: slash)...]
            if !server.isEmpty && !name.isEmpty {
                return "\(server) · \(name)"
            }
        }
        if tool.tool.hasPrefix("mcp__") {
            let rest = tool.tool.dropFirst("mcp__".count)
            if let separator = rest.range(of: "__") {
                let server = rest[..<separator.lowerBound]
                let name = rest[separator.upperBound...]
                if !server.isEmpty && !name.isEmpty {
                    return "\(server) · \(name)"
                }
            }
        }
        return tool.tool
    }

    public static func sourceEntry(for tool: VPToolCallInfo) -> (key: String, icon: String, label: String) {
        switch category(for: tool) {
        case .browser:
            return ("tool:veil_browser", "globe", VeilLabels.string("tool.source.browser"))
        case .host:
            let canonical = canonicalVeilTool(server: tool.server, tool: tool.tool) ?? tool.tool
            return ("tool:\(canonical)", icon(for: tool), label(for: tool, status: .completed))
        case .webFetch:
            let display = label(for: tool, status: .completed)
            return ("tool:webfetch:\(display)", icon(for: tool), display)
        case .read, .fileSearch, .codeSearch:
            let display = label(for: tool, status: .completed)
            return ("tool:\(rawIdentifier(tool)):\(display)", icon(for: tool), display)
        case .external:
            let display = externalDisplayName(tool)
            return ("tool:\(rawIdentifier(tool))", icon(for: tool), display)
        }
    }

    public static func readFilePath(for tool: VPToolCallInfo) -> String? {
        guard category(for: tool) == .read else { return nil }
        return extractPathArgument(from: tool.argumentsSummary) ?? titleEmbeddedReadPath(tool.tool)
    }

    public static func label(for tool: VPToolCallInfo, status: VPItemStatus, workspaceRoot: String? = nil) -> String {
        let running = status == .inProgress
        let failed = !running && (status == .failed || (status == .completed && resultIndicatesFailure(tool.resultSummary)))
        if let canonical = canonicalVeilTool(server: tool.server, tool: tool.tool) {
            if canonical.hasPrefix("veil_browser_") {
                return browserLabel(canonical, argumentsSummary: tool.argumentsSummary, resultSummary: tool.resultSummary,
                                    running: running, failed: failed)
            }
            return hostLabel(canonical, running: running)
        }
        switch category(for: tool) {
        case .read:
            if let path = extractPathArgument(from: tool.argumentsSummary) ?? titleEmbeddedReadPath(tool.tool) {
                let shortPath = ActivityPathFormatter.relative(path, workspaceRoot: workspaceRoot)
                return running
                    ? VeilLabels.string("tool.read.file.running \(shortPath)")
                    : VeilLabels.string("tool.read.file \(shortPath)")
            }
            return VeilLabels.string(running ? "tool.read.running" : "tool.read")
        case .fileSearch:
            if let query = extractFileSearchArgument(from: tool.argumentsSummary, workspaceRoot: workspaceRoot) {
                return running
                    ? VeilLabels.string("tool.search.files.query.running \(query)")
                    : VeilLabels.string("tool.search.files.query \(query)")
            }
            return VeilLabels.string(running ? "tool.search.files.running" : "tool.search.files")
        case .codeSearch:
            if let query = extractCodeSearchArgument(from: tool.argumentsSummary) ?? titleEmbeddedSearchQuery(tool.tool) {
                return running
                    ? VeilLabels.string("tool.search.code.query.running \(query)")
                    : VeilLabels.string("tool.search.code.query \(query)")
            }
            return VeilLabels.string(running ? "tool.search.code.running" : "tool.search.code")
        case .webFetch:
            let args = jsonObject(from: tool.argumentsSummary)
            let rawURL = (args?["url"] as? String) ?? (args?["Url"] as? String) ?? (args?["URL"] as? String)
                ?? firstRegexCapture(urlArgRegex, in: tool.argumentsSummary)
            if let host = extractHost(rawURL) {
                return running
                    ? VeilLabels.string("tool.webfetch.host.running \(host)")
                    : VeilLabels.string("tool.webfetch.host \(host)")
            }
            return VeilLabels.string(running ? "tool.webfetch.running" : "tool.webfetch")
        case .browser, .host, .external:
            let display = externalDisplayName(tool)
            return running ? VeilLabels.string("activity.running.tool \(display)") : display
        }
    }

    private static func titleEmbeddedReadPath(_ rawTool: String) -> String? {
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

    private static func titleEmbeddedSearchQuery(_ rawTool: String) -> String? {
        let trimmed = rawTool.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("searching ") else { return nil }
        var query = String(trimmed.dropFirst("searching ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if query.lowercased().hasPrefix("for ") {
            query = String(query.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return query.isEmpty ? nil : query
    }

    private static func extractPathArgument(from raw: String) -> String? {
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

    private static func extractFileSearchArgument(from raw: String, workspaceRoot: String?) -> String? {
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

    private static func extractCodeSearchArgument(from raw: String) -> String? {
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

    private static func firstRegexCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        let captured = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return captured.isEmpty ? nil : captured
    }

    private static func browserLabel(_ name: String, argumentsSummary: String, resultSummary: String,
                                     running: Bool, failed: Bool) -> String {
        let args = jsonObject(from: argumentsSummary)
        switch name {
        case "veil_browser_open":
            if let host = extractHost(args?["url"] as? String) {
                return running
                    ? VeilLabels.string("tool.browser.open.host.running \(host)")
                    : VeilLabels.string("tool.browser.open.host \(host)")
            }
            return VeilLabels.string(running ? "tool.browser.open.running" : "tool.browser.open")
        case "veil_browser_navigate":
            switch args?["action"] as? String {
            case "back":
                return VeilLabels.string(running ? "tool.browser.navigate.back.running" : "tool.browser.navigate.back")
            case "forward":
                return VeilLabels.string(running ? "tool.browser.navigate.forward.running" : "tool.browser.navigate.forward")
            case "reload":
                return VeilLabels.string(running ? "tool.browser.navigate.reload.running" : "tool.browser.navigate.reload")
            default:
                if let host = extractHost(args?["url"] as? String) {
                    return running
                        ? VeilLabels.string("tool.browser.navigate.host.running \(host)")
                        : VeilLabels.string("tool.browser.navigate.host \(host)")
                }
                return VeilLabels.string(running ? "tool.browser.navigate.running" : "tool.browser.navigate")
            }
        case "veil_browser_snapshot":
            let isDiff = (args?["diff"] as? Bool) == true
            if isDiff {
                return VeilLabels.string(running ? "tool.browser.snapshot.diff.running" : "tool.browser.snapshot.diff")
            }
            return VeilLabels.string(running ? "tool.browser.snapshot.running" : "tool.browser.snapshot")
        case "veil_browser_act":
            return browserActLabel(args: args, rawArguments: argumentsSummary, resultSummary: resultSummary,
                                   running: running, failed: failed)
        case "veil_browser_pages":
            return VeilLabels.string(running ? "tool.browser.pages.running" : "tool.browser.pages")
        case "veil_browser_screenshot":
            return VeilLabels.string(running ? "tool.browser.screenshot.running" : "tool.browser.screenshot")
        case "veil_browser_record":
            return VeilLabels.string(running ? "tool.browser.record.running" : "tool.browser.record")
        case "veil_browser_console":
            return VeilLabels.string(running ? "tool.browser.console.running" : "tool.browser.console")
        case "veil_browser_handoff":
            return VeilLabels.string(running ? "tool.browser.handoff.running" : "tool.browser.handoff")
        case "veil_browser_finish":
            return VeilLabels.string(running ? "tool.browser.finish.running" : "tool.browser.finish")
        case "veil_browser_query":
            return VeilLabels.string(running ? "tool.browser.query.running" : "tool.browser.query")
        case "veil_browser_inspect":
            return VeilLabels.string(running ? "tool.browser.inspect.running" : "tool.browser.inspect")
        case "veil_browser_viewport":
            return VeilLabels.string(running ? "tool.browser.viewport.running" : "tool.browser.viewport")
        case "veil_browser_present":
            return VeilLabels.string(running ? "tool.browser.present.running" : "tool.browser.present")
        case "veil_browser_clipboard":
            return VeilLabels.string(running ? "tool.browser.clipboard.running" : "tool.browser.clipboard")
        case "veil_browser_assets":
            return VeilLabels.string(running ? "tool.browser.assets.running" : "tool.browser.assets")
        case "veil_browser_read":
            return VeilLabels.string(running ? "tool.browser.read.running" : "tool.browser.read")
        case "veil_browser_webmcp":
            return VeilLabels.string(running ? "tool.browser.webmcp.running" : "tool.browser.webmcp")
        case "veil_browser_eval":
            return VeilLabels.string(running ? "tool.browser.eval.running" : "tool.browser.eval")
        default:
            return running ? VeilLabels.string("activity.running.tool \(name)") : name
        }
    }

    private enum StepFamily: Hashable {
        case click, fill, press, scroll, hover, select, upload, dialog, wait, download, pointer
    }

    private static func browserActLabel(args: [String: Any]?, rawArguments: String, resultSummary: String,
                                        running: Bool, failed: Bool) -> String {
        let stepKeys = extractActStepKeys(args: args, rawArguments: rawArguments)
        guard !stepKeys.isEmpty else {
            if running { return VeilLabels.string("tool.browser.act.running") }
            return VeilLabels.string(failed ? "tool.browser.act.failed" : "tool.browser.act")
        }
        let count = stepKeys.count
        if failed, count > 1 {
            if let failedStep = extractFailedActStep(from: resultSummary), failedStep >= 0, failedStep < count {
                return VeilLabels.string("tool.browser.act.steps.failed_at \(failedStep + 1) \(count)")
            }
            return VeilLabels.string("tool.browser.act.steps.failed \(count)")
        }
        let families = Set(stepKeys.compactMap(stepFamily))
        if families.count == 1, let family = families.first {
            switch family {
            case .click:
                return VeilLabels.string(running ? "tool.browser.act.click.running" : (failed ? "tool.browser.act.click.failed" : "tool.browser.act.click"))
            case .fill:
                return VeilLabels.string(running ? "tool.browser.act.fill.running" : (failed ? "tool.browser.act.fill.failed" : "tool.browser.act.fill"))
            case .press:
                return VeilLabels.string(running ? "tool.browser.act.press.running" : (failed ? "tool.browser.act.press.failed" : "tool.browser.act.press"))
            case .scroll:
                return VeilLabels.string(running ? "tool.browser.act.scroll.running" : (failed ? "tool.browser.act.scroll.failed" : "tool.browser.act.scroll"))
            case .hover:
                return VeilLabels.string(running ? "tool.browser.act.hover.running" : (failed ? "tool.browser.act.hover.failed" : "tool.browser.act.hover"))
            case .select:
                return VeilLabels.string(running ? "tool.browser.act.select.running" : (failed ? "tool.browser.act.select.failed" : "tool.browser.act.select"))
            case .upload:
                return VeilLabels.string(running ? "tool.browser.act.upload.running" : (failed ? "tool.browser.act.upload.failed" : "tool.browser.act.upload"))
            case .dialog:
                return VeilLabels.string(running ? "tool.browser.act.dialog.running" : (failed ? "tool.browser.act.dialog.failed" : "tool.browser.act.dialog"))
            case .wait:
                return VeilLabels.string(running ? "tool.browser.act.wait.running" : (failed ? "tool.browser.act.wait.failed" : "tool.browser.act.wait"))
            case .download:
                return VeilLabels.string(running ? "tool.browser.act.download.running" : (failed ? "tool.browser.act.download.failed" : "tool.browser.act.download"))
            case .pointer:
                return VeilLabels.string(running ? "tool.browser.act.pointer.running" : (failed ? "tool.browser.act.pointer.failed" : "tool.browser.act.pointer"))
            }
        }
        if count > 1 {
            return running
                ? VeilLabels.string("tool.browser.act.steps.running \(count)")
                : VeilLabels.string("tool.browser.act.steps \(count)")
        }
        return VeilLabels.string(running ? "tool.browser.act.running" : (failed ? "tool.browser.act.failed" : "tool.browser.act"))
    }

    private static func extractFailedActStep(from resultSummary: String, depth: Int = 0) -> Int? {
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

    private static func stepFamily(_ key: String) -> StepFamily? {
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

    private static func extractActStepKeys(args: [String: Any]?, rawArguments: String) -> [String] {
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

    private static func hostLabel(_ name: String, running: Bool) -> String {
        switch name {
        case "veil_thread_read":
            return VeilLabels.string(running ? "tool.host.thread_read.running" : "tool.host.thread_read")
        case "veil_wait_start":
            return VeilLabels.string(running ? "tool.host.wait_start.running" : "tool.host.wait_start")
        case "veil_wait_list":
            return VeilLabels.string(running ? "tool.host.wait_list.running" : "tool.host.wait_list")
        case "veil_wait_cancel":
            return VeilLabels.string(running ? "tool.host.wait_cancel.running" : "tool.host.wait_cancel")
        case "veil_wait_transfer":
            return VeilLabels.string(running ? "tool.host.wait_transfer.running" : "tool.host.wait_transfer")
        case "veil_window_run":
            return VeilLabels.string(running ? "tool.host.window_run.running" : "tool.host.window_run")
        case "veil_share":
            return VeilLabels.string(running ? "tool.host.share.running" : "tool.host.share")
        case "veil_share_show":
            return VeilLabels.string(running ? "tool.host.share_show.running" : "tool.host.share_show")
        case "veil_task_create":
            return VeilLabels.string(running ? "tool.host.task_create.running" : "tool.host.task_create")
        case "veil_task_list":
            return VeilLabels.string(running ? "tool.host.task_list.running" : "tool.host.task_list")
        case "veil_task_update":
            return VeilLabels.string(running ? "tool.host.task_update.running" : "tool.host.task_update")
        case "veil_task_slots":
            return VeilLabels.string(running ? "tool.host.task_slots.running" : "tool.host.task_slots")
        case "veil_secret_exec":
            return VeilLabels.string(running ? "tool.host.secret_exec.running" : "tool.host.secret_exec")
        case "veil_schedule_create":
            return VeilLabels.string(running ? "tool.host.schedule_create.running" : "tool.host.schedule_create")
        case "veil_schedule_list":
            return VeilLabels.string(running ? "tool.host.schedule_list.running" : "tool.host.schedule_list")
        case "veil_schedule_update":
            return VeilLabels.string(running ? "tool.host.schedule_update.running" : "tool.host.schedule_update")
        case "veil_schedule_delete":
            return VeilLabels.string(running ? "tool.host.schedule_delete.running" : "tool.host.schedule_delete")
        default:
            return running ? VeilLabels.string("activity.running.tool \(name)") : name
        }
    }

    private static func splitLeadingJSON(_ trimmed: String) -> (json: String, trailing: String)? {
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

    private static func jsonObject(from raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{" else { return nil }
        let candidate = splitLeadingJSON(trimmed)?.json ?? trimmed
        guard let data = candidate.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return parsed
    }

    private static func extractHost(_ rawURL: String?) -> String? {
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

/// Expandable detail box for a single `.toolCall` entry in `ActivityEntryView`.
struct ToolCallDetailView: View {
    let item: VPItem

    private var argumentsText: String { ToolCallPresentation.formattedPayload(item.toolCall.argumentsSummary) }
    private var resultText: String { ToolCallPresentation.formattedPayload(item.toolCall.resultSummary) }
    private var rawID: String { ToolCallPresentation.rawIdentifier(item.toolCall) }
    private var showRawID: Bool {
        ToolCallPresentation.category(for: item.toolCall) != .external
            || rawID != ToolCallPresentation.externalDisplayName(item.toolCall)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showRawID, !rawID.isEmpty {
                Text(verbatim: rawID)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .textSelection(.enabled)
            }
            if !argumentsText.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("item.tool.arguments", bundle: .module)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.tertiaryText)
                    payloadText(argumentsText, color: VeilTheme.secondaryText)
                }
            }
            if !resultText.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.isEffectivelyFailed ? "item.tool.error" : "item.tool.result", bundle: .module)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(item.isEffectivelyFailed ? VeilTheme.danger : VeilTheme.tertiaryText)
                    payloadText(resultText, color: item.isEffectivelyFailed ? VeilTheme.danger : VeilTheme.secondaryText)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func payloadText(_ text: String, color: Color) -> some View {
        let lineCount = text.reduce(into: 1) { count, char in if char == "\n" { count += 1 } }
        let content = Text(verbatim: text)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(color)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        if lineCount > 10 || text.count > 500 {
            ScrollView { content }
                .frame(height: 180)
        } else {
            content
        }
    }
}
