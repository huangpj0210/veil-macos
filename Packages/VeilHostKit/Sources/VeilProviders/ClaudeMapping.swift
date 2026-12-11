import Foundation
import VeilEngine
import VeilProtocol

enum ClaudeMapping {
    static func models(_ value: JSONValue?) -> [ModelInfo] {
        // `default` is a real selectable value in the CLI's own picker ("use
        // the configured default"), so it stays in the catalog and carries the
        // default flag; `set_model default` is accepted and resets any override.
        (value?.array ?? []).compactMap { entry in
            guard let id = entry["value"]?.string else { return nil }
            var tiers: [ModelInfo.ServiceTier] = []
            if entry["supportsFastMode"]?.bool == true {
                tiers.append(ModelInfo.ServiceTier(id: "fast", displayName: "Fast"))
            }
            // Claude 2.1.340 already applies global and per-model effort caps
            // to this list. get_settings would also expose unrelated env values.
            var model = ModelInfo(id: id, displayName: entry["displayName"]?.string, isDefault: id == "default",
                                  serviceTiers: tiers)
            model.effortOptionsKnown = true
            guard entry["supportsEffort"]?.bool == true else { return model }
            var seen: Set<String> = ["default"]
            let choices = (entry["supportedEffortLevels"]?.array ?? []).compactMap(\.string)
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            if !choices.isEmpty {
                model.efforts = ["default"] + choices
                model.defaultEffort = "default"
            }
            return model
        }
    }

    static func slashCommands(_ value: JSONValue?) -> [SlashCommandInfo] {
        var commands: [SlashCommandInfo] = []
        var seen: Set<String> = []
        for entry in value?.array ?? [] {
            guard let rawName = entry["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            let name = rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            let rawDesc = entry["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let description = rawDesc.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
            let rawHint = entry["argumentHint"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let inputHint = rawHint.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
            commands.append(SlashCommandInfo(name: name, description: description, inputHint: inputHint, kind: .command))
        }
        return commands
    }

    /// Strips ANSI / VT CSI & OSC control sequences from CLI-rendered reason text.
    static func stripVT(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"\u{001B}(?:\[[0-?]*[ -/]*[@-~]|\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\)|[@-Z\\-_])"#,
            with: "",
            options: .regularExpression
        )
    }

    static func approval(id: String, request: JSONValue, workspace: String) -> AgentRequest {
        let tool = request["tool_name"]?.string ?? ""
        let input = request["input"] ?? .object([:])
        let itemID = request["tool_use_id"]?.string
        let rawReason = request["decision_reason"]?.string ?? request["description"]?.string
        let cleanReason = rawReason.map { stripVT($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 } ?? tool

        let suppressAlways = request["suppress_always_allow_rule"]?.bool == true
        let hasSuggestions = !(request["permission_suggestions"]?.array ?? []).isEmpty
        var options = [DecisionOption(id: "allow", kind: .accept)]
        if hasSuggestions && !suppressAlways {
            options.append(DecisionOption(id: "allow_session", kind: .acceptForSession))
        }
        options.append(DecisionOption(id: "deny", kind: .decline))
        if tool != "AskUserQuestion" {
            options.append(DecisionOption(id: "cancel", kind: .cancel))
        }
        let isBuiltinVeilMCP = tool.hasPrefix("mcp__veil__veil_")

        if tool == "Bash" {
            let cmd = input["command"]?.string ?? input["cmd"]?.string ?? input["script"]?.string
            return AgentRequest(nativeID: id, kind: .commandApproval, nativeItemID: itemID,
                                command: cmd, cwd: workspace, reason: cleanReason,
                                options: options, autoApproveAfterGuardrails: true,
                                builtinVeilMCP: isBuiltinVeilMCP)
        }
        if ["Edit", "Write", "NotebookEdit", "MultiEdit"].contains(tool) {
            let path = input["file_path"]?.string ?? input["notebook_path"]?.string
                ?? input["path"]?.string ?? request["blocked_path"]?.string
            let paths = path.map { [$0] } ?? []
            return AgentRequest(nativeID: id, kind: .fileChangeApproval, nativeItemID: itemID,
                                reason: cleanReason, paths: paths,
                                options: options, autoApproveAfterGuardrails: true,
                                builtinVeilMCP: isBuiltinVeilMCP)
        }
        if ["Read", "Glob", "Grep", "LS"].contains(tool) {
            let path = input["file_path"]?.string ?? input["path"]?.string ?? request["blocked_path"]?.string
            let paths = path.map { [$0] } ?? []
            return AgentRequest(nativeID: id, kind: .permissionApproval, nativeItemID: itemID,
                                reason: cleanReason, paths: paths,
                                options: options, autoApproveAfterGuardrails: true,
                                builtinVeilMCP: isBuiltinVeilMCP)
        }
        if tool == "AskUserQuestion" {
            let questions = askQuestions(input)
            if !questions.isEmpty {
                return AgentRequest(nativeID: id, kind: .question, nativeItemID: itemID,
                                    reason: cleanReason, questions: questions, autoApproveAfterGuardrails: false)
            }
        }
        if tool == "ExitPlanMode" {
            let planText = input["plan"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = (planText?.isEmpty == false ? planText : nil) ?? cleanReason
            return AgentRequest(nativeID: id, kind: .permissionApproval, nativeItemID: itemID,
                                reason: reason, options: options, autoApproveAfterGuardrails: false)
        }
        return AgentRequest(nativeID: id, kind: .permissionApproval, nativeItemID: itemID, reason: cleanReason,
                            options: options,
                            autoApproveAfterGuardrails: tool != "AskUserQuestion" && tool != "ExitPlanMode",
                            builtinVeilMCP: isBuiltinVeilMCP)
    }

    static func askQuestions(_ input: JSONValue) -> [QuestionRecord] {
        (input["questions"]?.array ?? []).compactMap { entry -> QuestionRecord? in
            guard let text = entry["question"]?.string ?? entry["text"]?.string, !text.isEmpty else { return nil }
            let header = entry["header"]?.string
            // Claude Code keys `updatedInput.answers` by the exact `question` string (never `header`).
            let id = entry["id"]?.string ?? text
            let options = (entry["options"]?.array ?? []).compactMap { option -> QuestionRecord.Option? in
                guard let label = option["label"]?.string ?? option.string, !label.isEmpty else { return nil }
                let recommended = option["recommended"]?.bool ?? option["isRecommended"]?.bool
                    ?? (label.localizedCaseInsensitiveContains("(recommended)") || label.contains("（推荐）"))
                let preview = option["preview"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                let baseDesc = option["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                let description: String? = switch (baseDesc?.isEmpty == false ? baseDesc : nil, preview?.isEmpty == false ? preview : nil) {
                case let (d?, p?): "\(d)\n\(p)"
                case let (d?, nil): d
                case let (nil, p?): p
                case (nil, nil): nil
                }
                return QuestionRecord.Option(label: label, description: description, recommended: recommended)
            }
            return QuestionRecord(id: id, header: header, text: text, options: options,
                                  allowOther: entry["allowOther"]?.bool ?? entry["isOther"]?.bool ?? true,
                                  secret: entry["secret"]?.bool ?? entry["isSecret"]?.bool ?? false,
                                  multiSelect: entry["multiSelect"]?.bool ?? entry["isMultiSelect"]?.bool ?? false,
                                  placeholder: entry["placeholder"]?.string)
        }
    }

    static func sessionPermissionUpdates(toolName: String, suggestions: [JSONValue]?) -> [JSONValue] {
        var updates: [JSONValue] = []
        for suggestion in suggestions ?? [] {
            guard var obj = suggestion.object else { continue }
            if obj["type"]?.string == "setMode" { continue }
            obj["destination"] = "session"
            updates.append(.object(obj))
        }
        if updates.isEmpty, !toolName.isEmpty {
            updates.append([
                "type": "addRules",
                "rules": [["toolName": .string(toolName)]],
                "behavior": "allow",
                "destination": "session",
            ])
        }
        return updates
    }

    static func elicitationRequest(id: String, request: JSONValue) -> AgentRequest? {
        guard request["mode"]?.string != "url" else { return nil }
        let server = request["server_name"]?.string ?? request["serverName"]?.string ?? "mcp"
        let message = request["message"]?.string
        let properties = request["requested_schema"]?["properties"]?.object
            ?? request["requestedSchema"]?["properties"]?.object
            ?? [:]
        var questions: [QuestionRecord] = []
        for key in properties.keys.sorted() {
            guard let prop = properties[key], prop.object != nil else { continue }
            let prompt = prop["title"]?.string ?? prop["description"]?.string ?? key
            var optionLabels = (prop["enum"]?.array ?? []).compactMap(\.string)
            if optionLabels.isEmpty, let oneOf = prop["oneOf"]?.array {
                optionLabels = oneOf.compactMap { $0["title"]?.string ?? $0["const"]?.string }
            }
            if optionLabels.isEmpty, prop["type"]?.string == "boolean" {
                optionLabels = ["true", "false"]
            }
            questions.append(QuestionRecord(
                id: key,
                header: key,
                text: prompt,
                options: optionLabels.map { QuestionRecord.Option(label: $0) },
                allowOther: optionLabels.isEmpty
            ))
        }
        if questions.isEmpty {
            return AgentRequest(
                nativeID: id,
                kind: .mcpElicitation,
                reason: message ?? server,
                options: [DecisionOption(id: "accept", kind: .accept), DecisionOption(id: "decline", kind: .decline),
                          DecisionOption(id: "cancel", kind: .cancel)],
                sourceLabel: server,
                autoApproveAfterGuardrails: false
            )
        }
        return AgentRequest(
            nativeID: id,
            kind: .mcpElicitation,
            reason: message ?? server,
            options: [DecisionOption(id: "accept", kind: .accept), DecisionOption(id: "decline", kind: .decline),
                      DecisionOption(id: "cancel", kind: .cancel)],
            questions: questions,
            sourceLabel: server,
            autoApproveAfterGuardrails: false
        )
    }

    static func encodedElicitationValue(_ values: [String], schema: JSONValue?) -> JSONValue? {
        guard !values.isEmpty else { return nil }
        let type = schema?["type"]?.string?.lowercased()
        switch type {
        case "boolean":
            guard let first = values.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
            if first == "true" || first == "1" || first == "yes" { return .bool(true) }
            if first == "false" || first == "0" || first == "no" { return .bool(false) }
            return .string(values.first ?? "")
        case "integer":
            if let first = values.first?.trimmingCharacters(in: .whitespacesAndNewlines), let i = Int64(first) {
                return .int(i)
            }
            return .string(values.first ?? "")
        case "number":
            if let first = values.first?.trimmingCharacters(in: .whitespacesAndNewlines), let d = Double(first), d.isFinite {
                return .double(d)
            }
            return .string(values.first ?? "")
        case "array":
            let itemSchema = schema?["items"]
            return .array(values.compactMap { encodedElicitationValue([$0], schema: itemSchema) ?? .string($0) })
        default:
            return values.first.map(JSONValue.string)
        }
    }

    static func mcpServerName(from toolName: String) -> String? {
        if toolName.hasPrefix("mcp__claude_ai_") {
            let rest = toolName.dropFirst("mcp__claude_ai_".count)
            return rest.split(separator: "__", maxSplits: 1).first.map(String.init)
        }
        if toolName.hasPrefix("mcp__") {
            let rest = toolName.dropFirst("mcp__".count)
            return rest.split(separator: "__", maxSplits: 1).first.map(String.init)
        }
        return nil
    }

    static func toolItem(id: String, block: JSONValue, status: ItemStatus, meta: JSONValue? = nil) -> AgentItem {
        let tool = block["name"]?.string ?? "tool"
        let input = block["input"] ?? .object([:])
        if tool == "Bash" {
            let cmd = input["command"]?.string ?? input["cmd"]?.string ?? input["script"]?.string ?? ""
            return AgentItem(nativeID: id, kind: .command, status: status, command: CommandDetails(command: cmd))
        }
        if ["Edit", "Write", "NotebookEdit", "MultiEdit"].contains(tool) {
            let path = input["file_path"]?.string ?? input["notebook_path"]?.string
                ?? input["path"]?.string ?? input["filename"]?.string ?? input["fileName"]?.string ?? ""
            return AgentItem(nativeID: id, kind: .fileChange, status: status, fileChanges: [FileChangeRecord(path: path, kind: .modify)])
        }
        if tool == "WebSearch" || tool == "WebFetch" || tool == "web_search" || tool == "web_fetch" {
            let text = input["query"]?.string ?? input["url"]?.string ?? summarize(input)
            return AgentItem(nativeID: id, kind: .webSearch, status: status, text: text)
        }
        let server = meta?["server_display_name"]?.string ?? mcpServerName(from: tool)
        return AgentItem(nativeID: id, kind: .toolCall, status: status,
                         toolCall: ToolCallDetails(server: server, tool: tool, argumentsSummary: summarize(input)))
    }

    static func todoPlan(_ input: JSONValue) -> PlanDetails? {
        guard let todos = input["todos"]?.array else { return nil }
        let steps = todos.compactMap { entry -> PlanDetails.Step? in
            guard let text = (entry["content"]?.string ?? entry["activeForm"]?.string)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            let status: PlanStepStatus = switch entry["status"]?.string {
            case "completed": .completed
            case "in_progress": .inProgress
            default: .pending
            }
            return PlanDetails.Step(text: text, status: status)
        }
        return PlanDetails(steps: steps)
    }

    static func fullResultText(_ value: JSONValue?) -> String? {
        if let text = value?.string { return text }
        guard let array = value?.array else { return nil }
        let text = array.compactMap { $0["text"]?.string }.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    static func fullStructuredResult(_ value: JSONValue?) -> String? {
        guard let value, !value.isNull else { return nil }
        let stdout = value["stdout"]?.string
        let stderr = value["stderr"]?.string
        if stdout != nil || stderr != nil {
            let out = stdout ?? ""
            let err = stderr ?? ""
            if out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return err.isEmpty ? out : err
            }
            if err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return out
            }
            return out.hasSuffix("\n") ? out + err : out + "\n" + err
        }
        if let type = value["type"]?.string, let path = value["filePath"]?.string { return "\(type): \(path)" }
        return nil
    }

    static func stripSubagentWrappers(_ raw: String) -> String {
        var text = raw.replacingOccurrences(
            of: #"<tools-used-before-summary>[\s\S]*?</tools-used-before-summary>\s*"#,
            with: "",
            options: .regularExpression
        )
        if text.hasPrefix("[Subagent hand-back]") {
            text = String(text.dropFirst("[Subagent hand-back]".count))
                .replacingOccurrences(of: #"(?m)^ {2}"#, with: "", options: .regularExpression)
        }
        text = text.replacingOccurrences(
            of: #"\s*agentId:\s*[^\s(]+\s*\(use SendMessage[^\)]*\)\s*"#,
            with: "\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"\s*<usage>[\s\S]*?</usage>\s*"#,
            with: "",
            options: .regularExpression
        )
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isAsyncSubagentAck(result: JSONValue?, fullText: String?) -> Bool {
        if result?["status"] == "async_launched" || result?["isAsync"]?.bool == true { return true }
        guard let fullText else { return false }
        let stripped = stripSubagentWrappers(fullText)
        return stripped.hasPrefix("Async agent launched successfully.")
    }

    static func resultText(_ value: JSONValue?) -> String? {
        fullResultText(value).map { String($0.prefix(1000)) }
    }

    static func structuredResultSummary(_ value: JSONValue?) -> String? {
        fullStructuredResult(value).map { String($0.prefix(1000)) }
    }

    static func fileChange(path fallbackPath: String?, result: JSONValue?) -> FileChangeRecord {
        let path = result?["filePath"]?.string ?? fallbackPath ?? ""
        let type = result?["type"]?.string
        var kind: FileChangeKind = .modify
        if type == "create" { kind = .add }
        var additions: Int?
        var deletions: Int?
        if let patch = result?["structuredPatch"]?.array, !patch.isEmpty {
            var adds = 0
            var dels = 0
            for hunk in patch {
                if let lines = hunk["lines"]?.array {
                    for entry in lines {
                        guard let line = entry.string else { continue }
                        if line.hasPrefix("+"), !line.hasPrefix("+++") { adds += 1 }
                        else if line.hasPrefix("-"), !line.hasPrefix("---") { dels += 1 }
                    }
                } else {
                    adds += hunk["newLines"]?.array?.count ?? Int(hunk["newLines"]?.int ?? 0)
                    dels += hunk["oldLines"]?.array?.count ?? Int(hunk["oldLines"]?.int ?? 0)
                }
            }
            additions = adds
            deletions = dels
        } else if type == "create", let content = result?["content"]?.string {
            if content.isEmpty {
                additions = 0
                deletions = 0
            } else {
                var lines = content.split(separator: "\n", omittingEmptySubsequences: false)
                if lines.last?.isEmpty == true { lines.removeLast() }
                additions = lines.count
                deletions = 0
            }
        } else if result?["structuredPatch"]?.array != nil {
            additions = 0
            deletions = 0
        }
        return FileChangeRecord(path: path, kind: kind, additions: additions, deletions: deletions)
    }

    static func context(_ frame: JSONValue) -> ContextUsage? {
        if let report = frame["context_usage"], let used = report["total_tokens"]?.tokenCount {
            return ContextUsage(usedTokens: used, windowTokens: report["raw_max_tokens"]?.tokenCount)
        }
        // Local commands can emit synthetic zero-usage assistant messages.
        guard frame["isSynthetic"]?.bool != true, frame["message"]?["model"] != "<synthetic>" else { return nil }
        return ContextUsage.response(frame["message"]?["usage"])
    }

    static func contextSummary(_ reply: JSONValue) -> ContextUsage? {
        guard let used = reply["totalTokens"]?.tokenCount, let window = reply["rawMaxTokens"]?.tokenCount, window > 0 else { return nil }
        let threshold = reply["isAutoCompactEnabled"]?.bool == true ? reply["autoCompactThreshold"]?.tokenCount : nil
        return ContextUsage(usedTokens: used, windowTokens: window, autoCompactTokens: threshold)
    }

    static func modelUsageWindow(_ modelUsage: JSONValue?, preferredModel: String?) -> UInt64? {
        guard let obj = modelUsage?.object, !obj.isEmpty else { return nil }
        if let preferred = preferredModel?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            let bare = preferred.hasSuffix("[1m]") ? String(preferred.dropLast("[1m]".count)) : preferred
            if let window = obj[preferred]?["contextWindow"]?.tokenCount ?? obj[bare]?["contextWindow"]?.tokenCount, window > 0 {
                return window
            }
        }
        if obj.count == 1, let only = obj.values.first?["contextWindow"]?.tokenCount, only > 0 {
            return only
        }
        return nil
    }

    static func usage(_ value: JSONValue?) -> Usage? {
        guard let value, value.object != nil else { return nil }
        let uncached = value["input_tokens"]?.tokenCount
        let cacheRead = value["cache_read_input_tokens"]?.tokenCount
        let cacheCreation = value["cache_creation_input_tokens"]?.tokenCount
        let output = value["output_tokens"]?.tokenCount
        guard uncached != nil || cacheRead != nil || cacheCreation != nil || output != nil else { return nil }
        let totalInput = (uncached ?? 0) + (cacheRead ?? 0) + (cacheCreation ?? 0)
        let outCount = output ?? 0
        let thinking = value["output_tokens_details"]?["thinking_tokens"]?.tokenCount ?? 0
        return Usage(
            inputTokens: totalInput,
            cachedInputTokens: cacheRead ?? 0,
            outputTokens: outCount,
            reasoningTokens: min(outCount, thinking)
        )
    }

    static func resultOutcome(_ frame: JSONValue, instance: InstanceID, model: String?,
                              rateLimitResetAt: Date?, blockedAssistantError: String?) -> TurnOutcome {
        let subtype = frame["subtype"]?.string ?? "success"
        let terminalReason = frame["terminal_reason"]?.string
        let apiStatus = frame["api_error_status"]?.int
        let isError = frame["is_error"]?.bool == true
        let errorLines = (frame["errors"]?.array ?? []).compactMap(\.string)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[ede_diagnostic]") }
        let errorDetail = errorLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let resultStr = frame["result"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reasonText = (!errorDetail.isEmpty ? errorDetail : nil)
            ?? (resultStr?.isEmpty == false ? resultStr : nil)
            ?? terminalReason
            ?? subtype

        if terminalReason == "aborted_streaming" || terminalReason == "aborted_tools" || subtype == "interrupted" {
            return .interrupted
        }
        if subtype != "success" && (reasonText.localizedCaseInsensitiveContains("interrupt")
                                    || reasonText.localizedCaseInsensitiveContains("cancel")) {
            return .interrupted
        }
        if apiStatus == 429 || terminalReason == "blocking_limit" || blockedAssistantError == "rate_limit" {
            return .limited(resetAt: rateLimitResetAt ?? parseResetDuration(from: reasonText))
        }
        if blockedAssistantError == "authentication_failed" {
            return .failed(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "claude"],
                                       recovery: [.runSetup(instance: instance, driver: "claude")]))
        }
        if terminalReason == "model_error" {
            return .failed(DomainError(VPErrorCode.providerModelUnavailable, ["driver": "claude", "model": model ?? ""]))
        }
        let fatalTerminalReasons: Set<String> = [
            "api_error", "prompt_too_long", "budget_exhausted", "image_error", "malformed_tool_use_exhausted",
            "structured_output_retry_exhausted", "tool_deferred_unavailable", "turn_setup_failed", "rapid_refill_breaker",
        ]
        if isError || subtype != "success" || apiStatus == 529
            || (terminalReason.map { fatalTerminalReasons.contains($0) } == true) {
            return .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": "claude", "reason": reasonText]))
        }
        return .completed
    }

    private static func parseResetDuration(from text: String) -> Date? {
        let pattern = #"reset\s+after\s+(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func num(_ idx: Int) -> TimeInterval {
            let r = match.range(at: idx)
            guard r.location != NSNotFound, let sr = Range(r, in: text), let v = Double(text[sr]) else { return 0 }
            return v
        }
        let total = num(1) * 3600 + num(2) * 60 + num(3)
        return total > 0 ? Date().addingTimeInterval(total) : nil
    }

    static func summarize(_ value: JSONValue) -> String? {
        guard let data = try? value.compacted.serialized(), var text = String(data: data, encoding: .utf8) else { return nil }
        if text.count > 300 { text = String(text.prefix(300)) + "…" }
        return text
    }
}
