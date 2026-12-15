import Foundation
import VeilEngine
import VeilProtocol

/// Pure translation between ACP messages and Veil's agent vocabulary.
enum ACPMapping {
    /// Agent capabilities from `initialize`; agents may use either casing, and
    /// some publish both (recorded on agy 1.5.3).
    static func features(_ initialize: JSONValue) -> ACPFeatures {
        let capabilities = initialize["agentCapabilities"]
        func either(_ camel: String, _ snake: String) -> JSONValue? {
            let value = capabilities?[camel]
            return value != nil && value != .null ? value : capabilities?[snake]
        }
        var features = ACPFeatures()
        features.load = either("loadSession", "load_session")?.bool == true
        let sessions = either("sessionCapabilities", "session_capabilities")
        features.resume = sessions?["resume"] != nil && sessions?["resume"] != .null && sessions?["resume"] != .bool(false)
        features.close = sessions?["close"] != nil && sessions?["close"] != .null && sessions?["close"] != .bool(false)
        let prompt = either("promptCapabilities", "prompt_capabilities")
        features.imageAdvertised = prompt?["image"]?.bool
        features.image = features.imageAdvertised == true
        features.httpMCP = either("mcpCapabilities", "mcp_capabilities")?["http"]?.bool == true
        features.systemPrompt = sessions?["systemPrompt"] != nil && sessions?["systemPrompt"] != .null && sessions?["systemPrompt"] != .bool(false)
        return features
    }

    /// A full set of configuration options replaces the previous one.
    static func absorb(_ value: JSONValue?, into options: inout [String: JSONValue]) {
        guard let array = value?.array else { return }
        options = Dictionary(array.compactMap { option in option["id"]?.string.map { ($0, option) } }, uniquingKeysWith: { _, last in last })
    }

    /// The select option of a semantic category; agents that predate categories
    /// are caught by the conventional id of the same name.
    static func configOption(_ options: [String: JSONValue], category: String) -> JSONValue? {
        if let exact = options[category], exact["type"]?.string == "select", exact["category"]?.string == category {
            return exact
        }
        let sorted = options.sorted { $0.key < $1.key }.map(\.value)
        return sorted.first { $0["type"]?.string == "select" && $0["category"]?.string == category }
            ?? (options[category]?["type"]?.string == "select" ? options[category] : nil)
            ?? sorted.first { $0["category"]?.string == category }
            ?? options[category]
    }

    static func thinking(_ options: [String: JSONValue]) -> JSONValue? {
        let option = configOption(options, category: "thought_level")
            ?? configOption(options, category: "thinking")
            ?? configOption(options, category: "reasoning_effort")
        guard option?["type"]?.string == "select" else { return nil }
        return option
    }

    /// ACP select options can be flat, grouped, or a mixture of both.
    static func choices(_ options: JSONValue?) -> [JSONValue] {
        (options?.array ?? []).flatMap { $0["options"]?.array ?? [$0] }
    }

    static func readThinking(_ options: [String: JSONValue], into model: inout ModelInfo) {
        let option = thinking(options)
        model.efforts = values(option?["options"])
        model.defaultEffort = option?["currentValue"]?.string.flatMap { model.efforts.contains($0) ? $0 : nil }
        model.effortOptionsKnown = true
    }

    /// A thought_level select describes the current model only. Other models
    /// need their own metadata or evidence from legacy <model>-<level> ids.
    static func catalog(models: JSONValue?, configOptions: [String: JSONValue], profile: ACPProfile? = nil,
                        accountDefault: String? = nil) -> [ModelInfo] {
        let modelOption = configOption(configOptions, category: "model")
        let entries = choices(modelOption?["options"])
        let current = modelOption?["currentValue"]?.string ?? models?["currentModelId"]?.string
        let thought = thinking(configOptions)
        let levels = values(thought?["options"])
        let currentLevel = thought?["currentValue"]?.string
        let available = models?["availableModels"]?.array ?? []
        let byID = Dictionary(available.compactMap { model in model["modelId"]?.string.map { ($0, model) } },
                              uniquingKeysWith: { _, last in last })
        var seen = Set<String>()
        return (entries.isEmpty ? available : entries).compactMap { entry in
            guard let id = entry[entries.isEmpty ? "modelId" : "value"]?.string, !id.isEmpty, seen.insert(id).inserted else { return nil }
            var model = ModelInfo(id: id, displayName: entry["name"]?.string, isDefault: id == current)
            if let deferred = profile?.deferredSelection {
                model.isDefault = id == (accountDefault ?? deferred.fallbackDefault)
                guard !model.isDefault, id != deferred.fallbackDefault else {
                    model.effortOptionsKnown = true
                    return model
                }
                deferred.readMetadata(entry, &model)
                if id == current, let option = configOptions[deferred.effortID], option["type"]?.string == "select" {
                    model.efforts = values(option["options"])
                    model.defaultEffort = model.defaultEffort.flatMap { model.efforts.contains($0) ? $0 : nil }
                    model.effortOptionsKnown = true
                }
                return model
            }
            if profile?.modelMetadataUpdate != nil {
                let meta = byID[id]?["_meta"]
                model.effortOptionsKnown = true
                guard meta?["supportsReasoningEffort"]?.bool != false else { return model }
                let choices = meta?["reasoningEfforts"]
                model.efforts = values(choices)
                let preferred = choices?.array?.first { $0["default"]?.bool == true }?["value"]?.string
                model.defaultEffort = [preferred, meta?["reasoningEffort"]?.string].compactMap { $0 }.first(where: model.efforts.contains)
            } else if !entries.isEmpty, profile?.probeModelOptions != true {
                model.efforts = levels.filter { byID["\(id)-\($0)"] != nil }
                if let currentLevel, model.efforts.contains(currentLevel) { model.defaultEffort = currentLevel }
            }
            if id == current, !levels.isEmpty || (profile?.probeModelOptions == true && modelOption != nil) {
                if profile?.modelMetadataUpdate != nil {
                    if model.efforts.isEmpty { model.efforts = levels }
                    if model.defaultEffort == nil, let currentLevel, model.efforts.contains(currentLevel) {
                        model.defaultEffort = currentLevel
                    }
                    model.effortOptionsKnown = true
                } else {
                    readThinking(configOptions, into: &model)
                }
            } else if !model.efforts.isEmpty { model.effortOptionsKnown = true }
            return model
        }
    }

    static func values(_ options: JSONValue?) -> [String] {
        var seen = Set<String>()
        return choices(options).compactMap { choice in
            guard let value = choice["value"]?.string, !value.isEmpty, seen.insert(value).inserted else { return nil }
            return value
        }
    }

    /// `models.availableModels` of `session/new` or `session/load`, as the
    /// agent names them; its current model is the default.
    static func models(_ value: JSONValue?) -> [ModelInfo] {
        catalog(models: value, configOptions: [:])
    }

    static func failure(_ error: JSONRPCConnection.RemoteError, driver: String, instance: InstanceID,
                        isSessionSetup: Bool = true) -> DomainError {
        let message = ProviderFailureClassifier.text(message: error.message, data: error.data)
        switch ProviderFailureClassifier.classify(message: error.message, data: error.data) {
        case .modelUnavailable:
            return DomainError(VPErrorCode.providerModelUnavailable, ["driver": driver])
        case .rateLimited:
            return DomainError(VPErrorCode.providerRateLimited, ["driver": driver, "message": message])
        case .authentication:
            return DomainError(VPErrorCode.providerNotLoggedIn, ["driver": driver], recovery: [.runSetup(instance: instance, driver: driver)])
        case .contextOverflow, .sessionNotFound, .unknown:
            break
        }
        // Recorded on grok 1.0.92: `session/new` → -32000 "Authentication required".
        if isSessionSetup && error.code == -32000 {
            return DomainError(VPErrorCode.providerNotLoggedIn, ["driver": driver], recovery: [.runSetup(instance: instance, driver: driver)])
        }
        return DomainError(VPErrorCode.providerTurnFailed, ["driver": driver, "message": message])
    }

    /// Opening a session. A resume the agent rejects because the session is
    /// gone is `provider.session_lost`, decided before the -32000 fallback:
    /// agents use that code for many setup failures, and a missing session is
    /// not a reason to send the user to sign in again.
    static func setupFailure(_ error: JSONRPCConnection.RemoteError, driver: String, instance: InstanceID,
                             attemptedResume: Bool) -> DomainError {
        if attemptedResume,
           ProviderFailureClassifier.classify(message: error.message, data: error.data, attemptedResume: true) == .sessionNotFound {
            return DomainError(VPErrorCode.providerSessionLost, [
                "driver": driver, "message": ProviderFailureClassifier.text(message: error.message, data: error.data),
            ])
        }
        return failure(error, driver: driver, instance: instance, isSessionSetup: true)
    }

    /// A prompt the provider refused for quota is `.limited`, so the reset
    /// time, resume-on-reset and switch-on-limit all apply (PRV-09, MA-26).
    static func promptOutcome(_ error: JSONRPCConnection.RemoteError, driver: String, instance: InstanceID) -> TurnOutcome {
        let failure = failure(error, driver: driver, instance: instance, isSessionSetup: false)
        guard failure.code == VPErrorCode.providerRateLimited else { return .failed(failure) }
        return .limited(resetAt: RateLimitResetParser.parseResetAt(from: failure.args["message"]))
    }

    static func outcome(_ stopReason: String?, driver: String) -> TurnOutcome {
        switch stopReason {
        case "cancelled": .interrupted
        case "refusal":
            driver == "antigravity"
                ? .limited(resetAt: nil)
                : .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": driver, "reason": "refusal"]))
        case "max_tokens": .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": driver, "reason": "max_tokens"]))
        case "max_turn_requests": .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": driver, "reason": "max_turn_requests"]))
        case "error": .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": driver, "reason": "error"]))
        default: .completed
        }
    }

    static func usage(_ value: JSONValue?, driver: String = "") -> Usage? {
        guard let value, !value.isNull, let obj = value.object else { return nil }
        let keys = ["inputTokens", "cachedReadTokens", "cachedWriteTokens", "outputTokens", "thoughtTokens", "reasoningTokens", "totalTokens"]
        guard keys.contains(where: { obj[$0]?.tokenCount != nil }) else { return nil }
        func number(_ key: String) -> UInt64 { obj[key]?.tokenCount ?? 0 }
        let cached = number("cachedReadTokens")
        let rawInput = number("inputTokens")
        let inputTokens = driver == "antigravity" ? rawInput + cached : rawInput
        let reasoning = obj["thoughtTokens"]?.tokenCount ?? number("reasoningTokens")
        return Usage(inputTokens: inputTokens, cachedInputTokens: cached, outputTokens: number("outputTokens"),
                     reasoningTokens: reasoning)
    }

    /// Text first, then images (when the agent takes them) and links to files.
    static func prompt(_ inputs: [TurnInput], images: Bool, instructions: String? = nil) -> JSONValue {
        let prefix: [JSONValue] = instructions.map { [["type": "text", "text": .string(ProviderMapping.annotatedInstructions($0))]] } ?? []
        return .array(prefix + inputs.flatMap { input -> [JSONValue] in
            let text: [JSONValue] = input.text.isEmpty ? [] : [["type": "text", "text": .string(input.text)]]
            return text + input.attachments.compactMap { attachment -> JSONValue? in
                guard let path = attachment.path else { return nil }
                if images, attachment.isImage,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                   attrs[.type] as? FileAttributeType == .typeRegular,
                   let size = attrs[.size] as? UInt64, size <= 6 * 1024 * 1024,
                   let data = FileManager.default.contents(atPath: path) {
                    return ["type": "image", "mimeType": .string(attachment.mediaType), "data": .string(data.base64EncodedString())]
                }
                return ["type": "resource_link", "name": .string(attachment.fileName), "uri": .string(URL(fileURLWithPath: path).absoluteString)]
            }
        })
    }

    static func option(_ options: [JSONValue], kinds: [String]) -> JSONValue? {
        for kind in kinds { if let match = options.first(where: { $0["kind"]?.string == kind }) { return match["optionId"] } }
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

    /// Approval uses only an unambiguous structured identity on the injected endpoint.
    /// Human-readable titles and aliases are presentation hints only.
    static func isTrustedBuiltin(_ call: JSONValue, tools: Set<String>) -> Bool {
        guard !tools.isEmpty, !hasExplicitShellCommandInput(call),
              !["edit", "delete", "move"].contains(call["kind"]?.string ?? "") else { return false }
        let inputs = [call["rawInput"], call["args"]].compactMap { $0 }
        let servers = inputs.compactMap { $0["ServerName"]?.string } + [ACPKiroSupport.mcpServerName(call)].compactMap { $0 }
        let names = inputs.compactMap { $0["ToolName"]?.string } + [ACPKiroSupport.mcpToolID(call)].compactMap { $0 }
        guard Set(servers) == [McpEndpoint.serverName], Set(names).count == 1, let name = names.first,
              tools.contains(name) else { return false }
        let paired = inputs.contains { $0["ServerName"]?.string == McpEndpoint.serverName && $0["ToolName"]?.string == name }
        return paired || (ACPKiroSupport.mcpServerName(call) == McpEndpoint.serverName && ACPKiroSupport.mcpToolID(call) == name)
    }

    /// For display only. Veil's own MCP tools (`veil_*` on the built-in `veil` server).
    /// Handles native forms observed on agy/kiro/kimi/devin: `"MCP Tool veil_browser_open?"`,
    /// `"Calling veil_browser_eval from veil"`, `"Run mcp_veil_veil_browser_open?"`,
    /// proxied `call_mcp_tool` with `ServerName == "veil"`,
    /// `mcp__veil__veil_*`, `veil__*`, `veil/*`, `veil:*`, `veil.*`, `veil_veil_*`, and `call["name"]`.
    static func builtinMCPToolName(_ call: JSONValue) -> String? {
        func isValidVeilTool(_ candidate: String) -> Bool {
            candidate.hasPrefix("veil_") && candidate.count > 5
                && candidate.allSatisfy { ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "_" }
        }
        let rawInput = call["rawInput"] ?? call["args"]
        if hasExplicitShellCommandInput(call) { return nil }
        if let kiroServer = ACPKiroSupport.mcpServerName(call) {
            guard kiroServer == "veil" else { return nil }
            if let toolID = ACPKiroSupport.mcpToolID(call), isValidVeilTool(toolID) {
                return toolID
            }
        }
        if let explicitServer = rawInput?["ServerName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitServer.isEmpty {
            guard explicitServer == "veil" else { return nil }
            if let explicitTool = rawInput?["ToolName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               isValidVeilTool(explicitTool) {
                return explicitTool
            }
        }

        let candidates = [call["title"]?.string, call["name"]?.string].compactMap { $0 }
        for candidate in candidates {
            var name = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.hasSuffix("?") {
                name = String(name.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !name.isEmpty else { continue }
            var hadRunPrefix = false
            var strippedServerPrefix = false
            if let parsed = parseCalledFromTitle(name) {
                guard parsed.server.lowercased() == "veil" else { continue }
                name = parsed.tool
                strippedServerPrefix = true
            } else if name.lowercased().hasPrefix("run ") {
                hadRunPrefix = true
                name = String(name.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            } else {
                for prefix in ["mcp tool:", "mcp tool"] where name.lowercased().hasPrefix(prefix) {
                    name = String(name.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            for prefix in ["@veil/", "mcp__veil__", "mcp_veil_", "veil__", "veil/", "veil:", "veil."]
            where name.lowercased().hasPrefix(prefix) {
                name = String(name.dropFirst(prefix.count))
                strippedServerPrefix = true
                break
            }
            if name.lowercased().hasPrefix("veil_veil_") {
                name = String(name.dropFirst("veil_".count))
                strippedServerPrefix = true
            }
            if hadRunPrefix && !strippedServerPrefix {
                continue
            }
            if isValidVeilTool(name) {
                return name
            }
        }
        return nil
    }

    static func hasExplicitShellCommandInput(_ call: JSONValue) -> Bool {
        let keys = ["command", "CommandLine", "commandLine", "command_line", "cmd", "executable"]
        for input in [call["rawInput"], call["args"]].compactMap({ $0 }) {
            if keys.contains(where: { input[$0] != nil }) { return true }
        }
        return false
    }

    /// Identifies MCP tool calls even when an ACP agent reports `kind: "execute"` (e.g. Antigravity's `MCP Tool …`).
    static func mcpToolTarget(_ call: JSONValue) -> (server: String?, tool: String)? {
        if hasExplicitShellCommandInput(call) { return nil }
        if let veilTool = builtinMCPToolName(call) {
            return ("veil", veilTool)
        }
        if let kiroServer = ACPKiroSupport.mcpServerName(call) {
            let tool = ACPKiroSupport.mcpToolID(call) ?? call["title"]?.string ?? "tool"
            return (kiroServer, tool)
        }
        let rawInput = call["rawInput"] ?? call["args"]
        if let explicitServer = rawInput?["ServerName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitServer.isEmpty,
           let explicitTool = rawInput?["ToolName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitTool.isEmpty {
            return (explicitServer, explicitTool)
        }
        for rawCandidate in [call["title"]?.string, call["name"]?.string].compactMap({ $0 }) {
            var candidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasSuffix("?") {
                candidate = String(candidate.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !candidate.isEmpty else { continue }
            if candidate.hasPrefix("@"), let slash = candidate.firstIndex(of: "/") {
                let server = String(candidate[candidate.index(after: candidate.startIndex)..<slash])
                let tool = String(candidate[candidate.index(after: slash)...])
                if !server.isEmpty, !tool.isEmpty { return (server, tool) }
            }
            if candidate.hasPrefix("mcp__") {
                let rest = candidate.dropFirst("mcp__".count)
                if let sep = rest.range(of: "__") {
                    let server = String(rest[..<sep.lowerBound])
                    let tool = String(rest[sep.upperBound...])
                    if !server.isEmpty, !tool.isEmpty { return (server, tool) }
                }
            }
            let lower = candidate.lowercased()
            for prefix in ["mcp tool:", "mcp tool "] where lower.hasPrefix(prefix) {
                let rest = String(candidate.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                guard !rest.isEmpty else { break }
                if rest.hasPrefix("@"), let slash = rest.firstIndex(of: "/") {
                    let server = String(rest[rest.index(after: rest.startIndex)..<slash])
                    let tool = String(rest[rest.index(after: slash)...])
                    if !server.isEmpty, !tool.isEmpty { return (server, tool) }
                }
                if rest.hasPrefix("mcp__") {
                    let tail = rest.dropFirst("mcp__".count)
                    if let sep = tail.range(of: "__") {
                        let server = String(tail[..<sep.lowerBound])
                        let tool = String(tail[sep.upperBound...])
                        if !server.isEmpty, !tool.isEmpty { return (server, tool) }
                    }
                }
                if let slash = rest.firstIndex(of: "/") {
                    let server = String(rest[..<slash])
                    let tool = String(rest[rest.index(after: slash)...])
                    if !server.isEmpty, !tool.isEmpty, !server.contains(" ") { return (server, tool) }
                }
                return (nil, rest)
            }
            if let parsed = parseCalledFromTitle(candidate) {
                return (parsed.server, parsed.tool)
            }
        }
        return nil
    }

    /// Extracts shell command output while filtering out Kimi's streamed raw-input JSON fragments during `inProgress`.
    static func commandOutput(_ call: JSONValue, status: ItemStatus, driver: String) -> String? {
        let rawInput = call["rawInput"] ?? call["args"]
        let structuredOut = call["rawOutput"]?["output"]?.string
            ?? call["rawOutput"]?["stdout"]?.string
            ?? call["rawOutput"]?.string
        if status == .inProgress, driver == "kimi" {
            return structuredOut
        }
        let contentText = text(call["content"])
        if structuredOut == nil, let contentText, let rawInput, !rawInput.isNull,
           (try? JSONValue.parse(Data(contentText.utf8))) == rawInput {
            return nil
        }
        return contentText ?? structuredOut
    }

    /// Every request can be declined: a refusal without a reject option
    /// becomes the protocol's "cancelled" outcome.
    static func permissionResult(options: [JSONValue], decision: RequestDecision) -> JSONValue {
        if decision.kind == .cancel {
            return ["outcome": ["outcome": "cancelled"]]
        }
        let chosen: JSONValue?
        if let id = decision.optionID, options.contains(where: { $0["optionId"]?.string == id }) {
            chosen = .string(id)
        } else {
            switch decision.kind {
            case .accept, .answer: chosen = option(options, kinds: ["allow_once", "allow_always"])
            case .acceptForSession: chosen = option(options, kinds: ["allow_always", "allow_once"])
            case .decline: chosen = option(options, kinds: ["reject_once"])
            case .declineForSession: chosen = option(options, kinds: ["reject_always", "reject_once"])
            case .cancel: chosen = nil
            }
        }
        guard let chosen else { return ["outcome": ["outcome": "cancelled"]] }
        return ["outcome": ["outcome": "selected", "optionId": chosen]]
    }

    /// Project only typed fields from the permission frame. A title, an
    /// earlier tool update, or an empty wrapper cannot establish a target.
    static func readScope(_ call: JSONValue) -> ThreadReadScope {
        var scope = ThreadReadScope()
        let inputs = [call["rawInput"], call["args"]].compactMap { $0 }
        guard inputs.count == 1, var fields = inputs.first?.object else { return scope }
        if let server = fields.removeValue(forKey: "ServerName"), server.string != "veil" { return scope }
        if let name = fields.removeValue(forKey: "ToolName"), name.string != "veil_thread_read" { return scope }
        let wrappers = ["Arguments", "arguments", "ToolArguments"].filter { fields[$0] != nil }
        if let wrapper = wrappers.first {
            guard fields.count == 1, let inner = fields[wrapper]?.object else { return scope }
            fields = inner
        }
        guard let raw = fields["thread_id"]?.string, let target = ThreadID(validating: raw) else { return scope }
        scope.target = target
        scope.incomplete = !Set(fields.keys).isSubset(of: ["thread_id", "after_ordinal", "before_ordinal", "limit", "query"])
        scope.queryHidden = fields["query"] != nil
        if scope.queryHidden && fields["query"]?.string == nil { scope.incomplete = true }
        for (key, range, path) in [
            ("after_ordinal", Int64(0)...Int64.max, \ThreadReadScope.afterOrdinal),
            ("before_ordinal", Int64(1)...Int64.max, \ThreadReadScope.beforeOrdinal),
            ("limit", Int64(1)...40, \ThreadReadScope.limit)
        ] {
            guard let value = fields[key] else { continue }
            guard let number = value.int, range.contains(number) else { scope.incomplete = true; continue }
            scope[keyPath: path] = number
        }
        return scope
    }

    static func request(native: String, call: JSONValue, options: [JSONValue], workspace: String) -> AgentRequest {
        let decisions = options.compactMap { option -> DecisionOption? in
            guard let id = option["optionId"]?.string else { return nil }
            let kind: DecisionKind = switch option["kind"]?.string {
            case "allow_once": .accept
            case "allow_always": .acceptForSession
            case "reject_once": .decline
            case "reject_always": .declineForSession
            default: .decline
            }
            let base = option["name"]?.string
            let warning = ACPAntigravitySupport.securityWarning(option: option)
            let label: String?
            if let warning {
                label = (base?.isEmpty == false ? "\(base!) — \(warning)" : warning)
            } else {
                label = base
            }
            return DecisionOption(id: id, kind: kind, label: label)
        }
        let item = call["toolCallId"]?.string
        if let mcp = mcpToolTarget(call) {
            if mcp.tool == "veil_thread_read", mcp.server == "veil" {
                var request = AgentRequest(nativeID: native, kind: .permissionApproval, nativeItemID: item,
                                           reason: "MCP Tool veil_thread_read", options: decisions)
                request.threadReadScope = readScope(call)
                return request
            }
            return AgentRequest(nativeID: native, kind: .permissionApproval, nativeItemID: item, reason: call["title"]?.string, options: decisions)
        }
        switch call["kind"]?.string {
        case "execute":
            let rawInput = call["rawInput"] ?? call["args"]
            let requestCwd = rawInput?["cwd"]?.string ?? rawInput?["Cwd"]?.string ?? rawInput?["workingDirectory"]?.string
            return AgentRequest(nativeID: native, kind: .commandApproval, nativeItemID: item, command: command(call, contentFallback: true), cwd: requestCwd ?? workspace, options: decisions)
        case "edit", "delete", "move":
            return AgentRequest(nativeID: native, kind: .fileChangeApproval, nativeItemID: item, paths: changes(call, workspace: workspace).map(\.path),
                                options: decisions)
        default:
            return AgentRequest(nativeID: native, kind: .permissionApproval, nativeItemID: item, reason: call["title"]?.string, options: decisions)
        }
    }

    static func item(_ call: JSONValue, workspace: String, driver: String = "") -> AgentItem? {
        guard let id = call["toolCallId"]?.string else { return nil }
        var status: ItemStatus = switch call["status"]?.string {
        case "completed": .completed
        case "failed": .failed
        case "cancelled": .interrupted
        default: .inProgress
        }
        let mcpTarget = mcpToolTarget(call)
        switch call["kind"]?.string {
        case "execute" where mcpTarget == nil:
            let rawInput = call["rawInput"] ?? call["args"]
            let cwd = rawInput?["cwd"]?.string ?? rawInput?["Cwd"]?.string ?? rawInput?["workingDirectory"]?.string
            let output = commandOutput(call, status: status, driver: driver)
            let code = exitCode(call, output: output)
            if driver == "antigravity" || code != nil {
                if ACPAntigravitySupport.isCommandFailure(call, exitCode: code) {
                    status = .failed
                }
            }
            let details = CommandDetails(command: command(call), cwd: cwd, exitCode: code,
                                         outputSummary: output.map { ProviderMapping.summarize($0) }, outputBytes: output.map { UInt64($0.utf8.count) })
            return AgentItem(nativeID: id, kind: .command, status: status, command: details,
                             commandFullOutput: status != .inProgress ? output : nil)
        case "edit", "delete", "move":
            return AgentItem(nativeID: id, kind: .fileChange, status: status, fileChanges: changes(call, workspace: workspace))
        default:
            let title = call["title"]?.string ?? ""
            let input = call["rawInput"] ?? call["args"]
            if mcpTarget == nil {
                let search = webSearchDetail(title: title, input: input)
                if search.matched {
                    return AgentItem(nativeID: id, kind: .webSearch, status: status, text: search.query)
                }
            }
            // Do not echo search text through the parallel tool timeline.
            let argumentsSummary = mcpTarget?.tool == "veil_thread_read" ? nil : input.flatMap { ProviderMapping.compactJSON($0) }
            let outputText: String?
            if status == .inProgress {
                // Agents such as kimi stream raw input fragments in `content` while in progress.
                outputText = nil
            } else {
                let rawOut = call["rawOutput"].flatMap { $0.isNull ? nil : $0 }
                let rawContentText = text(call["content"])
                let contentText: String?
                if rawOut == nil, let rawContentText, let input,
                   (try? JSONValue.parse(Data(rawContentText.utf8))) == input {
                    contentText = nil
                } else {
                    contentText = rawContentText
                }
                outputText = contentText
                    ?? rawOut?.string
                    ?? rawOut.flatMap { ProviderMapping.compactJSON($0) }
            }
            let resultSummary = outputText.map { ProviderMapping.summarize($0) }
            let server = mcpTarget?.server ?? ACPKiroSupport.mcpServerName(call)
            let resolvedTool = mcpTarget?.tool
                ?? (title.isEmpty ? (ACPKiroSupport.mcpToolID(call) ?? call["kind"]?.string ?? "tool") : title)
            return AgentItem(
                nativeID: id,
                kind: .toolCall,
                status: status,
                toolCall: ToolCallDetails(
                    server: server,
                    tool: resolvedTool,
                    argumentsSummary: argumentsSummary,
                    resultSummary: resultSummary
                )
            )
        }
    }

    private static func webSearchDetail(title: String, input: JSONValue?) -> (matched: Bool, query: String?) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bareTitle = trimmed.lowercased()
        let exactNames = ["web_search", "websearch", "search_web", "web search"]
        let prefixes = ["searched web for ", "searching web for ", "searched the web for ", "searching the web for "]
        var titleQuery: String?
        var matched = exactNames.contains(bareTitle)
        if !matched {
            for prefix in prefixes where bareTitle.hasPrefix(prefix) {
                matched = true
                let candidate = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { titleQuery = candidate }
                break
            }
        }
        guard matched else { return (false, nil) }
        for key in ["query", "q", "search_query"] {
            if let value = input?[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return (true, value)
            }
        }
        return (true, titleQuery)
    }

    static func command(_ call: JSONValue, contentFallback: Bool = false) -> String {
        for input in [call["rawInput"], call["args"]].compactMap({ $0 }) {
            for key in ["command", "CommandLine", "commandLine", "command_line", "cmd"] {
                guard let value = input[key] else { continue }
                if let str = value.string, !str.isEmpty { return str }
                if let arr = value.array {
                    let joined = arr.compactMap(\.string).joined(separator: " ")
                    if !joined.isEmpty { return joined }
                }
            }
            if let exe = input["executable"]?.string, !exe.isEmpty {
                let args = (input["args"]?.array ?? []).compactMap(\.string)
                return ([exe] + args).joined(separator: " ")
            }
        }
        // kimi's rawInput only lands once execution starts, but the permission
        // request already carries the verbatim command as its first text entry;
        // the agent's own words beat the bare tool name. Items in progress do
        // not use this fallback: their content can be raw input fragments.
        if contentFallback {
            for entry in call["content"]?.array ?? [] {
                if let text = entry["content"]?["text"]?.string ?? entry["text"]?.string, !text.isEmpty { return text }
            }
        }
        return call["title"]?.string ?? ""
    }

    static func text(_ content: JSONValue?) -> String? {
        let parts = (content?.array ?? []).compactMap { entry -> String? in
            if let direct = entry["content"]?["text"]?.string ?? entry["text"]?.string { return direct }
            let inner = entry["content"] ?? entry
            if inner["type"]?.string == "resource", let resText = inner["resource"]?["text"]?.string {
                return resText
            }
            if inner["type"]?.string == "resource_link" {
                return inner["name"]?.string ?? inner["uri"]?.string
            }
            return nil
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// A structured exit code when the agent reports one; agy 1.5.3 states it in the output text.
    static func exitCode(_ call: JSONValue, output: String?) -> Int32? {
        if let code = call["rawOutput"]?["exitCode"]?.int ?? call["rawOutput"]?["exit_code"]?.int { return Int32(clamping: code) }
        guard let output, let range = output.range(of: #"exited with code (-?\d+)"#, options: .regularExpression) else { return nil }
        return Int32(output[range].split(separator: " ").last ?? "")
    }

    static func changes(_ call: JSONValue, workspace: String) -> [FileChangeRecord] {
        let kind: FileChangeKind = switch call["kind"]?.string {
        case "delete": .delete
        case "move": .move
        default: .modify
        }
        let diffs = (call["content"]?.array ?? []).filter { $0["type"]?.string == "diff" }
        if !diffs.isEmpty {
            return diffs.compactMap { diff in
                guard let path = diff["path"]?.string else { return nil }
                let old = diff["oldText"]?.string ?? ""
                let new = diff["newText"]?.string ?? ""
                let (added, removed) = lineCounts(old: old, new: new)
                let isKiroNew = (diff["oldText"]?.string == "" && !new.isEmpty)
                let change: FileChangeKind = kind == .modify && ((diff["oldText"]?.isNull ?? true) || isKiroNew) ? .add : kind
                return FileChangeRecord(path: relative(path, workspace), kind: change, additions: added, deletions: removed)
            }
        }
        let locationPaths = (call["locations"]?.array ?? []).compactMap { $0["path"]?.string }
        if !locationPaths.isEmpty {
            return locationPaths.map { FileChangeRecord(path: relative($0, workspace), kind: kind) }
        }
        let rawInput = call["rawInput"] ?? call["args"]
        let rawPaths = ["path", "Path", "filePath", "file_path", "TargetFile", "targetFile", "filename", "file"]
            .compactMap { rawInput?[$0]?.string }
            .filter { !$0.isEmpty }
        var seenPaths = Set<String>()
        return rawPaths.compactMap { rawPath in
            let rel = relative(rawPath, workspace)
            guard seenPaths.insert(rel).inserted else { return nil }
            return FileChangeRecord(path: rel, kind: kind)
        }
    }

    /// Lines only in the new text and only in the old one; an empty side has no lines at all.
    static func lineCounts(old: String, new: String) -> (Int, Int) {
        func splitLines(_ text: String) -> [Substring] {
            guard !text.isEmpty else { return [] }
            let normalized = text.hasSuffix("\n") ? text.dropLast() : Substring(text)
            guard !normalized.isEmpty else { return [] }
            return normalized.split(separator: "\n", omittingEmptySubsequences: false)
        }
        var remaining: [Substring: Int] = [:]
        for line in splitLines(old) { remaining[line, default: 0] += 1 }
        var added = 0
        for line in splitLines(new) {
            if let count = remaining[line], count > 0 { remaining[line] = count - 1 } else { added += 1 }
        }
        return (added, remaining.values.reduce(0, +))
    }

    /// Workspace-relative when inside it; agents report `/tmp/…` for `/private/tmp/…`
    /// or `file://` URIs (Kiro).
    static func relative(_ rawPath: String, _ workspace: String) -> String {
        if let rel = WorkspacePathNormalizer.relativePath(rawPath, workspace: workspace) {
            return rel
        }
        if rawPath.hasPrefix("file://") {
            return URL(string: rawPath)?.path ?? String(rawPath.dropFirst("file://".count))
        }
        return rawPath
    }

    static func plan(_ entries: JSONValue?) -> [PlanDetails.Step] {
        (entries?.array ?? []).compactMap { entry in
            guard let text = entry["content"]?.string else { return nil }
            let status: PlanStepStatus = switch entry["status"]?.string {
            case "completed", "done": .completed
            case "in_progress", "inProgress": .inProgress
            default: .pending
            }
            return PlanDetails.Step(text: text, status: status)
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
            let rawHint = entry["input"]?["hint"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let inputHint = rawHint.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
            let meta = entry["_meta"]
            let cognitionCategory = meta?["cognition.ai/category"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSkill = meta?["scope"] != nil
                || meta?["path"]?.string?.hasSuffix("SKILL.md") == true
                || name.hasPrefix("skill:")
                || name.hasPrefix("$")
                || cognitionCategory?.caseInsensitiveCompare("skills") == .orderedSame
            commands.append(SlashCommandInfo(name: name, description: description, inputHint: inputHint, kind: isSkill ? .skill : .command))
        }
        return commands
    }
}
