import Foundation
import os
import VeilEngine
import VeilProtocol

/// Pure translation between OpenCode's HTTP/SSE protocol (`opencode serve`)
/// and Veil's agent vocabulary.
enum OpenCodeMapping {
    private static let effortOrder = ["minimal", "low", "medium", "high", "xhigh", "max"]
    private static let messageIDClock = OSAllocatedUnfairLock(initialState: (epochMillis: Int64(-1), counter: Int64(0)))
    private static let idAlphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    private static let alwaysAllowedPermissions = [
        "question", "read", "glob", "grep", "lsp", "todowrite", "task", "skill",
    ]
    private static let restrictedPermissions = [
        "bash", "edit", "webfetch", "websearch", "codesearch", "external_directory", "doom_loop",
    ]
    private static let nativeFilePartMaxBytes: UInt64 = 20 * 1024 * 1024
    private static let nativeImageMIMEs: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp",
    ]

    static func parseModelSlug(_ slug: String?) -> (providerID: String, modelID: String)? {
        guard let slug else { return nil }
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.firstIndex(of: "/") else { return nil }
        let providerID = String(trimmed[..<slash])
        let modelID = String(trimmed[trimmed.index(after: slash)...])
        guard !providerID.isEmpty, !modelID.isEmpty else { return nil }
        return (providerID, modelID)
    }

    /// Generates an OpenCode-compatible ascending `msg_...` identifier (`^msg`).
    static func makeMessageID() -> String {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let (epochMillis, counter) = messageIDClock.withLock { state -> (Int64, Int64) in
            let nextCounter = state.epochMillis == nowMs ? state.counter + 1 : 1
            state = (nowMs, nextCounter)
            return state
        }
        let encoded = UInt64(truncatingIfNeeded: epochMillis) &* 0x1000 &+ UInt64(truncatingIfNeeded: counter)
        let mask48 = UInt64((1 << 48) - 1)
        let hexPrefix = String(format: "%012llx", encoded & mask48)
        let randomTail = String((0..<28).map { _ in idAlphabet[Int.random(in: 0..<idAlphabet.count)] })
        return "msg_\(hexPrefix)\(randomTail)"
    }

    // MARK: - Permissions

    /// Declarative OpenCode permission rules for Veil's runtime modes.
    static func permissionRules(for mode: RuntimeMode) -> [JSONValue] {
        if mode == .fullAccess {
            return [
                ["permission": "*", "pattern": "*", "action": "allow"],
                ["permission": "external_directory", "pattern": "*", "action": "allow"],
            ]
        }

        // Seed denies before overrides so subagents inherit denials across any setup gap.
        var rules: [JSONValue] = [
            ["permission": "*", "pattern": "*", "action": "deny"],
        ]
        for permission in restrictedPermissions {
            rules.append(["permission": .string(permission), "pattern": "*", "action": "deny"])
        }

        rules.append(["permission": "*", "pattern": "*", "action": "ask"])
        for permission in restrictedPermissions {
            rules.append(["permission": .string(permission), "pattern": "*", "action": "ask"])
        }

        for permission in alwaysAllowedPermissions {
            rules.append(["permission": .string(permission), "pattern": "*", "action": "allow"])
        }

        rules.append(["permission": "read", "pattern": "*.env", "action": "ask"])
        rules.append(["permission": "read", "pattern": "*.env.*", "action": "ask"])
        rules.append(["permission": "read", "pattern": "*.env.example", "action": "allow"])

        if mode == .autoAcceptEdits {
            rules.append(["permission": "edit", "pattern": "*", "action": "allow"])
        }

        return rules
    }

    static func permissionRequestKind(permission: String, toolName: String?) -> RequestKind {
        let normalized = permission.lowercased()
        let normalizedTool = toolName?.lowercased() ?? ""
        if ["edit", "write", "patch", "apply_patch"].contains(normalized) ||
            ["edit", "write", "patch", "apply_patch"].contains(normalizedTool) {
            return .fileChangeApproval
        }
        if ["bash", "shell"].contains(normalized) || ["bash", "shell"].contains(normalizedTool) {
            return .commandApproval
        }
        return .permissionApproval
    }

    static func permissionRequest(from payload: JSONValue, toolName: String? = nil) -> AgentRequest? {
        guard let id = payload["id"]?.string, !id.isEmpty,
              let permission = payload["permission"]?.string, !permission.isEmpty else {
            return nil
        }
        let kind = permissionRequestKind(permission: permission, toolName: toolName)
        let patterns = (payload["patterns"]?.array ?? []).compactMap(\.string).filter { !$0.isEmpty }
        let metadata = payload["metadata"]
        let callID = payload["tool"]?["callID"]?.string
        let command: String? = kind == .commandApproval
            ? (metadata?["command"]?.string ?? metadata?["cmd"]?.string ?? patterns.first)
            : nil
        var paths = patterns
        if let filePath = metadata?["filepath"]?.string ?? metadata?["filePath"]?.string ?? metadata?["path"]?.string,
           !filePath.isEmpty, !paths.contains(filePath) {
            paths.insert(filePath, at: 0)
        }
        let reason: String? = switch kind {
        case .commandApproval: command ?? permission
        case .fileChangeApproval: paths.first ?? permission
        default: patterns.isEmpty ? permission : "\(permission): \(patterns.joined(separator: ", "))"
        }
        let options = [
            DecisionOption(id: "once", kind: .accept),
            DecisionOption(id: "always", kind: .acceptForSession),
            DecisionOption(id: "reject", kind: .decline),
        ]
        return AgentRequest(
            nativeID: id,
            kind: kind,
            nativeItemID: callID,
            command: command,
            reason: reason,
            paths: paths,
            options: options
        )
    }

    static func permissionReply(decision: RequestDecision) -> JSONValue {
        let reply: String = switch decision.kind {
        case .accept, .answer: "once"
        case .acceptForSession: "always"
        case .decline, .declineForSession, .cancel: "reject"
        }
        var body: [String: JSONValue] = ["reply": .string(reply)]
        if reply == "reject", let feedback = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines),
           !feedback.isEmpty {
            body["message"] = .string(feedback)
        }
        return .object(body)
    }

    // MARK: - Questions

    static func questionID(index: Int, header: String) -> String {
        let slug = header.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacing(/[^a-z0-9_-]+/, with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "question-\(index)" : "question-\(index)-\(slug)"
    }

    static func questionRequest(from payload: JSONValue) -> (request: AgentRequest, questionIDs: [String])? {
        guard let id = payload["id"]?.string, !id.isEmpty,
              let rawQuestions = payload["questions"]?.array, !rawQuestions.isEmpty else {
            return nil
        }
        var records: [QuestionRecord] = []
        var ids: [String] = []
        for (index, raw) in rawQuestions.enumerated() {
            guard let text = raw["question"]?.string, !text.isEmpty else { continue }
            let header = raw["header"]?.string ?? ""
            let qID = questionID(index: index, header: header)
            let options = (raw["options"]?.array ?? []).compactMap { option -> QuestionRecord.Option? in
                guard let label = option["label"]?.string, !label.isEmpty else { return nil }
                let desc = option["description"]?.string
                return QuestionRecord.Option(
                    label: label,
                    description: desc?.isEmpty == false ? desc : nil,
                    recommended: label.localizedCaseInsensitiveContains("(recommended)") || label.contains("（推荐）")
                )
            }
            let allowOther = raw["custom"]?.bool ?? true
            let multiSelect = raw["multiple"]?.bool ?? false
            ids.append(qID)
            records.append(QuestionRecord(
                id: qID,
                header: header.isEmpty ? nil : header,
                text: text,
                options: options,
                allowOther: allowOther,
                multiSelect: multiSelect
            ))
        }
        guard !records.isEmpty else { return nil }
        let request = AgentRequest(
            nativeID: id,
            kind: .question,
            nativeItemID: payload["tool"]?["callID"]?.string,
            reason: records.first?.header ?? records.first?.text,
            questions: records
        )
        return (request, ids)
    }

    static func questionAnswers(questionIDs: [String], decision: RequestDecision) -> [[String]] {
        let byID = Dictionary(decision.answers.map { ($0.questionID, $0.values) }, uniquingKeysWith: { _, last in last })
        return questionIDs.map { qID in
            if let values = byID[qID] {
                return values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
            if questionIDs.count == 1,
               let feedback = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines),
               !feedback.isEmpty {
                return [feedback]
            }
            return []
        }
    }

    // MARK: - Model Catalog & Slash Commands

    private struct ReleaseEntry {
        var model: ModelInfo
        var providerID: String
        var modelID: String
        var family: String?
        var released: TimeInterval?
        var deprecated: Bool
        var price: String?
    }

    static func models(from providerJSON: JSONValue, configuredDefault: String? = nil) -> (models: [ModelInfo], contextWindows: [String: UInt64]) {
        let connected = Set((providerJSON["connected"]?.array ?? []).compactMap(\.string))
        let defaultsMap = providerJSON["default"]?.object ?? [:]
        var entries: [ReleaseEntry] = []
        var contextWindows: [String: UInt64] = [:]

        for provider in providerJSON["all"]?.array ?? [] {
            guard let providerID = provider["id"]?.string, !providerID.isEmpty,
                  connected.contains(providerID),
                  let modelsMap = provider["models"]?.object else {
                continue
            }
            let rawProviderName = provider["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let providerName = rawProviderName?.isEmpty == false ? rawProviderName : providerID

            for (_, rawModel) in modelsMap {
                guard let modelID = rawModel["id"]?.string, !modelID.isEmpty else { continue }
                let rawName = rawModel["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayName = (rawName?.isEmpty == false ? rawName : nil) ?? modelID
                let slug = "\(providerID)/\(modelID)"

                let variantKeys = Array((rawModel["variants"]?.object ?? [:]).keys)
                let efforts = sortVariants(variantKeys)
                let defaultEffort = inferDefaultVariant(providerID: providerID, variants: efforts)
                var info = ModelInfo(
                    id: slug,
                    displayName: displayName,
                    isDefault: false,
                    efforts: efforts,
                    defaultEffort: defaultEffort,
                    hidden: false,
                    providerID: providerID,
                    providerName: providerName
                )
                info.effortOptionsKnown = true

                if let window = rawModel["limit"]?["input"]?.tokenCount ?? rawModel["limit"]?["context"]?.tokenCount,
                   window > 0 {
                    contextWindows[slug] = window
                }

                let price = costPrice(rawModel["cost"])
                entries.append(ReleaseEntry(
                    model: info,
                    providerID: providerID,
                    modelID: modelID,
                    family: rawModel["family"]?.string,
                    released: parseReleaseDate(rawModel["release_date"]?.string),
                    deprecated: rawModel["status"]?.string == "deprecated",
                    price: price
                ))
            }
        }

        var models = markLegacy(entries).sorted {
            let left = ($0.displayName ?? $0.id)
            let right = ($1.displayName ?? $1.id)
            let cmp = left.localizedCaseInsensitiveCompare(right)
            return cmp == .orderedSame ? $0.id < $1.id : cmp == .orderedAscending
        }

        if let configuredDefault, let idx = models.firstIndex(where: { $0.id == configuredDefault }) {
            models[idx].isDefault = true
        } else {
            let preferredProviders = ["opencode", "opencode-go"] + defaultsMap.keys.sorted()
            var marked = false
            for pid in preferredProviders where connected.contains(pid) {
                if let defaultModelID = defaultsMap[pid]?.string {
                    let slug = "\(pid)/\(defaultModelID)"
                    if let idx = models.firstIndex(where: { $0.id == slug && !$0.hidden }) {
                        models[idx].isDefault = true
                        marked = true
                        break
                    }
                }
            }
            if !marked, let idx = models.firstIndex(where: { !$0.hidden }) ?? models.indices.first {
                models[idx].isDefault = true
            }
        }

        return (models, contextWindows)
    }

    static func sortVariants(_ variants: [String]) -> [String] {
        variants.sorted { lhs, rhs in
            let leftIdx = effortOrder.firstIndex(of: lhs)
            let rightIdx = effortOrder.firstIndex(of: rhs)
            switch (leftIdx, rightIdx) {
            case let (l?, r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
        }
    }

    static func inferDefaultVariant(providerID: String, variants: [String]) -> String? {
        guard !variants.isEmpty else { return nil }
        if variants.count == 1 { return variants[0] }
        if providerID == "anthropic" || providerID.hasPrefix("google") {
            return variants.contains("high") ? "high" : nil
        }
        if providerID == "openai" || providerID == "opencode" || providerID == "opencode-go" {
            if variants.contains("medium") { return "medium" }
            if variants.contains("high") { return "high" }
        }
        return nil
    }

    static func releaseLine(_ id: String) -> String {
        id.lowercased()
            .split { $0 == "-" || $0 == "_" }
            .map { token -> String in
                let s = String(token)
                if s.wholeMatch(of: /^\d+(?:\.\d+)?[bm]$/) != nil { return s }
                return s.replacing(/[\d.]+/, with: "")
            }
            .joined()
    }

    private static func markLegacy(_ entries: [ReleaseEntry]) -> [ModelInfo] {
        var activeByFamily: [String: [(released: TimeInterval, line: String, price: String?)]] = [:]
        for entry in entries {
            guard !entry.deprecated,
                  let family = entry.family, !family.isEmpty,
                  let released = entry.released else {
                continue
            }
            let key = "\(entry.providerID)/\(family)"
            activeByFamily[key, default: []].append((released, releaseLine(entry.modelID), entry.price))
        }
        return entries.map { entry in
            var model = entry.model
            var superseded = false
            if let family = entry.family, !family.isEmpty, let released = entry.released {
                let key = "\(entry.providerID)/\(family)"
                let line = releaseLine(entry.modelID)
                superseded = (activeByFamily[key] ?? []).contains { other in
                    other.released > released && (other.line == line || (entry.price != nil && other.price == entry.price))
                }
            }
            if entry.deprecated || superseded {
                model.hidden = true
            }
            return model
        }
    }

    private static func costPrice(_ cost: JSONValue?) -> String? {
        guard let cost, !cost.isNull,
              let input = numericValue(cost["input"]),
              let output = numericValue(cost["output"]) else {
            return nil
        }
        return "\(input)/\(output)"
    }

    private static func numericValue(_ value: JSONValue?) -> Double? {
        switch value {
        case let .int(n): Double(n)
        case let .double(d) where d.isFinite: d
        default: nil
        }
    }

    private static func parseReleaseDate(_ raw: String?) -> TimeInterval? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let iso = try? Date(raw, strategy: .iso8601) {
            return iso.timeIntervalSince1970
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: raw)?.timeIntervalSince1970
    }

    static func slashCommands(from commandJSON: JSONValue) -> [SlashCommandInfo] {
        var result: [SlashCommandInfo] = []
        var seen: Set<String> = ["compact"]
        for entry in commandJSON.array ?? [] {
            if entry["source"]?.string == "skill" { continue }
            guard let rawName = entry["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty else {
                continue
            }
            let name = rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            let rawDesc = entry["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let description = rawDesc.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
            let hints = (entry["hints"]?.array ?? []).compactMap(\.string)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            result.append(SlashCommandInfo(
                name: name,
                description: description,
                inputHint: hints.isEmpty ? nil : hints,
                kind: .command
            ))
        }
        return result
    }

    // MARK: - Tool Items & Plan

    static func parseMCPToolName(_ name: String) -> (server: String?, tool: String) {
        if name.hasPrefix("veil_veil_") {
            return ("veil", String(name.dropFirst("veil_".count)))
        }
        if name.hasPrefix("veil_") {
            return ("veil", name)
        }
        guard name.hasPrefix("mcp__") else { return (nil, name) }
        let rest = name.dropFirst(5)
        guard let sep = rest.range(of: "__") else { return (nil, name) }
        let server = String(rest[..<sep.lowerBound])
        let tool = String(rest[sep.upperBound...])
        return (!server.isEmpty && !tool.isEmpty) ? (server, tool) : (nil, name)
    }

    static func commandLiveOutput(part: JSONValue) -> String? {
        guard let tool = part["tool"]?.string?.lowercased(),
              tool.contains("bash") || tool.contains("shell"),
              let state = part["state"] else {
            return nil
        }
        return state["metadata"]?["output"]?.string
    }

    static func toolItem(part: JSONValue, cwd: String) -> AgentItem? {
        guard let callID = part["callID"]?.string, !callID.isEmpty,
              let toolName = part["tool"]?.string, !toolName.isEmpty,
              let state = part["state"] else {
            return nil
        }
        let statusText = state["status"]?.string ?? "pending"
        let input = state["input"]
        let metadata = state["metadata"]
        let completedOutput = state["output"]?.string
        let errorText = state["error"]?.string

        let rawExit = metadata?["exit"]?.int ?? metadata?["exitCode"]?.int
        let normalized = toolName.lowercased()
        let isMCP = toolName.hasPrefix("mcp__") || toolName.hasPrefix("veil_")
        let isCommand = !isMCP && (normalized.contains("bash") || normalized.contains("shell"))
        let isFileChange = !isMCP && (normalized.contains("edit") || normalized.contains("write") || normalized.contains("patch")) && normalized != "todowrite"

        let itemStatus: ItemStatus = switch statusText {
        case "pending", "running": .inProgress
        case "completed": (isCommand && rawExit != nil && rawExit != 0) ? .failed : .completed
        case "error":
            (metadata?["interrupted"]?.bool == true ||
             errorText == "Tool execution aborted" ||
             (normalized == "task" && errorText == "Task cancelled")) ? .interrupted : .failed
        default: .inProgress
        }

        let outputText: String? = switch statusText {
        case "completed": completedOutput
        case "error": errorText
        case "running": metadata?["output"]?.string
        default: nil
        }

        if isCommand {
            let cmd = input?["command"]?.string ?? input?["cmd"]?.string ?? ProviderMapping.compactJSON(input ?? .null) ?? toolName
            let startMs = state["time"]?["start"]?.int
            let endMs = state["time"]?["end"]?.int
            let durationMs: Int64? = (startMs != nil && endMs != nil && endMs! >= startMs!) ? (endMs! - startMs!) : nil
            let exitCode = rawExit.map(Int32.init(clamping:)) ?? (itemStatus == .completed ? 0 : (itemStatus == .failed ? 1 : nil))
            let details = CommandDetails(
                command: cmd,
                cwd: cwd,
                exitCode: itemStatus == .inProgress ? nil : exitCode,
                durationMillis: durationMs,
                outputSummary: outputText.map { ProviderMapping.summarize($0) },
                outputBytes: outputText.map { UInt64($0.utf8.count) }
            )
            return AgentItem(
                nativeID: callID,
                kind: .command,
                status: itemStatus,
                command: details,
                commandFullOutput: (statusText == "completed" || statusText == "error") ? outputText : nil
            )
        }

        if isFileChange {
            var changes: [FileChangeRecord] = []
            if normalized == "apply_patch", let files = metadata?["files"]?.array {
                for file in files {
                    guard let path = file["filePath"]?.string, !path.isEmpty else { continue }
                    let op = file["type"]?.string?.lowercased()
                    let movePath = file["movePath"]?.string
                    let kind: FileChangeKind = switch op {
                    case "add": .add
                    case "delete": .delete
                    case "move": .move
                    default: .modify
                    }
                    changes.append(FileChangeRecord(
                        path: (movePath?.isEmpty == false ? movePath! : path),
                        kind: kind,
                        movedFrom: (movePath?.isEmpty == false ? path : nil)
                    ))
                }
            } else if let path = input?["filePath"]?.string ?? input?["path"]?.string ?? input?["file"]?.string, !path.isEmpty {
                let kind: FileChangeKind = normalized.contains("write") ? .add : .modify
                changes = [FileChangeRecord(path: path, kind: kind)]
            }
            return AgentItem(nativeID: callID, kind: .fileChange, status: itemStatus, fileChanges: changes)
        }

        if !isMCP && (normalized.contains("web") || normalized == "codesearch" || normalized == "code_search") {
            let query = input?["query"]?.string ?? input?["url"]?.string ?? input?["pattern"]?.string ?? toolName
            let details = ToolCallDetails(
                tool: toolName,
                argumentsSummary: query,
                resultSummary: outputText.map { ProviderMapping.summarize($0, keep: 3) }
            )
            return AgentItem(nativeID: callID, kind: .webSearch, status: itemStatus, text: query, toolCall: details)
        }

        let cleanedOutput = (normalized == "read" && outputText != nil) ? nativeReadOutput(outputText!) : outputText
        let parsed = parseMCPToolName(toolName)
        let details = ToolCallDetails(
            server: parsed.server,
            tool: parsed.tool,
            argumentsSummary: input.flatMap(ProviderMapping.compactJSON),
            resultSummary: cleanedOutput.map { ProviderMapping.summarize($0, keep: 3) }
        )
        return AgentItem(nativeID: callID, kind: .toolCall, status: itemStatus, toolCall: details)
    }

    static func nativeReadOutput(_ output: String) -> String {
        guard let header = output.firstMatch(of: /^<path>[^\r\n]+<\/path>\r?\n<type>(directory|file)<\/type>\r?\n/) else {
            return output
        }
        let kind = String(header.1)
        let body = String(output[header.range.upperBound...])
        let pattern = kind == "directory"
            ? /^<entries>\r?\n([\s\S]*?)\r?\n<\/entries>(?=\r?\n|$)/
            : /^<content>(?:\r?\n)?([\s\S]*?)\r?\n<\/content>(?=\r?\n|$)/
        guard let match = body.firstMatch(of: pattern) else { return output }
        return String(match.1) + String(body[match.range.upperBound...])
    }

    static func plan(from todos: JSONValue?) -> PlanDetails? {
        guard let list = todos?.array else { return nil }
        let steps = list.compactMap { entry -> PlanDetails.Step? in
            guard let text = entry["content"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                return nil
            }
            let status: PlanStepStatus = switch entry["status"]?.string {
            case "completed": .completed
            case "in_progress": .inProgress
            default: .pending
            }
            return PlanDetails.Step(text: text, status: status)
        }
        return PlanDetails(steps: steps)
    }

    // MARK: - Usage, Errors, Prompt Parts & MCP

    static func stepUsage(from part: JSONValue) -> Usage? {
        guard let tokens = part["tokens"] else { return nil }
        let input = tokens["input"]?.tokenCount ?? 0
        let cacheRead = tokens["cache"]?["read"]?.tokenCount ?? 0
        let cacheWrite = tokens["cache"]?["write"]?.tokenCount ?? 0
        let output = tokens["output"]?.tokenCount ?? 0
        let reasoning = tokens["reasoning"]?.tokenCount ?? 0
        return Usage(
            inputTokens: input + cacheRead + cacheWrite,
            cachedInputTokens: cacheRead,
            outputTokens: output + reasoning,
            reasoningTokens: reasoning
        )
    }

    static func contextUsage(from part: JSONValue, window: UInt64?) -> ContextUsage? {
        guard let tokens = part["tokens"] else { return nil }
        let input = tokens["input"]?.tokenCount ?? 0
        let cacheRead = tokens["cache"]?["read"]?.tokenCount ?? 0
        let cacheWrite = tokens["cache"]?["write"]?.tokenCount ?? 0
        let output = tokens["output"]?.tokenCount ?? 0
        let used = input + cacheRead + cacheWrite + output
        guard used > 0 else { return nil }
        let normalizedWindow = window.flatMap { $0 > 0 ? $0 : nil }
        return ContextUsage(usedTokens: used, windowTokens: normalizedWindow)
    }

    static func readableErrorMessage(message: String?, status: Int?, body: String?) -> String? {
        let text = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty, text.lowercased() != "<none>" {
            let bunFetchHint = "For more information, pass `verbose: true` in the second argument to fetch()"
            let cleaned = text.replacingOccurrences(of: bunFetchHint, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? text : cleaned
        }
        if let body, let titleMatch = body.firstMatch(of: /(?is)<title[^>]*>([^<]*)<\/title>/) {
            let title = String(titleMatch.1).replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                return status.map { "\(title) (HTTP \($0))." } ?? title
            }
        }
        if let status {
            return "The model provider failed the request (HTTP \(status))."
        }
        return text.isEmpty ? nil : "The model provider failed the request and did not include an error message."
    }

    static func turnOutcome(error: JSONValue?, aborted: Bool, instance: InstanceID, model: String?) -> TurnOutcome {
        if aborted || error?["name"]?.string == "MessageAbortedError" {
            return .interrupted
        }
        guard let error, !error.isNull else { return .completed }
        let name = error["name"]?.string ?? ""
        let data = error["data"]
        let statusCode = data?["statusCode"]?.int.map(Int.init)
        let message = readableErrorMessage(
            message: data?["message"]?.string,
            status: statusCode,
            body: data?["responseBody"]?.string
        ) ?? (name.isEmpty ? "opencode_error" : name)

        if name == "ProviderAuthError" || statusCode == 401 || statusCode == 403 {
            return .failed(DomainError(
                VPErrorCode.providerNotLoggedIn,
                ["driver": "opencode", "need": "model_provider"],
                recovery: [.runSetup(instance: instance, driver: "opencode")]
            ))
        }
        if statusCode == 429 || ProviderFailureClassifier.isRateLimit(message.lowercased()) {
            return .limited(resetAt: RateLimitResetParser.parseResetAt(from: message))
        }
        if statusCode == 404 || message.localizedCaseInsensitiveContains("model not found") {
            return .failed(DomainError(VPErrorCode.providerModelUnavailable, ["driver": "opencode", "model": model ?? ""]))
        }
        return .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": "opencode", "reason": message]))
    }

    static func promptPayloadParts(from inputs: [TurnInput]) -> (text: String, parts: [JSONValue]) {
        var textBlocks = inputs.map(\.text).filter { !$0.isEmpty }
        var fileParts: [JSONValue] = []
        var fallbackLines: [String] = []

        for input in inputs {
            for attachment in input.attachments {
                guard let path = attachment.path, !path.isEmpty else { continue }
                let mime = attachment.mediaType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let isNative = attachment.byteSize <= nativeFilePartMaxBytes &&
                    (nativeImageMIMEs.contains(mime) || mime == "text/plain" || mime == "application/pdf")
                if isNative {
                    let resolvedMime: String
                    if nativeImageMIMEs.contains(mime),
                       let headerData = IsolatedStorage.readFileHeader(URL(fileURLWithPath: path), maxBytes: 12) {
                        resolvedMime = PiMapping.sniffImageMIMEType(headerData, fallback: mime)
                    } else {
                        resolvedMime = mime
                    }
                    let urlString = URL(fileURLWithPath: path).absoluteString
                    fileParts.append([
                        "type": "file",
                        "mime": .string(resolvedMime),
                        "filename": .string(attachment.fileName),
                        "url": .string(urlString),
                    ])
                } else {
                    fallbackLines.append("[Attachment: \(attachment.fileName) (\(path))]")
                }
            }
        }

        textBlocks.append(contentsOf: fallbackLines)
        let combinedText = textBlocks.joined(separator: "\n\n")
        var parts: [JSONValue] = []
        if !combinedText.isEmpty {
            parts.append(["type": "text", "text": .string(combinedText)])
        }
        parts.append(contentsOf: fileParts)
        return (combinedText, parts)
    }

    static func mcpServerPayload(_ server: SessionMCPServer) -> JSONValue {
        let config: JSONValue
        switch server.transport {
        case let .stdio(command, arguments, environment):
            config = [
                "type": "local",
                "command": .array(([command] + arguments).map(JSONValue.string)),
                "environment": .object(environment.mapValues(JSONValue.string)),
            ]
        case let .http(url, headers):
            var obj: [String: JSONValue] = [
                "type": "remote",
                "url": .string(url),
                "headers": .object(headers.mapValues(JSONValue.string)),
            ]
            if server.name == McpEndpoint.serverName || server.hostEndpoint != nil {
                obj["oauth"] = .bool(false)
            }
            config = .object(obj)
        }
        return ["name": .string(server.name), "config": config]
    }

    static func listModelsHasCatalog(_ stdout: String) -> Bool {
        stdout.split(whereSeparator: \.isNewline).contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let slash = trimmed.firstIndex(of: "/") else { return false }
            let left = trimmed[..<slash]
            let right = trimmed[trimmed.index(after: slash)...]
            return !left.isEmpty && !right.isEmpty && !left.contains(where: \.isWhitespace)
        }
    }
}
