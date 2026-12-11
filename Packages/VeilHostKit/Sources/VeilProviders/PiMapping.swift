import Foundation
import VeilEngine
import VeilProtocol

/// Pure translation between Pi's headless JSONL RPC protocol (`pi --mode rpc`)
/// and Veil's agent vocabulary.
enum PiMapping {
    static let extendedThinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    /// Mirrors `@earendil-works/pi-ai` `getSupportedThinkingLevels(model)`:
    /// non-reasoning models return empty so the picker hides effort options.
    static func thinkingLevels(for model: JSONValue) -> [String] {
        guard model["reasoning"]?.bool == true else { return [] }
        let map = model["thinkingLevelMap"]
        return extendedThinkingLevels.filter { level in
            let mapped = map?[level]
            if mapped?.isNull == true { return false }
            if level == "xhigh" || level == "max" {
                return mapped != nil && mapped?.isNull != true
            }
            return true
        }
    }

    /// Mirrors `@earendil-works/pi-ai` `clampThinkingLevel(model, level)`.
    static func clampThinkingLevel(_ level: String, available: [String]) -> String? {
        guard !available.isEmpty else { return nil }
        if available.contains(level) { return level }
        guard let requestedIndex = extendedThinkingLevels.firstIndex(of: level) else {
            return nil
        }
        for index in requestedIndex..<extendedThinkingLevels.count {
            let candidate = extendedThinkingLevels[index]
            if available.contains(candidate) { return candidate }
        }
        for index in stride(from: requestedIndex - 1, through: 0, by: -1) {
            let candidate = extendedThinkingLevels[index]
            if available.contains(candidate) { return candidate }
        }
        return available.first
    }

    static func splitModelID(_ id: String, catalog: [ModelInfo] = []) -> (provider: String, modelID: String)? {
        if let match = catalog.first(where: { $0.id == id }),
           let provider = match.providerID, !provider.isEmpty,
           id.hasPrefix(provider + "/") {
            let modelID = String(id.dropFirst(provider.count + 1))
            if !modelID.isEmpty { return (provider, modelID) }
        }
        guard let slash = id.firstIndex(of: "/") else { return nil }
        let provider = String(id[..<slash])
        let modelID = String(id[id.index(after: slash)...])
        guard !provider.isEmpty, !modelID.isEmpty else { return nil }
        return (provider, modelID)
    }

    static func activeModelID(from state: JSONValue?) -> String? {
        guard let model = state?["model"],
              let provider = model["provider"]?.string, !provider.isEmpty, provider != "unknown",
              let id = model["id"]?.string, !id.isEmpty, id != "unknown" else {
            return nil
        }
        return "\(provider)/\(id)"
    }

    static func models(from response: JSONValue, state: JSONValue?) -> [ModelInfo] {
        let activeID = activeModelID(from: state)
        let activeThinking = state?["thinkingLevel"]?.string
        var result: [ModelInfo] = []
        var seen = Set<String>()
        for entry in response["models"]?.array ?? [] {
            if let type = entry["type"]?.string, type != "chat" { continue }
            guard let provider = entry["provider"]?.string, !provider.isEmpty, provider != "unknown",
                  let modelID = entry["id"]?.string, !modelID.isEmpty, modelID != "unknown" else {
                continue
            }
            let compositeID = "\(provider)/\(modelID)"
            guard seen.insert(compositeID).inserted else { continue }
            let rawName = entry["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName?.isEmpty == false ? rawName : nil) ?? modelID
            let isDefault = compositeID == activeID
            let efforts = thinkingLevels(for: entry)
            let targetDefault = isDefault ? activeThinking : nil
            let defaultEffort = (efforts.isEmpty || targetDefault == nil) ? nil : clampThinkingLevel(targetDefault!, available: efforts)
            var info = ModelInfo(id: compositeID, displayName: "\(name) · \(provider)", isDefault: isDefault,
                                 efforts: efforts, defaultEffort: defaultEffort,
                                 providerID: provider, providerName: provider)
            info.effortOptionsKnown = true
            result.append(info)
        }
        return result
    }

    static func contextWindows(from response: JSONValue) -> [String: UInt64] {
        var windows: [String: UInt64] = [:]
        for entry in response["models"]?.array ?? [] {
            guard let provider = entry["provider"]?.string, !provider.isEmpty, provider != "unknown",
                  let modelID = entry["id"]?.string, !modelID.isEmpty, modelID != "unknown",
                  let window = entry["contextWindow"]?.tokenCount, window > 0 else {
                continue
            }
            windows["\(provider)/\(modelID)"] = window
        }
        return windows
    }

    static func promptText(_ inputs: [TurnInput]) -> String {
        var parts = inputs.map(\.text).filter { !$0.isEmpty }
        let files = inputs.flatMap(\.attachments).compactMap { attachment -> String? in
            guard !attachment.isImage, let path = attachment.path, !path.isEmpty else { return nil }
            return "[Attachment: \(attachment.fileName) (\(path))]"
        }
        parts.append(contentsOf: files)
        return parts.joined(separator: "\n\n")
    }

    static func sniffImageMIMEType(_ data: Data, fallback: String) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return "image/png"
        }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 4, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 {
            return "image/gif"
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return "image/webp"
        }
        return fallback.isEmpty ? "image/png" : fallback
    }

    static func images(_ inputs: [TurnInput]) -> [JSONValue] {
        inputs.flatMap(\.attachments).compactMap { attachment -> JSONValue? in
            guard attachment.isImage, let path = attachment.path, !path.isEmpty,
                  let data = try? IsolatedStorage.readRegularFile(URL(fileURLWithPath: path), maxBytes: 6 * 1024 * 1024),
                  !data.isEmpty else {
                return nil
            }
            let mimeType = sniffImageMIMEType(data, fallback: attachment.mediaType)
            return ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)]
        }
    }

    static func parseCompactCommand(_ text: String) -> (isCompact: Bool, customInstructions: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/compact") else { return (false, nil) }
        let suffix = trimmed.dropFirst("/compact".count)
        if suffix.isEmpty { return (true, nil) }
        guard suffix.first?.isWhitespace == true else { return (false, nil) }
        let instructions = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, instructions.isEmpty ? nil : instructions)
    }

    static func parseMCPToolName(_ name: String) -> (server: String?, tool: String) {
        guard name.hasPrefix("mcp__") else { return (nil, name) }
        let rest = name.dropFirst(5)
        guard let separator = rest.range(of: "__") else { return (nil, name) }
        let server = String(rest[..<separator.lowerBound])
        let tool = String(rest[separator.upperBound...])
        guard !server.isEmpty, !tool.isEmpty else { return (nil, name) }
        return (server, tool)
    }

    static func resultText(_ result: JSONValue?) -> String? {
        guard let result, !result.isNull else { return nil }
        if let text = result.string { return text }
        if let contentString = result["content"]?.string { return contentString }
        let parts = (result["content"]?.array ?? []).compactMap { block -> String? in
            if block["type"]?.string == "text", let text = block["text"]?.string { return text }
            if block["type"]?.string == "image" { return "[image]" }
            return nil
        }
        let joined = parts.joined()
        if !joined.isEmpty { return joined }
        if let structured = result["structuredContent"], !structured.isNull {
            return structured["result"]?.string ?? compactJSON(structured)
        }
        return nil
    }

    static func patchCounts(_ patch: String?) -> (additions: Int?, deletions: Int?) {
        guard let patch, !patch.isEmpty else { return (nil, nil) }
        var adds = 0
        var dels = 0
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+"), !line.hasPrefix("+++") {
                adds += 1
            } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                dels += 1
            }
        }
        return (adds, dels)
    }

    private static func toolFilePath(_ args: JSONValue?) -> String? {
        guard let raw = args?["path"]?.string ?? args?["file_path"]?.string, !raw.isEmpty else { return nil }
        return raw.hasPrefix("@") ? String(raw.dropFirst()) : raw
    }

    static func toolItem(toolCallID: String, toolName: String, args: JSONValue?, result: JSONValue?,
                         isError: Bool, completed: Bool, durationMs: Int64?, cwd: String? = nil,
                         aborted: Bool = false) -> AgentItem {
        let status: ItemStatus = !completed ? .inProgress : (aborted ? .interrupted : (isError ? .failed : .completed))
        let output = resultText(result)
        switch toolName {
        case "bash", "powershell":
            let command = args?["command"]?.string ?? ""
            let rawExit = result?["details"]?["exitCode"]?.int ?? result?["details"]?["code"]?.int
            let exitCode: Int32? = completed ? (rawExit.map(Int32.init(clamping:)) ?? (aborted ? nil : (isError ? 1 : 0))) : nil
            let details = CommandDetails(command: command, cwd: cwd,
                                         exitCode: exitCode,
                                         durationMillis: durationMs,
                                         outputSummary: output.map { summarize($0) },
                                         outputBytes: output.map { UInt64($0.utf8.count) })
            return AgentItem(nativeID: toolCallID, kind: .command, status: status, command: details,
                             commandFullOutput: completed ? output : nil)
        case "write":
            var changes: [FileChangeRecord] = []
            if let path = toolFilePath(args), !path.isEmpty {
                changes = [FileChangeRecord(path: path, kind: .add)]
            }
            return AgentItem(nativeID: toolCallID, kind: .fileChange, status: status, fileChanges: changes)
        case "edit":
            var changes: [FileChangeRecord] = []
            if let path = toolFilePath(args), !path.isEmpty {
                let patch = result?["details"]?["patch"]?.string ?? result?["details"]?["diff"]?.string
                let counts = patchCounts(patch)
                changes = [FileChangeRecord(path: path, kind: .modify, additions: counts.additions, deletions: counts.deletions)]
            }
            return AgentItem(nativeID: toolCallID, kind: .fileChange, status: status, fileChanges: changes)
        default:
            let parsed = parseMCPToolName(toolName)
            let details = ToolCallDetails(server: parsed.server, tool: parsed.tool,
                                          argumentsSummary: args.flatMap(compactJSON),
                                          resultSummary: output.map { summarize($0, keep: 3) })
            return AgentItem(nativeID: toolCallID, kind: .toolCall, status: status, toolCall: details)
        }
    }

    static func usage(_ value: JSONValue?) -> Usage? {
        guard let value, !value.isNull, let obj = value.object else { return nil }
        let keys = ["input", "cacheRead", "cacheWrite", "output", "reasoning", "totalTokens"]
        guard keys.contains(where: { obj[$0]?.tokenCount != nil }) else { return nil }
        let input = obj["input"]?.tokenCount ?? 0
        let cacheRead = obj["cacheRead"]?.tokenCount ?? 0
        let cacheWrite = obj["cacheWrite"]?.tokenCount ?? 0
        let output = obj["output"]?.tokenCount ?? 0
        let reasoning = obj["reasoning"]?.tokenCount ?? 0
        return Usage(inputTokens: input + cacheRead + cacheWrite, cachedInputTokens: cacheRead,
                     outputTokens: output, reasoningTokens: reasoning)
    }

    static func contextUsage(_ value: JSONValue?, window: UInt64?) -> ContextUsage? {
        guard let value, !value.isNull else { return nil }
        let used: UInt64
        if let total = value["totalTokens"]?.tokenCount {
            used = total
        } else {
            let input = value["input"]?.tokenCount ?? 0
            let cacheRead = value["cacheRead"]?.tokenCount ?? 0
            let cacheWrite = value["cacheWrite"]?.tokenCount ?? 0
            let output = value["output"]?.tokenCount ?? 0
            used = input + cacheRead + cacheWrite + output
        }
        guard used > 0 else { return nil }
        let normalizedWindow = window.flatMap { $0 > 0 ? $0 : nil }
        return ContextUsage(usedTokens: used, windowTokens: normalizedWindow)
    }

    static func outcome(errorMessage: String?, aborted: Bool, instance: InstanceID, model: String?) -> TurnOutcome {
        if aborted { return .interrupted }
        guard let errorMessage, !errorMessage.isEmpty else { return .completed }
        let lower = errorMessage.lowercased()
        if lower.contains("no api key") || lower.contains("no model selected")
            || lower.contains("401") || lower.contains("403")
            || lower.contains("unauthorized") || lower.contains("authentication")
            || lower.contains("credentials") {
            return .failed(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "pi", "need": "model_provider"],
                                       recovery: [.runSetup(instance: instance, driver: "pi")]))
        }
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests")
            || lower.contains("quota") || lower.contains("overloaded") {
            return .limited(resetAt: nil)
        }
        if lower.contains("404") || lower.contains("model not found") || lower.contains("unknown model") {
            return .failed(DomainError(VPErrorCode.providerModelUnavailable, ["driver": "pi", "model": model ?? ""]))
        }
        return .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": "pi", "reason": errorMessage]))
    }

    static func mcpServerConfig(_ server: SessionMCPServer) -> JSONValue {
        var object = server.config(format: .standard).object ?? [:]
        object["exposure"] = "direct"
        if server.name == McpEndpoint.serverName || server.hostEndpoint != nil {
            object["timeout"] = 180
        }
        return .object(object)
    }

    static func extensionUIRequest(id: String, frame: JSONValue) -> AgentRequest? {
        guard let method = frame["method"]?.string else { return nil }
        let title = frame["title"]?.string
        switch method {
        case "confirm":
            let message = frame["message"]?.string
            let reason = [title, message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            return AgentRequest(nativeID: id, kind: .permissionApproval,
                                reason: reason.isEmpty ? "confirm" : reason,
                                options: [DecisionOption(id: "confirm", kind: .accept),
                                          DecisionOption(id: "cancel", kind: .decline)])
        case "select":
            let choices = (frame["options"]?.array ?? []).compactMap(\.string)
            let options = choices.map { label in
                QuestionRecord.Option(label: label,
                                      recommended: label.localizedCaseInsensitiveContains("(recommended)") || label.contains("（推荐）"))
            }
            let prompt = title?.isEmpty == false ? title! : "Select"
            return AgentRequest(nativeID: id, kind: .question, reason: title,
                                questions: [QuestionRecord(id: "selection", header: title, text: prompt,
                                                           options: options, allowOther: false, secret: false)])
        case "input", "editor":
            let prefill = frame["prefill"]?.string
            let placeholder = frame["placeholder"]?.string
            let prompt = title?.isEmpty == false ? title! : "Input"
            return AgentRequest(nativeID: id, kind: .question, reason: placeholder ?? prefill,
                                questions: [QuestionRecord(id: "input", header: title, text: prompt,
                                                           options: [], allowOther: true, secret: false,
                                                           multiline: method == "editor",
                                                           prefill: prefill,
                                                           placeholder: placeholder)])
        default:
            return nil
        }
    }

    static func extensionUIResponse(id: String, method: String, decision: RequestDecision) -> JSONValue {
        switch method {
        case "confirm":
            switch decision.kind {
            case .accept, .acceptForSession, .answer:
                return ["type": "extension_ui_response", "id": .string(id), "confirmed": true]
            case .decline, .declineForSession:
                return ["type": "extension_ui_response", "id": .string(id), "confirmed": false]
            case .cancel:
                return ["type": "extension_ui_response", "id": .string(id), "cancelled": true]
            }
        case "select", "input", "editor":
            switch decision.kind {
            case .decline, .declineForSession, .cancel:
                return ["type": "extension_ui_response", "id": .string(id), "cancelled": true]
            case .accept, .acceptForSession, .answer:
                let value = decision.answers.first?.values.first ?? decision.feedback ?? ""
                if method == "select", value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return ["type": "extension_ui_response", "id": .string(id), "cancelled": true]
                }
                return ["type": "extension_ui_response", "id": .string(id), "value": .string(value)]
            }
        default:
            return ["type": "extension_ui_response", "id": .string(id), "cancelled": true]
        }
    }

    static func listModelsHasCatalog(_ stdout: String) -> Bool {
        if stdout.contains("No models available") { return false }
        let lines = stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let headerIndex = lines.firstIndex(where: { line in
            let cols = line.split(whereSeparator: \.isWhitespace)
            return cols.count >= 2 && cols[0] == "provider" && cols[1] == "model"
        }) else {
            return false
        }
        return lines.count > headerIndex + 1
    }

    static func summarize(_ output: String, keep: Int = 5) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > keep * 2 + 1 else { return String(output.prefix(4000)) }
        return (lines.prefix(keep) + ["…"] + lines.suffix(keep)).joined(separator: "\n")
    }

    static func compactJSON(_ value: JSONValue) -> String? {
        guard !value.isNull, let data = try? value.serialized() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.count > 400 ? String(text.prefix(399)) + "…" : text
    }

    /// Note: `PiConnection` resolves `command()` with `frame["data"]` directly,
    /// so `reply` here is already `data` (or an object containing `"commands"`).
    static func slashCommands(from reply: JSONValue?) -> [SlashCommandInfo] {
        let entries = reply?["commands"]?.array ?? reply?["data"]?["commands"]?.array ?? []
        var commands: [SlashCommandInfo] = []
        var seen: Set<String> = []
        for entry in entries {
            guard let rawName = entry["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            let name = rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            let rawDesc = entry["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let description = rawDesc.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
            let kind: SlashCommandInfo.Kind = entry["source"]?.string == "skill" ? .skill : .command
            commands.append(SlashCommandInfo(name: name, description: description, kind: kind))
        }
        return commands
    }
}
