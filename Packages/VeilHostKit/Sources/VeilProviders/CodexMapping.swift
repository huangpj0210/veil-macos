import Foundation
import VeilEngine
import VeilProtocol

/// Pure translation between `codex app-server` v2 messages and Veil's agent
/// vocabulary. Method names and shapes were checked against the JSON Schema
/// exported by codex-cli 0.147.0 (`codex app-server generate-json-schema`).
enum CodexMapping {
    struct PermissionPolicy: Equatable {
        var approvalPolicy: JSONValue
        var approval: String
        var reviewer: String
        var sandbox: String
        var sandboxPolicy: JSONValue
    }

    /// Unified four-tier Codex realization: a read-only sandbox is what makes
    /// Supervised ask about writes; workspace-write accepts ordinary edits;
    /// Auto keeps the same sandbox but routes review to Codex's auto reviewer.
    static func policy(_ mode: RuntimeMode) -> PermissionPolicy {
        switch mode {
        case .supervised:
            PermissionPolicy(approvalPolicy: "untrusted", approval: "untrusted", reviewer: "user", sandbox: "read-only", sandboxPolicy: ["type": "readOnly"])
        case .autoAcceptEdits:
            PermissionPolicy(approvalPolicy: "on-request", approval: "on-request", reviewer: "user", sandbox: "workspace-write", sandboxPolicy: ["type": "workspaceWrite"])
        case .auto:
            PermissionPolicy(approvalPolicy: "on-request", approval: "on-request", reviewer: "auto_review", sandbox: "workspace-write", sandboxPolicy: ["type": "workspaceWrite"])
        case .fullAccess:
            PermissionPolicy(approvalPolicy: ["granular": ["mcp_elicitations": true, "request_permissions": false, "rules": false, "sandbox_approval": false, "skill_approval": false]],
                             approval: "granular", reviewer: "user", sandbox: "danger-full-access", sandboxPolicy: ["type": "dangerFullAccess"])
        }
    }

    /// The agent's own `availableDecisions`, passed through (§7.3). Structured
    /// decisions (exec-policy or network amendments) are not offered yet. A way
    /// to refuse is always kept: `cancel` is part of every approval's enum.
    static func options(_ available: JSONValue?, fallback: [DecisionOption]) -> [DecisionOption] {
        guard let decisions = available?.array, !decisions.isEmpty else { return fallback }
        var mapped = decisions.compactMap { decision -> DecisionOption? in
            switch decision.string {
            case "accept": DecisionOption(id: "accept", kind: .accept)
            case "acceptForSession": DecisionOption(id: "acceptForSession", kind: .acceptForSession)
            case "decline": DecisionOption(id: "decline", kind: .decline)
            case "cancel": DecisionOption(id: "cancel", kind: .cancel)
            default: nil
            }
        }
        if !mapped.contains(where: { $0.kind == .decline || $0.kind == .cancel }) { mapped.append(DecisionOption(id: "cancel", kind: .cancel)) }
        return mapped
    }

    static let approvalOptions = [
        DecisionOption(id: "accept", kind: .accept), DecisionOption(id: "acceptForSession", kind: .acceptForSession),
        DecisionOption(id: "decline", kind: .decline), DecisionOption(id: "cancel", kind: .cancel),
    ]

    /// Maps a `ThreadItem` to an agent item. Returns nil for items Veil does not show.
    static func item(_ value: JSONValue, completed: Bool) -> AgentItem? {
        guard let id = value["id"]?.string, let type = value["type"]?.string else { return nil }
        let defaultStatus: ItemStatus = completed ? .completed : .inProgress
        switch type {
        case "agentMessage":
            return AgentItem(nativeID: id, kind: .assistantMessage, status: defaultStatus, text: value["text"]?.string)
        case "reasoning":
            return AgentItem(nativeID: id, kind: .reasoning, status: defaultStatus, text: reasoningText(value["summary"]))
        case "plan":
            return AgentItem(nativeID: id, kind: .plan, status: defaultStatus, plan: PlanDetails(explanation: value["text"]?.string, steps: []))
        case "commandExecution":
            let output = value["aggregatedOutput"]?.string
            let details = CommandDetails(command: value["command"]?.string ?? "", cwd: value["cwd"]?.string,
                                         exitCode: value["exitCode"]?.int.map { Int32(clamping: $0) }, durationMillis: value["durationMs"]?.int,
                                         outputSummary: output.map { summarize($0) }, outputBytes: output.map { UInt64($0.utf8.count) })
            return AgentItem(nativeID: id, kind: .command, status: status(value["status"]) ?? defaultStatus,
                             command: details, commandFullOutput: completed ? output : nil)
        case "fileChange":
            let changes = (value["changes"]?.array ?? []).compactMap(fileChange)
            return AgentItem(nativeID: id, kind: .fileChange, status: status(value["status"]) ?? defaultStatus, fileChanges: changes)
        case "mcpToolCall":
            let errorMessage = value["error"]?["message"]?.string ?? value["error"].flatMap { $0.isNull ? nil : compactJSON($0) }
            let resultSummary = errorMessage ?? value["result"].flatMap { $0.isNull ? nil : compactJSON($0) }
            let tool = ToolCallDetails(server: value["server"]?.string, tool: value["tool"]?.string ?? "",
                                       argumentsSummary: value["arguments"].flatMap(compactJSON),
                                       resultSummary: resultSummary)
            return AgentItem(nativeID: id, kind: .toolCall, status: status(value["status"]) ?? defaultStatus, toolCall: tool)
        case "dynamicToolCall":
            let contentItems = (value["contentItems"]?.array ?? []).compactMap { entry -> String? in
                switch entry["type"]?.string {
                case "inputText": return entry["text"]?.string
                case "inputImage": return entry["imageUrl"]?.string ?? "[image]"
                case "inputAudio": return "[audio]"
                default: return entry["text"]?.string
                }
            }
            let output = contentItems.isEmpty ? nil : summarize(contentItems.joined(separator: "\n"), keep: 5)
            let itemStatus: ItemStatus = if let success = value["success"]?.bool {
                success ? .completed : .failed
            } else {
                status(value["status"]) ?? defaultStatus
            }
            let tool = ToolCallDetails(server: value["namespace"]?.string, tool: value["tool"]?.string ?? "",
                                       argumentsSummary: value["arguments"].flatMap(compactJSON),
                                       resultSummary: output)
            return AgentItem(nativeID: id, kind: .toolCall, status: itemStatus, toolCall: tool)
        case "imageView":
            let tool = ToolCallDetails(tool: "imageView", argumentsSummary: value["path"]?.string)
            return AgentItem(nativeID: id, kind: .toolCall, status: status(value["status"]) ?? defaultStatus, toolCall: tool)
        case "imageGeneration":
            let args = value["revisedPrompt"]?.string ?? value["savedPath"]?.string
            let resultSummary = value["failure"]?.string ?? value["savedPath"]?.string
            let tool = ToolCallDetails(tool: "imageGeneration", argumentsSummary: args, resultSummary: resultSummary)
            return AgentItem(nativeID: id, kind: .toolCall, status: status(value["status"]) ?? defaultStatus, toolCall: tool)
        case "webSearch":
            return AgentItem(nativeID: id, kind: .webSearch, status: defaultStatus, text: webSearchText(value))
        default:
            return nil
        }
    }

    static func reasoningText(_ array: JSONValue?) -> String? {
        let parts = (array?.array ?? []).compactMap(\.string).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    static func reasoningContent(_ value: JSONValue) -> String? {
        reasoningText(value["content"])
    }

    /// Codex can send an empty display query even when the action has search
    /// terms. An empty completion must not erase a detail from item/started.
    private static func webSearchText(_ item: JSONValue) -> String? {
        func detail(_ value: JSONValue?) -> String? {
            guard let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }

        let primaryQuery = detail(item["query"])
        guard let action = item["action"] else { return primaryQuery }
        var parts: [String] = []
        if let primaryQuery { parts.append(primaryQuery) }
        switch action["type"]?.string {
        case "search":
            if primaryQuery == nil, let query = detail(action["query"]) { parts.append(query) }
            for extra in (action["queries"]?.array ?? []).compactMap(detail) where !parts.contains(extra) {
                parts.append(extra)
            }
        case "openPage":
            if parts.isEmpty, let url = detail(action["url"]) { return url }
        case "findInPage":
            if parts.isEmpty {
                parts = [action["pattern"], action["url"]].compactMap(detail)
            }
        default:
            break
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func status(_ value: JSONValue?) -> ItemStatus? {
        switch value?.string {
        case "inProgress": .inProgress
        case "completed": .completed
        case "failed": .failed
        case "declined": .declined
        default: nil
        }
    }

    static func fileChange(_ value: JSONValue) -> FileChangeRecord? {
        guard let path = value["path"]?.string else { return nil }
        let kind: FileChangeKind
        var movedFrom: String?
        switch value["kind"]?["type"]?.string {
        case "add": kind = .add
        case "delete": kind = .delete
        default:
            if let destination = value["kind"]?["move_path"]?.string {
                kind = .move
                movedFrom = path
                return FileChangeRecord(path: destination, kind: kind, additions: nil, deletions: nil, movedFrom: movedFrom).withStats(value["diff"]?.string)
            }
            kind = .modify
        }
        return FileChangeRecord(path: path, kind: kind, movedFrom: movedFrom).withStats(value["diff"]?.string)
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

    static func planSteps(_ value: JSONValue?) -> [PlanDetails.Step] {
        (value?.array ?? []).compactMap { step in
            guard let text = step["step"]?.string else { return nil }
            let status: PlanStepStatus = switch step["status"]?.string {
            case "completed": .completed
            case "inProgress": .inProgress
            default: .pending
            }
            return PlanDetails.Step(text: text, status: status)
        }
    }

    static func usage(_ value: JSONValue?) -> Usage? {
        guard let total = value?["total"] else { return nil }
        func number(_ key: String) -> UInt64 { UInt64(max(0, total[key]?.int ?? 0)) }
        return Usage(inputTokens: number("inputTokens"), cachedInputTokens: number("cachedInputTokens"), outputTokens: number("outputTokens"),
                     reasoningTokens: number("reasoningOutputTokens"))
    }

    static func outcome(_ turn: JSONValue?, instance: InstanceID, model: String? = nil,
                        rateLimitsSnapshot: JSONValue? = nil, cachedErrorMessage: String? = nil) -> TurnOutcome {
        switch turn?["status"]?.string {
        case "completed": return .completed
        case "interrupted": return .interrupted
        default:
            let error = turn?["error"]
            let info = error?["codexErrorInfo"]
            let infoName = info?.string ?? info?.object?.keys.sorted().first ?? "other"
            let rawMessage = error?["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let additional = error?["additionalDetails"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detailMessage = [additional, rawMessage, cachedErrorMessage]
                .compactMap { $0?.isEmpty == false ? $0 : nil }
                .first
            // Recorded on 0.147.0: an inaccessible model arrives as `other` with
            // the upstream JSON (code `model_not_found`) inside the message.
            if let message = rawMessage ?? detailMessage, message.contains("\"model_not_found\"") {
                return .failed(DomainError(VPErrorCode.providerModelUnavailable, ["driver": "codex", "model": model ?? ""]))
            }
            let isTooManyAttempts429 = infoName == "responseTooManyFailedAttempts"
                && info?["responseTooManyFailedAttempts"]?["httpStatusCode"]?.int == 429
            if ["usageLimitExceeded", "sessionBudgetExceeded", "rateLimitExceeded"].contains(infoName) || isTooManyAttempts429 {
                let resetAt = CodexApprovalAndResetSupport.snapshotResetAt(rateLimitsSnapshot)
                    ?? CodexApprovalAndResetSupport.parseResetAt(fromMessage: detailMessage ?? rawMessage)
                return .limited(resetAt: resetAt)
            }
            switch infoName {
            case "unauthorized":
                return .failed(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "codex"], recovery: [.runSetup(instance: instance, driver: "codex")]))
            default:
                var args = ["driver": "codex", "reason": infoName]
                if let detailMessage { args["message"] = detailMessage }
                return .failed(DomainError(VPErrorCode.providerTurnFailed, args))
            }
        }
    }

    static func isAutoApprovableElicitation(_ params: JSONValue) -> Bool {
        CodexMcpElicitation.isAutoApprovable(params)
    }

    /// Server-initiated requests that need a human.
    static func request(method: String, id: String, params: JSONValue, knownPaths: [String]) -> AgentRequest? {
        switch method {
        case "item/commandExecution/requestApproval":
            let hasNetwork = CodexApprovalAndResetSupport.hasNetworkApproval(params)
            return AgentRequest(nativeID: id, kind: .commandApproval, nativeItemID: params["itemId"]?.string, command: params["command"]?.string,
                                cwd: params["cwd"]?.string, reason: CodexApprovalAndResetSupport.commandReason(params),
                                options: options(params["availableDecisions"], fallback: approvalOptions),
                                autoApproveAfterGuardrails: !hasNetwork)
        case "item/fileChange/requestApproval":
            var paths = knownPaths
            if let grantRoot = params["grantRoot"]?.string, !grantRoot.isEmpty, !paths.contains(grantRoot) {
                paths.append(grantRoot)
            }
            return AgentRequest(nativeID: id, kind: .fileChangeApproval, nativeItemID: params["itemId"]?.string, reason: params["reason"]?.string,
                                paths: paths, options: options(params["availableDecisions"], fallback: approvalOptions),
                                autoApproveAfterGuardrails: true)
        case "item/permissions/requestApproval":
            let perm = CodexApprovalAndResetSupport.permissionsDetails(params["permissions"])
            let trimmedReason = params["reason"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = (trimmedReason?.isEmpty == false ? trimmedReason : nil) ?? perm.summary
            return AgentRequest(nativeID: id, kind: .permissionApproval, nativeItemID: params["itemId"]?.string, cwd: params["cwd"]?.string,
                                reason: reason, paths: perm.paths,
                                options: [DecisionOption(id: "turn", kind: .accept), DecisionOption(id: "session", kind: .acceptForSession),
                                          DecisionOption(id: "decline", kind: .decline)],
                                autoApproveAfterGuardrails: true)
        case "execCommandApproval":
            let command = (params["command"]?.array ?? []).compactMap(\.string).joined(separator: " ")
            return AgentRequest(nativeID: id, kind: .commandApproval, nativeItemID: params["callId"]?.string,
                                command: command.isEmpty ? nil : command, cwd: params["cwd"]?.string, reason: params["reason"]?.string,
                                options: approvalOptions, autoApproveAfterGuardrails: true)
        case "applyPatchApproval":
            let paths = Array((params["fileChanges"]?.object ?? [:]).keys).sorted()
            return AgentRequest(nativeID: id, kind: .fileChangeApproval, nativeItemID: params["callId"]?.string,
                                reason: params["reason"]?.string, paths: paths, options: approvalOptions, autoApproveAfterGuardrails: true)
        case "item/tool/requestUserInput":
            let questions = (params["questions"]?.array ?? []).compactMap { question -> QuestionRecord? in
                guard let qid = question["id"]?.string, let text = question["question"]?.string else { return nil }
                let options = (question["options"]?.array ?? []).compactMap { option -> QuestionRecord.Option? in
                    guard let label = option["label"]?.string else { return nil }
                    let recommended = option["recommended"]?.bool ?? option["isRecommended"]?.bool ?? isRecommendedLabel(label)
                    return QuestionRecord.Option(label: label, description: option["description"]?.string, recommended: recommended)
                }
                return QuestionRecord(id: qid, header: question["header"]?.string, text: text, options: options,
                                      allowOther: question["isOther"]?.bool ?? options.isEmpty,
                                      secret: question["isSecret"]?.bool ?? false,
                                      multiSelect: question["multiSelect"]?.bool ?? question["isMultiSelect"]?.bool ?? false,
                                      placeholder: question["placeholder"]?.string)
            }
            return AgentRequest(nativeID: id, kind: .question, nativeItemID: params["itemId"]?.string, questions: questions)
        case "mcpServer/elicitation/request":
            return CodexMcpElicitation.request(id: id, params: params)
        default:
            return nil
        }
    }

    private static func isRecommendedLabel(_ label: String) -> Bool {
        label.localizedCaseInsensitiveContains("(recommended)") || label.contains("（推荐）")
    }

    /// The JSON-RPC result for a decision. Every request can be declined.
    static func response(method: String, params: JSONValue, decision: RequestDecision) -> JSONValue {
        let accepted = decision.kind == .accept || decision.kind == .acceptForSession || decision.kind == .answer
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            // Without a native option id, a plain refusal becomes `cancel` when
            // the agent did not offer `decline` for this request.
            let available = Set((params["availableDecisions"]?.array ?? []).compactMap(\.string))
            let mapped: String = switch decision.kind {
            case .accept, .answer: "accept"
            case .acceptForSession: "acceptForSession"
            case .decline, .declineForSession: available.isEmpty || available.contains("decline") ? "decline" : "cancel"
            case .cancel: "cancel"
            }
            return ["decision": .string(decision.optionID ?? mapped)]
        case "execCommandApproval", "applyPatchApproval":
            let mapped: String = switch decision.kind {
            case .accept, .answer: "approved"
            case .acceptForSession: "approved_for_session"
            case .decline, .declineForSession: "denied"
            case .cancel: "abort"
            }
            return ["decision": .string(mapped)]
        case "item/permissions/requestApproval":
            guard accepted else { return ["permissions": .object([:])] }
            return ["permissions": params["permissions"] ?? .object([:]), "scope": decision.kind == .acceptForSession ? "session" : "turn"]
        case "item/tool/requestUserInput":
            guard accepted else { return ["answers": .object([:])] }
            var answers: [String: JSONValue] = [:]
            for answer in decision.answers { answers[answer.questionID] = ["answers": .array(answer.values.map(JSONValue.string))] }
            return ["answers": .object(answers)]
        case "mcpServer/elicitation/request":
            return CodexMcpElicitation.response(params: params, decision: decision)
        default:
            return .object([:])
        }
    }

    /// One `model/list` entry (0.147.0 `Model`). Hidden models are kept and
    /// flagged: the agent leaves them out of its default list only.
    static func model(_ value: JSONValue) -> ModelInfo? {
        guard let id = value["model"]?.string ?? value["id"]?.string else { return nil }
        let efforts = (value["supportedReasoningEfforts"]?.array ?? []).compactMap { $0["reasoningEffort"]?.string ?? $0.string }
        var tiers = (value["serviceTiers"]?.array ?? []).compactMap { tier -> ModelInfo.ServiceTier? in
            guard let id = tier["id"]?.string, !id.isEmpty else { return nil }
            return ModelInfo.ServiceTier(id: id, displayName: tier["name"]?.string, description: tier["description"]?.string)
        }
        if tiers.isEmpty, let legacy = value["additionalSpeedTiers"]?.array {
            tiers = legacy.compactMap { entry -> ModelInfo.ServiceTier? in
                guard let id = entry.string, !id.isEmpty else { return nil }
                return ModelInfo.ServiceTier(id: id)
            }
        }
        return ModelInfo(id: id, displayName: value["displayName"]?.string, isDefault: value["isDefault"]?.bool ?? false, efforts: efforts,
                         defaultEffort: value["defaultReasoningEffort"]?.string, hidden: value["hidden"]?.bool ?? false,
                         serviceTiers: tiers, defaultServiceTier: value["defaultServiceTier"]?.string)
    }

    /// Keep only the plan, limits, credits, reset credits and resolved display identity.
    /// Never retain the account id alongside tokens or raw email in persisted storage (§7.3 C2).
    static func account(_ read: JSONValue?, limits: JSONValue?) -> AccountInfo? {
        guard let account = read?["account"], let type = account["type"]?.string else { return nil }
        let kind = switch type {
        case "apiKey": "api_key"
        case "amazonBedrock": "amazon_bedrock"
        default: type
        }
        let main = limits?["rateLimits"]
        let buckets = limits?["rateLimitsByLimitId"]?.object ?? [:]
        let primary = buckets["codex"] ?? main
        let rawPlan = (primary?["planType"]?.string ?? main?["planType"]?.string ?? account["planType"]?.string)
        let plan = rawPlan.flatMap { $0 == "unknown" ? nil : $0 }
        let workspaceName = account["workspaceName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedWorkspace = workspaceName?.isEmpty == false ? workspaceName : nil
        let mainID = main?["limitId"]?.string ?? "codex"
        var usage = windows(primary, scope: nil, plan: plan)
        for id in buckets.keys.sorted() where id != "codex" && id != mainID {
            guard let bucket = buckets[id], bucket != main else { continue }
            usage += windows(bucket, scope: bucket["limitName"]?.string ?? id, plan: plan)
        }
        if buckets["codex"] != nil, let main, main["limitId"]?.string != "codex" {
            usage += windows(main, scope: main["limitName"]?.string ?? main["limitId"]?.string, plan: plan)
        }
        let credits = creditBalance(primary?["credits"]) ?? creditBalance(main?["credits"])
        let resetCredits = parseResetCredits(limits?["rateLimitResetCredits"])
        let identity = AccountIdentity.resolve(
            email: account["email"]?.string,
            username: resolvedWorkspace,
            id: read?["userId"]?.string ?? limits?["accountId"]?.string
        )
        return AccountInfo(
            kind: kind,
            plan: plan,
            usage: usage,
            credits: credits,
            accountName: identity?.name,
            accountNameKind: identity?.kind,
            workspaceName: resolvedWorkspace,
            resetCredits: resetCredits,
            layout: .cadenceArcs,
            accent: .emerald
        )
    }

    private static func parseResetCredits(_ value: JSONValue?) -> AccountInfo.ResetCredits? {
        guard let value, value.object != nil else { return nil }
        let items: [AccountInfo.ResetCredit] = (value["credits"]?.array ?? []).compactMap { entry in
            if let status = entry["status"]?.string?.lowercased(), status != "available" {
                return nil
            }
            let title = entry["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (title?.isEmpty == false ? title : nil) ?? "Full reset"
            return AccountInfo.ResetCredit(title: resolvedTitle, expiresAt: UsageMapping.epoch(entry["expiresAt"]))
        }
        let rawCount = value["availableCount"]?.int.map { max(0, Int($0)) }
        let count = rawCount ?? items.count
        guard count > 0 || !items.isEmpty else { return nil }
        return AccountInfo.ResetCredits(availableCount: count, items: items)
    }

    private static func windows(_ snapshot: JSONValue?, scope: String?, plan: String? = nil) -> [AccountInfo.UsageWindow] {
        guard let snapshot else { return [] }
        let resolvedPlan = (snapshot["planType"]?.string ?? plan)?.lowercased()
        var rows = ["primary", "secondary"].compactMap { key -> AccountInfo.UsageWindow? in
            guard let window = snapshot[key], let used = UsageMapping.usedPercent(window["usedPercent"]).map({ min(100, $0) }) else { return nil }
            let explicitMinutes = window["windowDurationMins"]?.int.flatMap { $0 > 0 ? Int($0) : nil }
            let windowMinutes: Int?
            let windowKind: AccountInfo.UsageWindow.Kind?
            if let explicitMinutes {
                windowMinutes = explicitMinutes
                windowKind = nil
            } else if key == "primary" {
                if resolvedPlan == "free" || resolvedPlan == "go" {
                    windowMinutes = nil
                    windowKind = .monthly
                } else {
                    windowMinutes = 300
                    windowKind = nil
                }
            } else {
                windowMinutes = 10080
                windowKind = nil
            }
            return .init(usedPercent: used, windowMinutes: windowMinutes,
                         resetsAt: UsageMapping.epoch(window["resetsAt"]), scope: scope, kind: windowKind)
        }
        if let cap = snapshot["individualLimit"], let limit = cap["limit"]?.string, limit != "unlimited" {
            let rawRemaining: Double? = switch cap["remainingPercent"] {
            case let .int(n): Double(n)
            case let .double(d) where d.isFinite: d
            default: nil
            }
            if let rawRemaining {
                let clamped = max(0, min(100, rawRemaining))
                rows.append(.init(usedPercent: 100 - clamped, resetsAt: UsageMapping.epoch(cap["resetsAt"]), scope: scope, kind: .spending))
            }
        }
        return rows
    }

    private static func creditBalance(_ value: JSONValue?) -> AccountInfo.CreditBalance? {
        guard let value, let unlimited = value["unlimited"]?.bool, let available = value["hasCredits"]?.bool else { return nil }
        let amount = value["balance"]?.string.flatMap { text in
            text.utf8.count <= 48 && text.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil ? text : nil
        }
        return .init(amount: amount, unlimited: unlimited, hasCredits: available)
    }

    /// `turn/start` overrides from the thread's selection; each applies to
    /// this turn and the ones after it. `serviceTier` is a double option in
    /// 0.147.0: absent keeps the current tier, `null` returns to standard.
    static func selectionParams(_ selection: ModelSelection) -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let model = selection.model { params["model"] = .string(model) }
        if let effort = selection.options[VPSelectionOption.effort], !effort.isEmpty { params["effort"] = .string(effort) }
        if let tier = selection.options[VPSelectionOption.serviceTier] { params["serviceTier"] = tier.isEmpty ? .null : .string(tier) }
        return params
    }

    /// Text, then skills (`UserInput.skill`) and attachments (`localImage` / `mention`).
    /// Leading `/<skill>` (or `$<skill>`) matching an advertised Codex skill emits
    /// a structured `SkillUserInput` and rewrites `/<skill>` to `$<skill>`.
    static func input(_ items: [TurnInput], skills: [String: CodexSkillEntry] = [:]) -> JSONValue {
        .array(items.flatMap { item -> [JSONValue] in
            var result: [JSONValue] = []
            var resolvedText = item.text
            var matchedSkill: CodexSkillEntry?
            if item.handoffFrom == nil, !skills.isEmpty,
               let match = leadingSkillInvocation(in: item.text),
               let skill = skills[match.token.lowercased()] {
                matchedSkill = skill
                if match.prefix == "/" {
                    resolvedText.replaceSubrange(match.prefixAndTokenRange, with: "$\(skill.name)")
                }
            }
            if !resolvedText.isEmpty {
                result.append(["type": "text", "text": .string(resolvedText)])
            }
            if let matchedSkill {
                result.append(["type": "skill", "name": .string(matchedSkill.name), "path": .string(matchedSkill.path)])
            }
            result += item.attachments.compactMap { attachment -> JSONValue? in
                guard let path = attachment.path else { return nil }
                if attachment.isImage { return ["type": "localImage", "path": .string(path)] }
                return ["type": "mention", "name": .string(attachment.fileName), "path": .string(path)]
            }
            return result
        })
    }

    private static func leadingSkillInvocation(in text: String) -> (prefix: Character, token: String, prefixAndTokenRange: Range<String.Index>)? {
        guard let firstNonSpace = text.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) else { return nil }
        let prefix = text[firstNonSpace]
        guard prefix == "/" || prefix == "$" else { return nil }
        let tokenStart = text.index(after: firstNonSpace)
        let tokenEnd = text[tokenStart...].firstIndex(where: { $0.isWhitespace || $0.isNewline }) ?? text.endIndex
        guard tokenStart < tokenEnd else { return nil }
        let token = String(text[tokenStart..<tokenEnd])
        guard !token.contains("/") else { return nil }
        return (prefix, token, firstNonSpace..<tokenEnd)
    }

    /// Parses `skills/list` entries from `codex app-server`.
    static func skills(_ result: JSONValue?) -> [CodexSkillEntry] {
        var entries: [CodexSkillEntry] = []
        var seen: Set<String> = []
        for group in result?["data"]?.array ?? [] {
            for raw in group["skills"]?.array ?? [] {
                guard raw["enabled"]?.bool != false,
                      let name = raw["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                      let path = raw["path"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
                    continue
                }
                let key = name.lowercased()
                guard seen.insert(key).inserted else { continue }
                let rawDescription = raw["interface"]?["shortDescription"]?.string
                    ?? raw["shortDescription"]?.string
                    ?? raw["description"]?.string
                let trimmed = rawDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
                let description = trimmed.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
                let scope = raw["scope"]?.string ?? ""
                entries.append(CodexSkillEntry(name: name, path: path, description: description, scope: scope))
            }
        }
        return entries
    }

    static func slashCommands(_ skills: [CodexSkillEntry]) -> [SlashCommandInfo] {
        skills.map { SlashCommandInfo(name: $0.name, description: $0.description, kind: .skill) }
    }
}

struct CodexSkillEntry: Sendable, Equatable {
    var name: String
    var path: String
    var description: String?
    var scope: String
}

extension FileChangeRecord {
    func withStats(_ diff: String?) -> FileChangeRecord {
        guard let diff else { return self }
        var copy = self
        if (kind == .add || kind == .delete)
            && !diff.hasPrefix("--- ") && !diff.hasPrefix("+++ ") && !diff.hasPrefix("@@ ") {
            if diff.isEmpty {
                copy.additions = 0
                copy.deletions = 0
                return copy
            }
            var lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.last?.isEmpty == true { lines.removeLast() }
            let count = lines.count
            copy.additions = kind == .add ? count : 0
            copy.deletions = kind == .delete ? count : 0
            return copy
        }
        var additions = 0, deletions = 0
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+"), !line.hasPrefix("+++") { additions += 1 }
            if line.hasPrefix("-"), !line.hasPrefix("---") { deletions += 1 }
        }
        copy.additions = additions
        copy.deletions = deletions
        return copy
    }
}
