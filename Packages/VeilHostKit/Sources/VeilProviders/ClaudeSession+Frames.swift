import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

extension ClaudeSession {
    func handle(_ frame: JSONValue) {
        // Native children share stdout with the parent. Control requests still
        // go through the normal approval path, even when a child initiated them.
        let nested = frame["parent_tool_use_id"]?.string != nil || frame["agent_id"]?.string != nil
        if (nested || frame["type"] == "system"), frame["type"] != "control_request", frame["type"] != "control_cancel_request" {
            let (item, turn) = state.withLock { state in
                let item = state.children.claude(frame)
                return (item, item.flatMap { state.childTurns[$0.nativeID] } ?? state.turn)
            }
            if let item { emit(item.status == .inProgress ? .itemUpdated(item) : .itemCompleted(item), turn: turn) }
            if nested || item != nil { return }
        }
        switch frame["type"]?.string {
        case "control_request": controlRequest(frame)
        case "control_cancel_request":
            if let id = frame["request_id"]?.string {
                state.withLock { _ = $0.approvals.removeValue(forKey: id) }
                emit(.requestWithdrawn(nativeRequestID: id), turn: state.withLock(\.turn))
            }
        case "system":
            let subtype = frame["subtype"]?.string
            if subtype == "compact_boundary" {
                let postTokens = frame["compact_metadata"]?["post_tokens"]?.tokenCount
                let (turn, window) = state.withLock { state -> (String?, UInt64?) in
                    let window = state.lastContext?.usage.windowTokens
                    state.lastContext = nil
                    state.isCompacting = false
                    return (state.turn, window)
                }
                let post = postTokens.flatMap { $0 > 0 ? ContextUsage(usedTokens: $0, windowTokens: window) : nil }
                emit(.contextUpdated(post), turn: turn)
            } else if subtype == "api_retry" {
                let turn = state.withLock(\.turn)
                let retryID = state.withLock { state -> String in
                    let id = state.retryID ?? "upstream-retry-\(turn ?? "turn")"
                    state.retryID = id
                    return id
                }
                let summary = [frame["error"]?.string, frame["attempt"]?.int.map { "attempt \($0)" }]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                emit(.itemUpdated(AgentItem(nativeID: retryID, kind: .toolCall, status: .inProgress,
                                            toolCall: ToolCallDetails(tool: "retry", resultSummary: summary.isEmpty ? nil : summary))), turn: turn)
            } else if subtype == "status" {
                if frame["status"]?.string == "compacting" {
                    state.withLock { $0.isCompacting = true }
                } else if frame["compact_result"]?.string == "failed" {
                    let turn = state.withLock { state -> String? in
                        state.isCompacting = false
                        return state.turn
                    }
                    let msg = frame["compact_error"]?.string ?? "compaction_failed"
                    emit(.itemCompleted(AgentItem(nativeID: "compact-error-\(turn ?? "turn")", kind: .error, status: .failed, text: msg)), turn: turn)
                }
            } else if subtype == "init" {
                let shouldStart = state.withLock { state -> String? in
                    guard !state.turnStarted, let turn = state.turn else { return nil }
                    state.turnStarted = true
                    return turn
                }
                if let turn = shouldStart { emit(.turnStarted(nativeTurnID: turn), turn: turn) }
            }
            // The CLI can change mode itself.
            if let mode = frame["permissionMode"]?.string {
                state.withLock { $0.appliedMode = Self.reportedMode(mode) }
            }
        case "conversation_reset":
            let turn = state.withLock { state -> String? in
                state.lastContext = nil
                return state.turn
            }
            emit(.contextUpdated(nil), turn: turn)
        case "rate_limit_event":
            if let info = frame["rate_limit_info"],
               info["status"]?.string == "rejected",
               let date = UsageMapping.epoch(info["resetsAt"]) {
                state.withLock { $0.rateLimitResetAt = date }
            }
        case "command_lifecycle": commandLifecycle(frame)
        case "stream_event": streamEvent(frame)
        case "assistant": assistant(frame)
        case "user": toolResults(frame)
        case "result": result(frame)
        default: break
        }
    }

    private func settleRetry(turn: String?) {
        guard let retryID = state.withLock({ state -> String? in
            defer { state.retryID = nil }
            return state.retryID
        }) else { return }
        emit(.itemCompleted(AgentItem(nativeID: retryID, kind: .toolCall, status: .completed)), turn: turn)
    }

    private func commandLifecycle(_ frame: JSONValue) {
        guard frame["state"]?.string == "started" else { return }
        let shouldStart = state.withLock { state -> String? in
            guard !state.turnStarted, let turn = state.turn, frame["command_uuid"]?.string == turn else { return nil }
            state.turnStarted = true
            return turn
        }
        if let turn = shouldStart { emit(.turnStarted(nativeTurnID: turn), turn: turn) }
    }

    private func controlRequest(_ frame: JSONValue) {
        guard let id = frame["request_id"]?.string, let request = frame["request"] else { return }
        switch request["subtype"]?.string {
        case "can_use_tool":
            let input = request["input"] ?? .object([:])
            let toolName = request["tool_name"]?.string ?? ""
            state.withLock {
                $0.approvals[id] = PendingApproval(
                    subtype: "can_use_tool",
                    toolName: toolName,
                    toolUseID: request["tool_use_id"]?.string,
                    input: input,
                    permissionSuggestions: request["permission_suggestions"]?.array
                )
            }
            emit(.requestOpened(ClaudeMapping.approval(id: id, request: request, workspace: workspace)), turn: state.withLock(\.turn))
        case "elicitation":
            if let mapped = ClaudeMapping.elicitationRequest(id: id, request: request) {
                let props = request["requested_schema"]?["properties"]?.object
                    ?? request["requestedSchema"]?["properties"]?.object
                state.withLock {
                    $0.approvals[id] = PendingApproval(
                        subtype: "elicitation",
                        toolName: "elicitation",
                        input: request,
                        schemaProperties: props
                    )
                }
                emit(.requestOpened(mapped), turn: state.withLock(\.turn))
            } else {
                connection.controlResponse(requestID: id, response: ["action": "cancel"])
            }
        default:
            connection.controlError(requestID: id, message: "unsupported by Veil")
        }
    }

    private func streamEvent(_ frame: JSONValue) {
        guard let event = frame["event"], let eventType = event["type"]?.string else { return }
        let turn = state.withLock(\.turn)
        if eventType == "message_start" {
            settleRetry(turn: turn)
            let msg = event["message"]
            let id = msg?["id"]?.string ?? frame["api_message_id"]?.string ?? "message"
            let (dangling, liveContext) = state.withLock { state -> ([(id: String, kind: ItemKind)], ContextUsage?) in
                guard !id.isEmpty else { return ([], nil) }
                var closed: [(id: String, kind: ItemKind)] = []
                if let prev = state.streamMessageID, prev != id, let open = state.openStreamBlocks.removeValue(forKey: prev) {
                    for entry in open.values where entry.emitted {
                        closed.append((entry.id, entry.kind))
                    }
                }
                state.streamMessageID = id
                state.openStreamBlocks[id] = nil
                var context: ContextUsage?
                if let u = msg?["usage"] {
                    let snap = StreamUsageSnapshot(
                        inputTokens: u["input_tokens"]?.tokenCount,
                        cacheCreationTokens: u["cache_creation_input_tokens"]?.tokenCount,
                        cacheReadTokens: u["cache_read_input_tokens"]?.tokenCount,
                        outputTokens: u["output_tokens"]?.tokenCount
                    )
                    state.streamUsage[id] = snap
                    context = buildStreamContext(snap)
                }
                return (closed, context)
            }
            for entry in dangling {
                emit(.itemCompleted(AgentItem(nativeID: entry.id, kind: entry.kind, status: .completed)), turn: turn)
            }
            if let turn, let liveContext { publishContextIfChanged(liveContext, turn: turn) }
            return
        }
        if eventType == "message_delta" {
            let api = frame["api_message_id"]?.string ?? state.withLock(\.streamMessageID) ?? "message"
            if let out = event["usage"]?["output_tokens"]?.tokenCount {
                let liveContext = state.withLock { state -> ContextUsage? in
                    var snap = state.streamUsage[api] ?? StreamUsageSnapshot()
                    snap.outputTokens = out
                    state.streamUsage[api] = snap
                    return buildStreamContext(snap)
                }
                if let turn, let liveContext { publishContextIfChanged(liveContext, turn: turn) }
            }
            return
        }
        guard let index = event["index"]?.int else { return }
        let api = frame["api_message_id"]?.string ?? state.withLock(\.streamMessageID) ?? "message"
        let item = "claude-\(api)-\(index)"
        if eventType == "content_block_start", let blockType = event["content_block"]?["type"]?.string {
            let initialText: (kind: ItemKind, text: String)? = state.withLock { state in
                var list = state.streamedBlocks[api] ?? []
                if !list.contains(where: { $0.index == index }) {
                    list.append((index: index, type: blockType))
                    state.streamedBlocks[api] = list
                }
                if blockType == "text" || blockType == "thinking" {
                    let kind: ItemKind = blockType == "thinking" ? .reasoning : .assistantMessage
                    let initial = event["content_block"]?[blockType == "thinking" ? "thinking" : "text"]?.string
                    let hasInitial = initial.map { !$0.isEmpty } ?? false
                    state.openStreamBlocks[api, default: [:]][index] = (id: item, kind: kind, emitted: hasInitial)
                    if blockType == "text", hasInitial { state.emittedAssistantText = true }
                    if let initial, !initial.isEmpty {
                        return (kind, initial)
                    }
                }
                return nil
            }
            if let initialText {
                emit(.textDelta(nativeItemID: item, kind: initialText.kind, text: initialText.text), turn: turn)
            }
            return
        }
        if eventType == "content_block_stop" {
            let popped = state.withLock { $0.openStreamBlocks[api]?.removeValue(forKey: index) }
            if let popped, popped.emitted {
                emit(.itemCompleted(AgentItem(nativeID: popped.id, kind: popped.kind, status: .completed)), turn: turn)
            }
            return
        }
        guard eventType == "content_block_delta", let delta = event["delta"] else { return }
        let deltaType = delta["type"]?.string
        if (deltaType == nil || deltaType == "text_delta"), let text = delta["text"]?.string, !text.isEmpty {
            state.withLock { state in
                var list = state.streamedBlocks[api] ?? []
                if !list.contains(where: { $0.index == index }) {
                    list.append((index: index, type: "text"))
                    state.streamedBlocks[api] = list
                }
                state.openStreamBlocks[api, default: [:]][index] = (id: item, kind: .assistantMessage, emitted: true)
                state.emittedAssistantText = true
            }
            emit(.textDelta(nativeItemID: item, kind: .assistantMessage, text: text), turn: turn)
        } else if (deltaType == nil || deltaType == "thinking_delta"), let thinking = delta["thinking"]?.string, !thinking.isEmpty {
            state.withLock { state in
                var list = state.streamedBlocks[api] ?? []
                if !list.contains(where: { $0.index == index }) {
                    list.append((index: index, type: "thinking"))
                    state.streamedBlocks[api] = list
                }
                state.openStreamBlocks[api, default: [:]][index] = (id: item, kind: .reasoning, emitted: true)
            }
            emit(.textDelta(nativeItemID: item, kind: .reasoning, text: thinking), turn: turn)
        }
    }

    private func buildStreamContext(_ snap: StreamUsageSnapshot) -> ContextUsage? {
        let totalInput = (snap.inputTokens ?? 0) + (snap.cacheCreationTokens ?? 0) + (snap.cacheReadTokens ?? 0)
        guard totalInput > 0 else { return nil }
        return ContextUsage(usedTokens: totalInput + (snap.outputTokens ?? 0))
    }

    private func publishContextIfChanged(_ context: ContextUsage, turn: String) {
        let changed = state.withLock { state in
            let prev = state.lastContext?.usage
            if let prev, prev.usedTokens == context.usedTokens && (prev.windowTokens != nil || context.windowTokens == nil) {
                return false
            }
            var updated = context
            if updated.windowTokens == nil { updated.windowTokens = prev?.windowTokens }
            state.lastContext = (turn, updated)
            return true
        }
        if changed {
            let finalContext = state.withLock { $0.lastContext?.usage } ?? context
            emit(.contextUpdated(finalContext), turn: turn)
        }
    }

    private func assistant(_ frame: JSONValue) {
        if let uuid = frame["uuid"]?.string, !uuid.isEmpty {
            let duplicate = state.withLock { !$0.seenAssistantUUIDs.insert(uuid).inserted }
            if duplicate { return }
        }
        let isCompacting = state.withLock(\.isCompacting)
        if isCompacting, frame["local_command_source"] != nil { return }
        guard let blocks = frame["message"]?["content"]?.array else { return }
        let turn = state.withLock(\.turn)
        if frame["isSynthetic"]?.bool != true, frame["message"]?["model"] != "<synthetic>" {
            settleRetry(turn: turn)
        }
        if let err = frame["error"]?.string, !err.isEmpty {
            state.withLock { $0.blockedAssistantError = err }
        }
        // One response can be echoed for several content blocks. Subagents
        // have their own windows, and result.usage adds up every model call.
        if let turn, frame["parent_tool_use_id"]?.string == nil, frame["agent_id"]?.string == nil,
           let context = ClaudeMapping.context(frame) {
            publishContextIfChanged(context, turn: turn)
        }
        let api = frame["message"]?["id"]?.string ?? frame["uuid"]?.string ?? "message"
        var ordinalByType: [String: Int] = [:]
        func resolveBlockIndex(type: String) -> (index: Int64, reusedSnapshot: Bool) {
            let ordinal = ordinalByType[type, default: 0]
            ordinalByType[type] = ordinal + 1
            return state.withLock { state in
                let streamedMatching = (state.streamedBlocks[api] ?? []).filter { $0.type == type }
                if ordinal < streamedMatching.count {
                    let resolved = streamedMatching[ordinal].index
                    state.assistantBlockCounters[api] = max(state.assistantBlockCounters[api] ?? 0, resolved + 1)
                    return (resolved, false)
                }
                let prior = state.assignedBlockIndices[api]?[type] ?? []
                if ordinal < prior.count {
                    return (prior[ordinal], true)
                }
                let next = state.assistantBlockCounters[api] ?? 0
                state.assistantBlockCounters[api] = next + 1
                state.assignedBlockIndices[api, default: [:]][type, default: []].append(next)
                return (next, false)
            }
        }
        let toolUseMeta = frame["tool_use_meta"]
        for block in blocks {
            let blockType = block["type"]?.string ?? ""
            if blockType == "text" {
                let (index, reused) = resolveBlockIndex(type: "text")
                let id = "claude-\(api)-\(index)"
                let popped = state.withLock { state -> (id: String, kind: ItemKind, emitted: Bool)? in
                    guard state.openStreamBlocks[api]?[index]?.kind == .assistantMessage else { return nil }
                    return state.openStreamBlocks[api]?.removeValue(forKey: index)
                }
                if let text = block["text"]?.string, !text.isEmpty {
                    state.withLock { $0.emittedAssistantText = true }
                    emit(.itemCompleted(AgentItem(nativeID: id, kind: .assistantMessage, status: .completed, text: text)), turn: turn)
                } else if !reused, popped?.emitted == true {
                    emit(.itemCompleted(AgentItem(nativeID: id, kind: .assistantMessage, status: .completed)), turn: turn)
                }
            } else if blockType == "thinking" {
                let (index, reused) = resolveBlockIndex(type: "thinking")
                let id = "claude-\(api)-\(index)"
                let popped = state.withLock { state -> (id: String, kind: ItemKind, emitted: Bool)? in
                    guard state.openStreamBlocks[api]?[index]?.kind == .reasoning else { return nil }
                    return state.openStreamBlocks[api]?.removeValue(forKey: index)
                }
                if let text = block["thinking"]?.string, !text.isEmpty {
                    emit(.itemCompleted(AgentItem(nativeID: id, kind: .reasoning, status: .completed, text: text)), turn: turn)
                } else if !reused, popped?.emitted == true {
                    emit(.itemCompleted(AgentItem(nativeID: id, kind: .reasoning, status: .completed)), turn: turn)
                }
            } else if ["tool_use", "server_tool_use", "mcp_tool_use"].contains(blockType), let id = block["id"]?.string {
                let name = block["name"]?.string ?? "tool"
                if name == "Agent" || name == "Task" {
                    let item = state.withLock { state in
                        state.childTurns[id] = turn
                        return state.children.start(id: id, tool: name, input: block["input"], driver: "claude")
                    }
                    emit(.itemStarted(item), turn: turn)
                    continue
                }
                if name == "TodoWrite", let plan = ClaudeMapping.todoPlan(block["input"] ?? .object([:])) {
                    emit(.planUpdated(plan), turn: turn)
                }
                let item = ClaudeMapping.toolItem(id: id, block: block, status: .inProgress, meta: toolUseMeta)
                let input = block["input"] ?? .object([:])
                state.withLock {
                    $0.tools[id] = ToolState(kind: item.kind, name: name, input: input,
                                             command: input["command"]?.string ?? input["cmd"]?.string ?? input["script"]?.string,
                                             path: input["file_path"]?.string ?? input["notebook_path"]?.string
                                                 ?? input["path"]?.string ?? input["filename"]?.string)
                }
                emit(.itemStarted(item), turn: turn)
            } else if blockType.hasSuffix("_tool_result"), let id = block["tool_use_id"]?.string {
                let tool = state.withLock { $0.tools[id] }
                let content = block["content"]
                let errorCode = content?["error_code"]?.string
                let failed = block["is_error"]?.bool == true || (content?["type"]?.string?.hasSuffix("_tool_result_error") == true) || errorCode != nil
                let fullText = ClaudeMapping.fullResultText(content) ?? content.flatMap(ProviderMapping.compactJSON) ?? errorCode
                let summary = fullText.map { ProviderMapping.summarize($0) }
                let kind = tool?.kind ?? .toolCall
                var item = AgentItem(nativeID: id, kind: kind, status: failed ? .failed : .completed)
                if kind == .webSearch {
                    item.text = summary
                } else {
                    item.toolCall = ToolCallDetails(tool: tool?.name ?? "tool",
                                                    argumentsSummary: tool.flatMap { ClaudeMapping.summarize($0.input) },
                                                    resultSummary: summary)
                }
                emit(.itemCompleted(item), turn: turn)
            }
        }
    }

    private func toolResults(_ frame: JSONValue) {
        guard let content = frame["message"]?["content"]?.array else { return }
        let turn = state.withLock(\.turn)
        let toolResultBlocks = content.filter {
            let t = $0["type"]?.string
            return t == "tool_result" || t == "mcp_tool_result"
        }
        let frameResult = toolResultBlocks.count == 1 ? frame["tool_use_result"] : nil
        let resultMetas = frame["tool_result_meta"]?.array
        for (idx, block) in toolResultBlocks.enumerated() {
            guard let id = block["tool_use_id"]?.string else { continue }
            let metaKind = (idx < (resultMetas?.count ?? 0) ? resultMetas?[idx]["non_execution_kind"]?.string : nil)
                ?? frame["tool_result_meta"]?["non_execution_kind"]?.string
            let itemStatus: ItemStatus = switch metaKind {
            case "cancelled", "interrupted": .interrupted
            case "user-rejected": .declined
            default: block["is_error"]?.bool == true ? .failed : .completed
            }
            let failed = itemStatus == .failed || itemStatus == .interrupted || itemStatus == .declined
            let tool = state.withLock { $0.tools[id] }
            let fullText = ClaudeMapping.fullResultText(block["content"]) ?? ClaudeMapping.fullStructuredResult(frameResult)
            let text = fullText.map { ProviderMapping.summarize($0) }
            if let origin = state.withLock({ $0.childTurns[id] }) {
                let rawDelivery = frameResult?["content"]?.string ?? ACPMapping.text(frameResult?["content"])
                    ?? block["content"]?.string ?? ACPMapping.text(block["content"]) ?? text
                let delivery = rawDelivery.map(ClaudeMapping.stripSubagentWrappers)
                let background = ClaudeMapping.isAsyncSubagentAck(result: frameResult, fullText: fullText)
                let child = state.withLock { $0.children.result(id: id, text: delivery, failed: failed, background: background) }
                if let child { emit(child.status == .inProgress ? .itemUpdated(child) : .itemCompleted(child), turn: origin) }
                continue
            }
            let kind = tool?.kind ?? .toolCall
            var item = AgentItem(nativeID: id, kind: kind, status: itemStatus)
            switch kind {
            case .command:
                item.command = CommandDetails(command: tool?.command ?? "", outputSummary: text,
                                              outputBytes: fullText.map { UInt64($0.utf8.count) })
                item.commandFullOutput = fullText
            case .fileChange:
                item.fileChanges = [ClaudeMapping.fileChange(path: tool?.path, result: frameResult)]
            case .webSearch:
                item.text = text
            default:
                item.toolCall = ToolCallDetails(server: tool.flatMap { ClaudeMapping.mcpServerName(from: $0.name) },
                                                tool: tool?.name ?? "tool",
                                                argumentsSummary: tool.flatMap { ClaudeMapping.summarize($0.input) },
                                                resultSummary: text)
            }
            emit(.itemCompleted(item), turn: turn)
        }
    }

    private func result(_ frame: JSONValue) {
        if frame["origin"]?["kind"]?.string == "task-notification", frame["num_turns"]?.int == 0 {
            return
        }
        let activeTurn = state.withLock(\.turn)
        if let activeTurn, let uuids = frame["user_message_uuids"]?.array, !uuids.isEmpty,
           !uuids.contains(where: { $0.string == activeTurn }) {
            return
        }
        let (turn, staleApprovals, model, rateLimitResetAt, blockedError, wasCompacting, hadText) = state.withLock { state -> (String?, [String], String?, Date?, String?, Bool, Bool) in
            let currentTurn = state.turn
            let stale = Array(state.approvals.keys)
            state.turn = nil
            state.seenAssistantUUIDs = []
            state.streamedBlocks = [:]
            state.assignedBlockIndices = [:]
            state.assistantBlockCounters = [:]
            state.streamMessageID = nil
            state.openStreamBlocks = [:]
            state.streamUsage = [:]
            state.tools = [:]
            state.approvals = [:]
            state.children.pruneCompleted()
            let activeChildIDs = Set(state.children.children.keys)
            state.childTurns = state.childTurns.filter { activeChildIDs.contains($0.key) }
            let appliedModel = state.appliedModel
            let resetAt = state.rateLimitResetAt
            state.rateLimitResetAt = nil
            let blocked = state.blockedAssistantError
            state.blockedAssistantError = nil
            let compacting = state.isCompacting
            state.isCompacting = false
            let textEmitted = state.emittedAssistantText
            state.emittedAssistantText = false
            state.retryID = nil
            return (currentTurn, stale, appliedModel, resetAt, blocked, compacting, textEmitted)
        }
        for reqID in staleApprovals {
            connection.controlError(requestID: reqID, message: "Turn completed")
            emit(.requestWithdrawn(nativeRequestID: reqID), turn: turn)
        }
        if let usage = ClaudeMapping.usage(frame["usage"]) { emit(.usageUpdated(usage), turn: turn) }
        let outcome = ClaudeMapping.resultOutcome(frame, instance: instanceID, model: model,
                                                  rateLimitResetAt: rateLimitResetAt, blockedAssistantError: blockedError)
        if outcome == .completed, !hadText, !wasCompacting,
           let fallbackText = frame["result"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !fallbackText.isEmpty,
           frame["local_command"]?.string != "compact" {
            let msgID = "claude-result-\(turn ?? UUID().uuidString)"
            emit(.itemCompleted(AgentItem(nativeID: msgID, kind: .assistantMessage, status: .completed, text: fallbackText)), turn: turn)
        }
        if let modelWindow = ClaudeMapping.modelUsageWindow(frame["modelUsage"], preferredModel: model) {
            let updatedContext = state.withLock { state -> ContextUsage? in
                guard let last = state.lastContext, last.turn == turn, last.usage.windowTokens == nil else { return nil }
                var next = last.usage
                next.windowTokens = modelWindow
                state.lastContext = (last.turn, next)
                return next
            }
            if let updatedContext, outcome != .completed || !state.withLock(\.supportsContextSummary) {
                emit(.contextUpdated(updatedContext), turn: turn)
            }
        }
        emit(.turnCompleted(outcome), turn: turn)
        // The summary uses the last response and local estimates. Never run a
        // full /context analysis or hold the next queued turn for this read.
        if let turn, outcome == .completed, state.withLock({ $0.supportsContextSummary && $0.lastContext?.turn == turn }) {
            Task { [weak self] in
                guard let self, state.withLock({ !$0.closed && $0.lastContext?.turn == turn }),
                      let reply = try? await connection.control("get_context_usage", ["detail": "summary"], timeout: .seconds(3)),
                      let context = ClaudeMapping.contextSummary(reply),
                      state.withLock({ !$0.closed && $0.lastContext?.turn == turn }) else { return }
                emit(.contextUpdated(context), turn: turn)
            }
        }
    }
}
