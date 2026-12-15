import Foundation
import VeilEngine
import VeilProtocol

/// Tracks per-turn Codex token usage by differencing the thread-wide `total`
/// snapshot, falling back to `last` on first observation (when `total > last`)
/// or after compaction rewinds.
struct CodexTurnUsageTracker: Sendable {
    private var baseline: Usage?
    private var activeTurnID: String?
    private var byTurnID: [String: Usage] = [:]

    mutating func beginTurn(_ turnID: String?) {
        activeTurnID = turnID
    }

    mutating func endTurn(_ turnID: String?) -> Usage? {
        guard let turnID else { return nil }
        if activeTurnID == turnID { activeTurnID = nil }
        return byTurnID.removeValue(forKey: turnID)
    }

    /// Incorporates a `thread/tokenUsage/updated` payload and returns the
    /// cumulative per-turn `Usage` if it applies to the active turn.
    mutating func ingest(_ tokenUsage: JSONValue?, turnID: String?) -> Usage? {
        guard let current = Self.breakdown(tokenUsage?["total"]) else { return nil }
        guard let turnID, activeTurnID == nil || activeTurnID == turnID else {
            // Late updates for a finished turn advance the baseline without charging the live turn.
            baseline = current
            return nil
        }
        if activeTurnID == nil { activeTurnID = turnID }
        let last = Self.breakdown(tokenUsage?["last"])
        let delta: Usage
        if let previous = baseline {
            if current.inputTokens >= previous.inputTokens,
               current.cachedInputTokens >= previous.cachedInputTokens,
               current.outputTokens >= previous.outputTokens,
               current.reasoningTokens >= previous.reasoningTokens {
                delta = Usage(
                    inputTokens: current.inputTokens - previous.inputTokens,
                    cachedInputTokens: current.cachedInputTokens - previous.cachedInputTokens,
                    outputTokens: current.outputTokens - previous.outputTokens,
                    reasoningTokens: current.reasoningTokens - previous.reasoningTokens
                )
            } else if let last, Self.hasNonZero(last) {
                delta = last
            } else {
                delta = current
            }
        } else if let last, Self.hasNonZero(last),
                  current.inputTokens > last.inputTokens || current.outputTokens > last.outputTokens {
            delta = last
        } else {
            delta = current
        }
        baseline = current

        var accumulated = byTurnID[turnID] ?? Usage(inputTokens: 0, cachedInputTokens: 0, outputTokens: 0, reasoningTokens: 0)
        accumulated.inputTokens += delta.inputTokens
        accumulated.cachedInputTokens += delta.cachedInputTokens
        accumulated.outputTokens += delta.outputTokens
        accumulated.reasoningTokens += delta.reasoningTokens
        byTurnID[turnID] = accumulated
        return accumulated
    }

    private static func breakdown(_ value: JSONValue?) -> Usage? {
        guard let value, value.object != nil else { return nil }
        func number(_ key: String) -> UInt64 { UInt64(max(0, value[key]?.int ?? 0)) }
        return Usage(
            inputTokens: number("inputTokens"),
            cachedInputTokens: number("cachedInputTokens"),
            outputTokens: number("outputTokens"),
            reasoningTokens: number("reasoningOutputTokens")
        )
    }

    private static func hasNonZero(_ usage: Usage) -> Bool {
        usage.inputTokens > 0 || usage.cachedInputTokens > 0 || usage.outputTokens > 0 || usage.reasoningTokens > 0
    }
}

/// Parses and formats Codex `mcpServer/elicitation/request` payloads.
enum CodexMcpElicitation {
    private static func persistenceDecision(for value: String) -> DecisionKind? {
        let normalized = value.lowercased()
        if normalized.contains("session") { return .acceptForSession }
        if normalized.contains("always") || normalized.contains("permanent")
            || normalized.contains("forever") || normalized.contains("persistent") {
            return .acceptForSession
        }
        return nil
    }

    private static func isPersistenceField(key: String, field: JSONValue) -> Bool {
        if persistenceDecision(for: key) != nil || key.lowercased() == "persist" { return true }
        if let title = field["title"]?.string, persistenceDecision(for: title) != nil { return true }
        if let desc = field["description"]?.string, persistenceDecision(for: desc) != nil { return true }
        return false
    }

    private static func fieldOptions(_ field: JSONValue) -> [(value: String, label: String?)] {
        if let oneOf = field["oneOf"]?.array {
            return oneOf.compactMap { entry in
                guard let value = entry["const"]?.string else { return nil }
                return (value, entry["title"]?.string)
            }
        }
        let values = (field["enum"]?.array ?? []).compactMap(\.string)
        let labels = (field["enumNames"]?.array ?? []).compactMap(\.string)
        return values.enumerated().map { idx, val in
            (val, idx < labels.count ? labels[idx] : nil)
        }
    }

    static func appName(_ params: JSONValue) -> String? {
        let meta = params["_meta"]
        let candidates = [
            meta?["app_name"]?.string,
            meta?["appName"]?.string,
            meta?["app"]?.string,
            meta?["target"]?["app"]?.string,
            meta?["target"]?["name"]?.string,
            meta?["tool_params"]?["app_name"]?.string,
            meta?["tool_params"]?["app"]?.string,
            meta?["connector_name"]?.string,
            meta?["connectorName"]?.string,
            params["serverName"]?.string,
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    static func isAutoApprovable(_ params: JSONValue) -> Bool {
        if params["mode"]?.string == "url" { return false }
        let form = params["requestedSchema"]
        let properties = form?["properties"]?.object ?? [:]
        let required = (form?["required"]?.array ?? []).compactMap(\.string)
        if !required.isEmpty {
            let built = buildContent(params, decision: RequestDecision(kind: .accept))
            guard case let .object(content) = built["content"] else { return false }
            if required.contains(where: { content[$0] == nil }) { return false }
        }
        if params["_meta"]?["codex_approval_kind"]?.string == "mcp_tool_call" { return true }
        return properties.isEmpty
    }

    static func isBuiltinVeilMCPTool(_ params: JSONValue) -> Bool {
        guard params["serverName"]?.string == "veil",
              params["_meta"]?["codex_approval_kind"]?.string == "mcp_tool_call",
              (params["_meta"]?["tool_name"]?.string ?? "").hasPrefix("veil_") else {
            return false
        }
        return isAutoApprovable(params)
    }

    static func options(_ params: JSONValue) -> [DecisionOption] {
        if params["mode"]?.string == "url" {
            // `decline` persists a thread-wide site denial in Codex's browser plugin; our response()
            // maps `.decline` on `mode == "url"` to wire `"cancel"` while `.cancel` also interrupts.
            return [DecisionOption(id: "decline", kind: .decline), DecisionOption(id: "cancel", kind: .cancel)]
        }
        var offersSession = false
        var sessionLabel: String?
        let meta = params["_meta"]
        if let persist = meta?["persist"]?.string, persistenceDecision(for: persist) != nil {
            offersSession = true
        } else if let persistArray = meta?["persist"]?.array {
            for entry in persistArray {
                if let value = entry.string, persistenceDecision(for: value) != nil { offersSession = true }
            }
        }
        if meta?["allowPersistentApproval"]?.bool == true { offersSession = true }
        if let props = params["requestedSchema"]?["properties"]?.object {
            for (key, field) in props {
                for option in fieldOptions(field) where persistenceDecision(for: option.value) != nil {
                    offersSession = true
                    sessionLabel = sessionLabel ?? option.label
                }
                if field["type"]?.string == "boolean", isPersistenceField(key: key, field: field) {
                    offersSession = true
                    sessionLabel = sessionLabel ?? field["title"]?.string
                }
            }
        }
        var result = [DecisionOption(id: "accept", kind: .accept)]
        if offersSession {
            let validSession = buildContent(params, decision: RequestDecision(kind: .acceptForSession))["action"]?.string == "accept"
            if validSession {
                result.append(DecisionOption(id: "acceptForSession", kind: .acceptForSession, label: sessionLabel))
            }
        }
        result.append(DecisionOption(id: "decline", kind: .decline))
        result.append(DecisionOption(id: "cancel", kind: .cancel))
        return result
    }

    static func request(id: String, params: JSONValue) -> AgentRequest {
        let mode = params["mode"]?.string
        let baseReason = params["message"]?.string ?? params["serverName"]?.string
        let reason: String? = if mode == "url", let url = params["url"]?.string, !url.isEmpty {
            [baseReason, url].compactMap { $0 }.joined(separator: "\n")
        } else {
            baseReason
        }
        return AgentRequest(
            nativeID: id,
            kind: .mcpElicitation,
            reason: reason,
            options: options(params),
            sourceLabel: appName(params),
            autoApproveAfterGuardrails: isAutoApprovable(params),
            builtinVeilMCP: isBuiltinVeilMCPTool(params),
            stageReportApproval: isBuiltinVeilMCPTool(params) && params["_meta"]?["tool_name"]?.string == "veil_stage_report"
        )
    }

    static func response(params: JSONValue, decision: RequestDecision) -> JSONValue {
        switch decision.kind {
        case .decline, .declineForSession:
            if params["mode"]?.string == "url" { return ["action": "cancel"] }
            return ["action": "decline"]
        case .cancel:
            return ["action": "cancel"]
        case .accept, .acceptForSession, .answer:
            return buildContent(params, decision: decision)
        }
    }

    private static func buildContent(_ params: JSONValue, decision: RequestDecision) -> JSONValue {
        if params["mode"]?.string == "url" {
            return ["action": "cancel"]
        }
        let persist = decision.kind == .acceptForSession ? "session" : nil
        let schema = params["requestedSchema"]
        let properties = schema?["properties"]?.object
        var content: [String: JSONValue] = [:]
        var answerMap: [String: [String]] = [:]
        for answer in decision.answers { answerMap[answer.questionID] = answer.values }

        if let properties {
            for (key, field) in properties {
                if let provided = answerMap[key]?.first {
                    content[key] = .string(provided)
                    continue
                }
                let opts = fieldOptions(field)
                let chosen = opts.first { option in
                    let trimmed = option.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if persist != nil { return persistenceDecision(for: trimmed) == .acceptForSession }
                    return persistenceDecision(for: trimmed) == nil
                        && trimmed.wholeMatch(of: /(?:once|accept|approve|allow)(?:[_\s-]*(?:once(?:[_\s-]*only)?|this[_\s-]*time))?/) != nil
                }
                if let chosen {
                    content[key] = .string(chosen.value)
                } else if field["type"]?.string == "boolean", isPersistenceField(key: key, field: field) {
                    content[key] = .bool(persist != nil)
                } else if let defaultVal = field["default"], !defaultVal.isNull {
                    content[key] = defaultVal
                }
            }
        }

        let required = (schema?["required"]?.array ?? []).compactMap(\.string)
        if required.contains(where: { content[$0] == nil }) {
            return ["action": "cancel"]
        }
        var result: [String: JSONValue] = ["action": "accept"]
        if let persist { result["_meta"] = ["persist": .string(persist)] }
        if schema?.object != nil { result["content"] = .object(content) }
        else if !content.isEmpty { result["content"] = .object(content) }
        else { result["content"] = .object([:]) }
        return .object(result)
    }
}

/// Codex `permissions` approval formatting and `Try again at ...` reset parsing.
enum CodexApprovalAndResetSupport {
    static func fileSystemPathLabel(_ path: JSONValue) -> String? {
        switch path["type"]?.string {
        case "path": return path["path"]?.string
        case "glob_pattern": return path["pattern"]?.string
        default:
            let special = path["value"]
            switch special?["kind"]?.string {
            case "root": return "/"
            case "slash_tmp": return "/tmp"
            case "tmpdir": return special?["path"]?.string ?? NSTemporaryDirectory()
            case "minimal": return "minimal system paths"
            case "project_roots":
                let parts = ["project roots", special?["subpath"]?.string].compactMap { $0?.isEmpty == false ? $0 : nil }
                return parts.joined(separator: "/")
            case "unknown":
                let parts = [special?["path"]?.string, special?["subpath"]?.string].compactMap { $0?.isEmpty == false ? $0 : nil }
                return parts.isEmpty ? nil : parts.joined(separator: "/")
            default:
                return path["path"]?.string
            }
        }
    }

    static func permissionsDetails(_ permissions: JSONValue?) -> (paths: [String], summary: String?) {
        guard let permissions, permissions.object != nil else { return ([], nil) }
        var lines: [String] = []
        var seenLines: Set<String> = []
        var paths: [String] = []
        var seenPaths: Set<String> = []
        func addLine(_ line: String) {
            if seenLines.insert(line).inserted { lines.append(line) }
        }
        func addPath(_ path: String) {
            if seenPaths.insert(path).inserted { paths.append(path) }
        }
        let fs = permissions["fileSystem"]
        for access in ["read", "write"] {
            for entry in fs?[access]?.array ?? [] {
                if let p = entry.string, !p.isEmpty {
                    addPath(p)
                    addLine("\(access) \(p)")
                }
            }
        }
        for entry in fs?["entries"]?.array ?? [] {
            let access = entry["access"]?.string ?? "access"
            if let pathVal = entry["path"], let label = fileSystemPathLabel(pathVal) {
                if pathVal["type"]?.string == "path", let raw = pathVal["path"]?.string { addPath(raw) }
                addLine("\(access) \(label)")
            }
        }
        if permissions["network"]?["enabled"]?.bool == true { addLine("network") }
        return (paths, lines.isEmpty ? nil : lines.joined(separator: "\n"))
    }

    static func commandReason(_ params: JSONValue) -> String? {
        var parts: [String] = []
        if let reason = params["reason"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            parts.append(reason)
        }
        if let network = params["networkApprovalContext"], network.object != nil {
            let proto = network["protocol"]?.string ?? "tcp"
            let host = network["host"]?.string ?? ""
            let line = host.isEmpty ? "network \(proto)" : "network \(proto) \(host)"
            parts.append(line)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    static func hasNetworkApproval(_ params: JSONValue) -> Bool {
        if let net = params["networkApprovalContext"], !net.isNull { return true }
        if let amendments = params["proposedNetworkPolicyAmendments"]?.array, !amendments.isEmpty { return true }
        return false
    }

    static func parseResetAt(fromMessage message: String?, reference: Date = Date(), timeZone: TimeZone = .current) -> Date? {
        guard let message, !message.isEmpty else { return nil }
        let pattern = #"[Tt]ry again at (?:([A-Z][a-z]{2}) (\d{1,2})(?:st|nd|rd|th), (\d{4}) )?(\d{1,2}):(\d{2}) ([AP]M)\."#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) else {
            return nil
        }
        func group(_ idx: Int) -> String? {
            let range = match.range(at: idx)
            guard range.location != NSNotFound, let swiftRange = Range(range, in: message) else { return nil }
            return String(message[swiftRange])
        }
        let months = ["Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
                      "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12]
        guard let hourStr = group(4), let minStr = group(5), let meridiem = group(6),
              let rawHour = Int(hourStr), let minute = Int(minStr) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var comps = calendar.dateComponents([.year, .month, .day], from: reference)
        if let mStr = group(1), let dStr = group(2), let yStr = group(3),
           let month = months[mStr], let day = Int(dStr), let year = Int(yStr) {
            comps.year = year
            comps.month = month
            comps.day = day
        }
        comps.hour = (rawHour % 12) + (meridiem == "PM" ? 12 : 0)
        comps.minute = minute
        comps.second = 0
        guard let parsed = calendar.date(from: comps) else { return nil }
        let resetAt = parsed.addingTimeInterval(60)
        return resetAt > reference ? resetAt : nil
    }

    static func snapshotResetAt(_ snapshot: JSONValue?) -> Date? {
        guard let snapshot, snapshot.object != nil else { return nil }
        var exhaustedResets: [Date] = []
        for key in ["primary", "secondary"] {
            guard let window = snapshot[key],
                  let used = UsageMapping.usedPercent(window["usedPercent"]), used >= 100 else { continue }
            guard let reset = UsageMapping.epoch(window["resetsAt"]) else { return nil }
            exhaustedResets.append(reset)
        }
        return exhaustedResets.max()
    }

    static func routesToNativeOpenAI(_ config: JSONValue?) -> Bool {
        guard let config, config.object != nil else { return false }
        let providerID = config["model_provider"]?.string ?? "openai"
        let rawBaseURL: String?
        if providerID == "openai" {
            let candidate = config["openai_base_url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            rawBaseURL = candidate?.isEmpty == false ? candidate : nil
        } else if let provider = config["model_providers"]?[providerID], provider.object != nil {
            let candidate = provider["base_url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            rawBaseURL = candidate?.isEmpty == false ? candidate : nil
        } else {
            return false
        }
        guard let rawBaseURL else { return true }
        guard let url = URL(string: rawBaseURL), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return host == "api.openai.com" || host == "chatgpt.com"
    }
}
