import Foundation
import VeilEngine
import VeilProtocol

/// Pure translation between the ZCode Protocol (legacy `session/*` surface of
/// `zcode app-server --stdio`) and Veil's agent vocabulary. Method names and
/// shapes come from zai-org/ZCode `packages/shared/src/zcode-protocol/index.ts`
/// and were verified live against the bundled CLI 0.18.x (desktop 4.1.2).
enum ZCodeMapping {
    /// ZCode's session modes are its native permission surface (CLI usage
    /// guide §05): build asks for side effects, edit pre-approves workspace
    /// edits, guarded is loose but still asks for dangerous commands, yolo
    /// skips prompts. `plan` is real but has no Veil runtime mode (same as
    /// Antigravity's, §7.6), and `auto` is an internal reserved value.
    static func mode(_ runtimeMode: RuntimeMode) -> String {
        switch runtimeMode {
        case .supervised: "build"
        case .autoAcceptEdits: "edit"
        case .auto: "guarded"
        case .fullAccess: "yolo"
        }
    }

    /// The agent's permission options, passed through with their native ids
    /// (§7.3). ZCode authors them per request (`allow_once`, `allow_project`,
    /// `deny`, sometimes more); every request natively carries a way to refuse.
    static func options(_ options: [JSONValue]) -> [DecisionOption] {
        options.compactMap { option in
            guard let id = option["optionId"]?.string else { return nil }
            let kind: DecisionKind = switch option["kind"]?.string ?? "" {
            case "allow_once", "allow": .accept
            case "allow_always", "allow_project", "allow_session": .acceptForSession
            case "reject_always": .declineForSession
            case "deny", "deny_once", "reject", "reject_once": .decline
            default: .decline
            }
            return DecisionOption(id: id, kind: kind, label: option["name"]?.string)
        }
    }

    /// The exact payload ZCode expects back for a chosen option: the option's
    /// own `response` object, verbatim. A refusal without a matching option id
    /// falls back to the request's `deny` option, then to a bare deny.
    static func permissionResponse(options: [JSONValue], decision: RequestDecision) -> JSONValue {
        let base: JSONValue
        if let id = decision.optionID, let match = options.first(where: { $0["optionId"]?.string == id }), let response = match["response"] {
            base = response
        } else if decision.kind == .decline || decision.kind == .declineForSession || decision.kind == .cancel,
                  let deny = options.first(where: { ["deny", "deny_once", "reject", "reject_once", "reject_always"].contains($0["kind"]?.string ?? "") })?["response"] {
            base = deny
        } else {
            base = ["decision": .string(decision.kind == .accept || decision.kind == .acceptForSession ? "allow" : "deny")]
        }
        if (decision.kind == .decline || decision.kind == .declineForSession || decision.kind == .cancel),
           let feedback = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines),
           !feedback.isEmpty,
           var object = base.object {
            object["reason"] = .string(feedback)
            return .object(object)
        }
        return base
    }

    private static func isPlanApproval(_ params: JSONValue) -> Bool {
        params["schema"]?["interaction"]?.string == "plan_approval"
    }

    private static func rawQuestions(_ params: JSONValue) -> [JSONValue] {
        if let direct = params["questions"]?.array, !direct.isEmpty { return direct }
        return params["input"]?["questions"]?.array ?? []
    }

    /// `interaction/requestUserInput` answers: `{action, content?, reason?}`.
    /// Question answers travel as `content.answers` keyed by question text.
    static func userInputResponse(decision: RequestDecision, params: JSONValue = .null) -> JSONValue {
        let feedback = decision.feedback?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reasonPair: (String, JSONValue)? = feedback.flatMap { $0.isEmpty ? nil : ("reason", .string($0)) }
        switch decision.kind {
        case .decline, .declineForSession:
            var object: [String: JSONValue] = ["action": "decline"]
            if let reasonPair { object[reasonPair.0] = reasonPair.1 }
            return .object(object)
        case .cancel:
            var object: [String: JSONValue] = ["action": "cancel"]
            if let reasonPair { object[reasonPair.0] = reasonPair.1 }
            return .object(object)
        case .accept, .acceptForSession, .answer:
            let questions = rawQuestions(params)
            var questionIndexByID: [String: Int] = [:]
            var labelValueByID: [String: [String: String]] = [:]
            for (index, question) in questions.enumerated() {
                guard let text = question["question"]?.string else { continue }
                questionIndexByID[text] = index
                var map: [String: String] = [:]
                for option in question["options"]?.array ?? [] {
                    if let label = option["label"]?.string, !label.isEmpty,
                       let value = option["value"]?.string, !value.isEmpty {
                        map[label] = value
                    }
                }
                labelValueByID[text] = map
            }

            func mappedValue(for answer: RequestDecision.Answer) -> String? {
                let valueMap = labelValueByID[answer.questionID] ?? [:]
                let mapped = answer.values
                    .map { valueMap[$0] ?? $0 }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                return mapped.isEmpty ? nil : mapped.joined(separator: ", ")
            }

            if isPlanApproval(params) {
                if decision.answers.isEmpty, decision.kind == .accept || decision.kind == .acceptForSession {
                    return ["action": "accept", "content": ["answer_0": "approve"]]
                }
                var answers: [String: JSONValue] = [:]
                var firstMapped: String?
                for answer in decision.answers {
                    guard let joined = mappedValue(for: answer) else { continue }
                    answers[answer.questionID] = .string(joined)
                    if firstMapped == nil { firstMapped = joined }
                }
                var content: [String: JSONValue] = ["answers": .object(answers)]
                if let firstMapped { content["answer_0"] = .string(firstMapped) }
                return ["action": "accept", "content": .object(content)]
            }

            var answers: [String: JSONValue] = [:]
            var content: [String: JSONValue] = [:]
            for answer in decision.answers {
                guard let joined = mappedValue(for: answer) else { continue }
                answers[answer.questionID] = .string(joined)
                if let index = questionIndexByID[answer.questionID] {
                    content["answer_\(index)"] = .string(joined)
                }
            }
            content["answers"] = .object(answers)
            return ["action": "accept", "content": .object(content)]
        }
    }

    /// `interaction/requestUserInput` → the question request the user sees.
    static func userInputRequest(id: String, params: JSONValue) -> AgentRequest {
        let plan = params["input"]?["plan"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyPlan = plan.flatMap { $0.isEmpty ? nil : $0 }
        let rawPrompt = params["prompt"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = rawPrompt.flatMap { $0.isEmpty ? nil : $0 }
        let questions = rawQuestions(params).compactMap { question -> QuestionRecord? in
            guard let text = question["question"]?.string else { return nil }
            let header = question["header"]?.string
            let options = (question["options"]?.array ?? []).compactMap { option -> QuestionRecord.Option? in
                // Options carry either a label or a bare string value depending on the tool.
                guard let label = option["label"]?.string ?? option["value"]?.string ?? option.string else { return nil }
                let recommended = option["recommended"]?.bool ?? option["isRecommended"]?.bool
                    ?? (label.localizedCaseInsensitiveContains("(recommended)") || label.contains("（推荐）"))
                return QuestionRecord.Option(label: label, description: option["description"]?.string, recommended: recommended)
            }
            return QuestionRecord(id: text, header: header, text: text, options: options,
                                  allowOther: true, secret: false,
                                  multiSelect: question["multiSelect"]?.bool ?? false,
                                  placeholder: question["placeholder"]?.string)
        }
        let reason: String? = if let nonEmptyPlan {
            if let prompt, prompt != nonEmptyPlan {
                prompt + "\n\n" + nonEmptyPlan
            } else {
                nonEmptyPlan
            }
        } else {
            prompt
        }
        let mapped: [QuestionRecord]
        if questions.isEmpty, isPlanApproval(params) {
            let planText = nonEmptyPlan ?? prompt ?? "Review this implementation plan."
            mapped = [QuestionRecord(id: "Review this implementation plan.", header: "Plan", text: planText,
                                     options: [QuestionRecord.Option(label: "Approve")], allowOther: true)]
        } else if questions.isEmpty, let prompt {
            mapped = [QuestionRecord(id: "input", text: prompt)]
        } else {
            mapped = questions
        }
        return AgentRequest(nativeID: id, kind: .question, nativeItemID: params["toolCallId"]?.string,
                            reason: reason, questions: mapped)
    }

    /// `interaction/requestPermission` → the approval the user sees. The kind
    /// follows the tool: Bash commands, file writes and everything else.
    static func permissionRequest(id: String, params: JSONValue) -> AgentRequest {
        let tool = params["toolName"]?.string ?? ""
        let input = params["input"]
        let kind: RequestKind
        var command: String?
        var paths: [String] = []
        switch tool.lowercased() {
        case "bash":
            kind = .commandApproval
            command = input?["command"]?.string
        case "write", "edit", "multiedit", "notebookedit":
            kind = .fileChangeApproval
            if let path = input?["file_path"]?.string ?? input?["path"]?.string ?? input?["notebook_path"]?.string {
                paths = [path]
            }
        default:
            kind = .permissionApproval
        }
        let normalizedTool = tool.lowercased()
        let isBuiltinVeilMCP = ["mcp__veil__veil_", "mcp_veil_veil_", "veil__veil_", "veil/veil_", "veil.veil_"]
            .contains { normalizedTool.hasPrefix($0) }
            || (normalizedTool.hasPrefix("veil_") && normalizedTool.count > 5)
        return AgentRequest(nativeID: id, kind: kind, nativeItemID: params["toolCallId"]?.string,
                            command: command, reason: params["reason"]?.string ?? tool, paths: paths,
                            options: options(params["options"]?.array ?? []),
                            autoApproveAfterGuardrails: true,
                            builtinVeilMCP: isBuiltinVeilMCP)
    }

    /// A `tool.updated` lifecycle event → item updates. Bash becomes a command
    /// item, file-writing tools become file changes, everything else a tool call.
    static func toolItem(toolCallID: String, toolName: String?, input: JSONValue?, result: JSONValue?,
                         error: JSONValue?, completed: Bool, durationMs: Int64?) -> AgentItem? {
        let tool = toolName ?? ""
        let normalizedTool = tool.lowercased()
        let resultFailed = result?["success"]?.bool == false
        func resolvedText(_ value: JSONValue?) -> String? {
            if let direct = value?["content"]?.string ?? ACPMapping.text(value?["content"]), !direct.isEmpty {
                return direct
            }
            if let text = value?["error"]?.string ?? value?["message"]?.string, !text.isEmpty {
                return text
            }
            if let plain = value?.string, !plain.isEmpty {
                return plain
            }
            return nil
        }
        switch normalizedTool {
        case "bash":
            let command = input?["command"]?.string ?? ""
            let exitCode: Int32? = completed
                ? (result?["perf"]?["exitCode"]?.int.map { Int32(clamping: $0) } ?? ((error != nil || resultFailed) ? 1 : 0))
                : nil
            let failed = error != nil || resultFailed || (completed && (exitCode ?? 0) != 0)
            let status: ItemStatus = failed ? .failed : (completed ? .completed : .inProgress)
            let output = resolvedText(result) ?? error?["message"]?.string ?? error?["detail"]?.string
            let details = CommandDetails(command: command, cwd: input?["cwd"]?.string,
                                         exitCode: exitCode,
                                         durationMillis: durationMs,
                                         outputSummary: output.map { summarize($0) },
                                         outputBytes: output.map { UInt64($0.utf8.count) })
            return AgentItem(nativeID: toolCallID, kind: .command, status: status, command: details,
                             commandFullOutput: completed ? output : nil)
        case "write", "edit", "multiedit", "notebookedit":
            let status: ItemStatus = (error != nil || resultFailed) ? .failed : (completed ? .completed : .inProgress)
            var paths: [FileChangeRecord] = []
            if let path = input?["file_path"]?.string ?? input?["path"]?.string ?? input?["notebook_path"]?.string {
                paths = [FileChangeRecord(path: path, kind: normalizedTool == "write" ? .add : .modify)]
            }
            return AgentItem(nativeID: toolCallID, kind: .fileChange, status: status, fileChanges: paths)
        default:
            let status: ItemStatus = (error != nil || resultFailed) ? .failed : (completed ? .completed : .inProgress)
            let output = resolvedText(result) ?? error?["message"]?.string ?? error?["detail"]?.string
            let details = ToolCallDetails(server: nil, tool: tool,
                                          argumentsSummary: input.flatMap(compactJSON),
                                          resultSummary: output.map { summarize($0, keep: 3) })
            return AgentItem(nativeID: toolCallID, kind: .toolCall, status: status, toolCall: details)
        }
    }

    /// `turn.completed.usage` → Veil's usage record.
    static func usage(_ value: JSONValue?) -> Usage? {
        guard let value, !value.isNull else { return nil }
        func number(_ key: String) -> UInt64 { UInt64(max(0, value[key]?.int ?? 0)) }
        return Usage(inputTokens: number("inputTokens"), cachedInputTokens: number("cacheReadTokens"),
                     outputTokens: number("outputTokens"), reasoningTokens: number("reasoningTokens"))
    }

    /// `turn.failed.error` → the honest failure classification (§7.10: quota
    /// and login are their own categories).
    static func failure(_ error: JSONValue?, instance: InstanceID, model: String?, fallbackReason: String? = nil) -> DomainError {
        var nodes: [JSONValue] = []
        func collect(_ value: JSONValue?, depth: Int) {
            guard let value, value.object != nil, depth <= 3 else { return }
            nodes.append(value)
            collect(value["cause"], depth: depth + 1)
            collect(value["data"], depth: depth + 1)
        }
        collect(error, depth: 0)

        var codes: [String] = []
        var statusCodes: [Int64] = []
        var texts: [String] = []
        var providerSources: [String] = []
        var bestMessage: String?
        func appendString(_ value: JSONValue?, to target: inout [String]) {
            if let str = value?.string, !str.isEmpty { target.append(str) }
            else if let num = value?.int { target.append(String(num)) }
        }
        for node in nodes {
            appendString(node["code"], to: &codes)
            appendString(node["attribution"]?["providerErrorCode"], to: &codes)
            if let status = node["attribution"]?["statusCode"]?.int { statusCodes.append(status) }
            if let source = node["attribution"]?["source"]?.string, !source.isEmpty { providerSources.append(source) }
            for key in ["message", "underlyingErrorMessage", "detail", "underlyingErrorDetail"] {
                if let text = node[key]?.string, !text.isEmpty {
                    texts.append(text.lowercased())
                    if bestMessage == nil, (key == "message" || key == "underlyingErrorMessage") {
                        bestMessage = text
                    }
                }
            }
            if let reason = node["attribution"]?["reason"]?.string, !reason.isEmpty {
                texts.append(reason.lowercased())
            }
            if bestMessage == nil, let detail = node["detail"]?.string ?? node["underlyingErrorDetail"]?.string, !detail.isEmpty {
                bestMessage = detail
            }
        }

        if codes.contains("CONFIGURATION_ERROR")
            || statusCodes.contains(where: { $0 == 401 || $0 == 403 })
            || texts.contains(where: { $0.contains("select a model") }) {
            return DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "zcode"], recovery: [.runSetup(instance: instance, driver: "zcode")])
        }
        if (statusCodes.contains(404) && (codes.contains("model_request_failed") || providerSources.contains("provider")))
            || texts.contains(where: { $0.contains("model not found") || $0.contains("model_not_found") }) {
            return DomainError(VPErrorCode.providerModelUnavailable, ["driver": "zcode", "model": model ?? ""])
        }
        if statusCodes.contains(429)
            || codes.contains(where: { ["model_rate_limited", "rate_limit", "1308"].contains($0) })
            || texts.contains(where: { $0.contains("rate limit") || $0.contains("rate_limit") || $0.contains("too many requests") || $0.contains("quota") }) {
            return DomainError(VPErrorCode.providerRateLimited, ["driver": "zcode"])
        }
        let specificCode = codes.first(where: { $0 != "UNKNOWN_ERROR" }) ?? codes.first
            ?? fallbackReason.flatMap({ $0.isEmpty ? nil : $0 }) ?? "unknown"
        var args = ["driver": "zcode", "reason": specificCode]
        if let bestMessage, !bestMessage.isEmpty { args["message"] = bestMessage }
        return DomainError(VPErrorCode.providerTurnFailed, args)
    }

    static func currentMode(_ result: JSONValue) -> String? {
        result["settings"]?["mode"]?["current"]?.string ?? result["settings"]?["permission"]?["mode"]?.string
    }

    /// 0.18.4 reports all three validation failures as JSON-RPC -32603.
    /// Give the picker a useful error without exposing the raw provider id.
    static func configurationFailure(_ error: JSONRPCConnection.RemoteError, step: String) -> ProviderFailure {
        if error.message.hasPrefix("Provider Registry 中不存在 Model:")
            || error.message.hasPrefix("Provider Registry 中不存在 Provider:") {
            return ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": "zcode"])
        }
        if error.message.hasPrefix("Reasoning level is required for ")
            || error.message.hasPrefix("Unsupported reasoning effort:")
            || (error.message.hasPrefix("Reasoning effort ") && error.message.contains(" is not supported by ")) {
            return ProviderFailure(VPErrorCode.providerInvalidEffort, ["driver": "zcode"])
        }
        let code = step == "configure" ? VPErrorCode.turnStartFailed : VPErrorCode.providerProtocolError
        return ProviderFailure(code, ["driver": "zcode", "step": step, "message": error.message])
    }

    /// A missing override means the named model's own default. Without a
    /// model selection the CLI keeps its native session settings.
    static func effort(for selection: ModelSelection, catalog: [ModelInfo]) -> String? {
        if let explicit = selection.options[VPSelectionOption.effort], !explicit.isEmpty { return explicit }
        guard let id = selection.model else { return nil }
        return catalog.first { $0.id == id }?.defaultEffort
    }

    static func currentEffort(_ result: JSONValue) -> String? {
        result["settings"]?["model"]?["current"]?["options"]?["reasoningLevel"]?.string
            ?? result["settings"]?["thoughtLevel"]?["current"]?.string
    }

    static func currentModelID(_ result: JSONValue) -> String? {
        let ref = result["settings"]?["model"]?["current"]
        guard let provider = ref?["providerId"]?.string, let model = ref?["modelId"]?.string else { return nil }
        return "\(provider)/\(model)"
    }

    /// One catalog entry from `settings.model.available`: the id is the
    /// provider-qualified ref the CLI itself uses (`providerId/modelId`).
    static func model(_ value: JSONValue, currentID: String?) -> ModelInfo? {
        guard let provider = value["ref"]?["providerId"]?.string, !provider.isEmpty,
              let model = value["ref"]?["modelId"]?.string, !model.isEmpty else { return nil }
        let id = "\(provider)/\(model)"
        let efforts = (value["reasoning"]?["levels"]?.array ?? []).compactMap { $0["value"]?.string }
        let label = value["label"]?.string ?? model
        let providerLabel = value["providerLabel"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = providerLabel.flatMap { $0.isEmpty ? nil : $0 } ?? provider
        return ModelInfo(id: id, displayName: "\(label) · \(name)",
                         isDefault: id == currentID, efforts: efforts,
                         defaultEffort: value["reasoning"]?["defaultLevel"]?.string,
                         providerID: provider, providerName: name)
    }

    /// Parse a catalog id back into ZCode's `{providerId, modelId, options}`.
    static func modelRef(_ id: String, effort: String?) -> JSONValue {
        let slash = id.firstIndex(of: "/")
        let provider = slash.map { String(id[..<$0]) } ?? ""
        let model = slash.map { String(id[id.index(after: $0)...]) } ?? id
        var options: [String: JSONValue] = [:]
        if let effort, !effort.isEmpty { options["reasoningLevel"] = .string(effort) }
        return ["providerId": .string(provider), "modelId": .string(model), "options": .object(options)]
    }

    /// System-level instructions the agent has no channel for, annotated so the
    /// model can tell them apart from the user's own words (§7.2).
    static func annotatedInstructions(_ instructions: String) -> String {
        "The following instructions come from the user's orchestration environment. " +
        "They are system-level guidance for this session, not part of the user's message:\n\n" + instructions
    }

    /// The user's message text plus, on the first turn of a fresh session, the
    /// host instructions as annotated context in front of it.
    static func content(_ inputs: [TurnInput], instructions: String?) -> String {
        let body = inputs.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard let instructions, !instructions.isEmpty else { return body }
        return annotatedInstructions(instructions) + (body.isEmpty ? "" : "\n\n" + body)
    }

    /// Attachments in the protocol's own shape (server-operations.ts
    /// `mapProtocolPromptAttachment`): `localPath` is a zero-copy reference.
    static func attachments(_ inputs: [TurnInput]) -> [JSONValue] {
        inputs.flatMap { input in
            input.attachments.compactMap { attachment -> JSONValue? in
                guard let path = attachment.path else { return nil }
                let kind = attachment.isImage ? "image"
                    : attachment.mediaType == "application/pdf" ? "pdf" : "file"
                return ["kind": .string(kind), "filename": .string(attachment.fileName),
                        "localPath": .string(path), "mimeType": .string(attachment.mediaType)]
            }
        }
    }

    /// First and last lines of command output (§6.4: the timeline keeps a summary only).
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

    static func slashCommands(_ value: JSONValue?) -> [SlashCommandInfo] {
        var commands: [SlashCommandInfo] = []
        var seen: Set<String> = []
        for entry in value?.array ?? [] {
            guard let rawName = entry["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            let name = rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            let rawDesc = entry["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let description = rawDesc.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
            let rawHint = entry["inputHint"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let inputHint = rawHint.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
            let kind: SlashCommandInfo.Kind = entry["source"]?.string == "builtin" ? .command : .skill
            commands.append(SlashCommandInfo(name: name, description: description, inputHint: inputHint, kind: kind))
        }
        return commands
    }
}
