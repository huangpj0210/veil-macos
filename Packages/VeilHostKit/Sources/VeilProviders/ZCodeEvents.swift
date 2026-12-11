import Foundation
import os
import VeilEngine
import VeilProtocol

/// The app-server subscription and standalone stream-json use the same
/// event vocabulary. Permission requests remain on the interactive transport.
final class ZCodeEvents: Sendable {
    private struct State {
        var activeTurnID: String?
        var ignoredTurnIDs: Set<String> = []
        var text: [String: String] = [:]
        /// Streamed text/reasoning items never get a part-level completion on
        /// the `desktop-continuous` stream; `turn.completed` closes them.
        var openItems: [(id: String, kind: ItemKind)] = []
        var tools: [String: (name: String, input: JSONValue?)] = [:]
        var startedItems: Set<String> = []
        var completedTools: Set<String> = []
        var children = AgentTools()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    private func rememberIgnoredTurn(_ turn: String?) {
        guard let turn else { return }
        state.withLock { state in
            if state.ignoredTurnIDs.count > 64 { state.ignoredTurnIDs.removeAll() }
            state.ignoredTurnIDs.insert(turn)
        }
    }

    private func isForeignOrIgnoredTurn(_ turn: String?) -> Bool {
        guard let turn else { return false }
        return state.withLock { state in
            state.ignoredTurnIDs.contains(turn) || (state.activeTurnID != nil && turn != state.activeTurnID)
        }
    }

    /// ZCode uses one message id for both streams. Veil keys a timeline
    /// item by native id within its turn, so each stream needs its own id.
    private func textItemID(_ messageID: String, kind: ItemKind) -> String {
        kind == .reasoning ? messageID + "-reasoning" : messageID
    }

    private func finishOpenItems(kinds: Set<ItemKind>, excluding: String? = nil, turn: String?, deliver: (SessionEvent) -> Void) {
        let finished = state.withLock { state -> [(id: String, kind: ItemKind)] in
            var removed: [(id: String, kind: ItemKind)] = []
            state.openItems.removeAll { entry in
                guard kinds.contains(entry.kind), entry.id != excluding else { return false }
                removed.append(entry)
                return true
            }
            return removed
        }
        for item in finished {
            deliver(SessionEvent(.itemCompleted(AgentItem(nativeID: item.id, kind: item.kind, status: .completed)), nativeTurnID: turn))
        }
    }

    func handle(_ envelope: JSONValue, instance: InstanceID, model: String?, deliver: (SessionEvent) -> Void) {
        func emit(_ event: AgentEvent, turn: String?) { deliver(SessionEvent(event, nativeTurnID: turn)) }
        let turn = envelope["turnId"]?.string
        let payload = envelope["payload"]
        switch envelope["type"]?.string ?? "" {
        case "turn.started":
            if payload?["inputSource"]?.string == "background_task" {
                rememberIgnoredTurn(turn)
                return
            }
            let accepted = state.withLock { state -> Bool in
                if let active = state.activeTurnID, let turn, turn != active {
                    if state.ignoredTurnIDs.count > 64 { state.ignoredTurnIDs.removeAll() }
                    state.ignoredTurnIDs.insert(turn)
                    return false
                }
                if state.activeTurnID == nil { state.activeTurnID = turn }
                return true
            }
            guard accepted else { return }
            emit(.turnStarted(nativeTurnID: turn), turn: turn)
        case "session.updated":
            guard !isForeignOrIgnoredTurn(turn) else { return }
            // The request telemetry echoes usage without a window immediately
            // before the main response summary. Only publish the summary.
            if payload?["querySource"]?.string == "main_turn", payload?["type"] != "model_request_completed",
               let context = ContextUsage.request(payload?["usage"], window: payload?["contextWindow"]) {
                emit(.contextUpdated(context), turn: turn)
            }
        case "model.streaming":
            guard !isForeignOrIgnoredTurn(turn) else { return }
            guard let kind = payload?["kind"]?.string else { return }
            if kind == "tool_call" || kind == "tool_input_start" {
                // The input is omitted from `tool.updated` (inputRef: model_stream);
                // the model stream's final `tool_call` carries it whole.
                if let toolCallID = payload?["toolCallId"]?.string {
                    state.withLock { state in
                        let existing = state.tools[toolCallID]
                        state.tools[toolCallID] = (payload?["toolName"]?.string ?? existing?.name ?? "",
                                                   payload?["input"] ?? existing?.input)
                    }
                }
                return
            }
            guard let delta = payload?["delta"], !delta.isNull,
                  let text = delta.string, !text.isEmpty,
                  let messageID = payload?["assistantMessageId"]?.string else { return }
            guard kind == "text_delta" || kind == "reasoning_delta" else { return }
            let itemKind: ItemKind = kind == "reasoning_delta" ? .reasoning : .assistantMessage
            let itemID = textItemID(messageID, kind: itemKind)
            if itemKind == .assistantMessage {
                finishOpenItems(kinds: [.reasoning], turn: turn, deliver: deliver)
            } else {
                finishOpenItems(kinds: [.reasoning], excluding: itemID, turn: turn, deliver: deliver)
            }
            state.withLock { state in
                if !state.openItems.contains(where: { $0.id == itemID }) {
                    state.openItems.append((itemID, itemKind))
                }
                state.text[itemID, default: ""] += text
            }
            emit(.textDelta(nativeItemID: itemID, kind: itemKind, text: text), turn: turn)
        case "part.upserted", "part.started":
            guard !isForeignOrIgnoredTurn(turn) else { return }
            guard let part = payload?["part"], let type = part["type"]?.string else { return }
            let messageID = part["messageId"]?.string ?? part["id"]?.string ?? ""
            guard !messageID.isEmpty, type == "text" || type == "reasoning",
                  let text = part["text"]?.string, !text.isEmpty else { return }
            let itemKind: ItemKind = type == "reasoning" ? .reasoning : .assistantMessage
            let itemID = textItemID(messageID, kind: itemKind)
            let streamed = state.withLock { state in
                state.openItems.removeAll { $0.id == itemID }
                return state.text.removeValue(forKey: itemID)
            }
            // A full part may echo or correct its own stream.
            emit(.itemCompleted(AgentItem(nativeID: itemID, kind: itemKind, status: .completed,
                                          text: streamed == text ? nil : text)), turn: turn)
        case "permission.requested":
            guard !isForeignOrIgnoredTurn(turn) else { return }
            if let toolCallID = payload?["toolCallId"]?.string {
                state.withLock { state in
                    let existing = state.tools[toolCallID]
                    let input = payload?["input"].flatMap { $0.isNull ? nil : $0 } ?? existing?.input
                    state.tools[toolCallID] = (payload?["toolName"]?.string ?? existing?.name ?? "", input)
                }
            }
        case "tool.updated":
            guard let kind = payload?["kind"]?.string else { return }
            if let payload, payload["source"] == "subagent" {
                if let child = state.withLock({ $0.children.zcode(payload) }) { emit(.itemUpdated(child), turn: turn) }
                return
            }
            guard !isForeignOrIgnoredTurn(turn) else { return }
            if kind == "batch" {
                let batchIDs = payload?["toolCallIds"]?.array?.compactMap(\.string) ?? []
                let errorCount = payload?["errorCount"]?.int ?? 0
                let batchError: JSONValue? = errorCount > 0 ? ["message": "failed"] : nil
                for bid in batchIDs {
                    let candidate = state.withLock { state -> (name: String, input: JSONValue?)? in
                        guard state.startedItems.contains(bid), !state.completedTools.contains(bid) else { return nil }
                        let tool = state.tools[bid] ?? ("", nil)
                        // Background Agent calls intentionally stay in progress until their result arrives.
                        guard tool.name != "Agent" else { return nil }
                        state.completedTools.insert(bid)
                        return tool
                    }
                    guard let tool = candidate,
                          let item = ZCodeMapping.toolItem(toolCallID: bid, toolName: tool.name, input: tool.input,
                                                           result: nil, error: batchError, completed: true, durationMs: nil)
                    else { continue }
                    emit(.itemCompleted(item), turn: turn)
                }
                return
            }
            guard let toolCallID = payload?["toolCallId"]?.string else { return }
            switch kind {
            case "scheduled", "started":
                if let input = payload?["input"], !input.isNull {
                    state.withLock { state in
                        let existing = state.tools[toolCallID]
                        state.tools[toolCallID] = (payload?["toolName"]?.string ?? existing?.name ?? "", input)
                    }
                }
                let already = state.withLock { state -> Bool in
                    if state.startedItems.contains(toolCallID) { return true }
                    state.startedItems.insert(toolCallID)
                    return false
                }
                let tool = state.withLock { $0.tools[toolCallID] } ?? (payload?["toolName"]?.string ?? "", nil)
                if already {
                    if let input = payload?["input"], !input.isNull {
                        if tool.name == "Agent" {
                            let child = state.withLock { $0.children.start(id: toolCallID, tool: tool.name, input: input, driver: "zcode") }
                            emit(.itemUpdated(child), turn: turn)
                        } else if let item = ZCodeMapping.toolItem(toolCallID: toolCallID, toolName: tool.name, input: input,
                                                                   result: nil, error: nil, completed: false, durationMs: nil) {
                            emit(.itemUpdated(item), turn: turn)
                        }
                    }
                    return
                }
                if tool.name == "Agent" {
                    finishOpenItems(kinds: [.reasoning, .assistantMessage], turn: turn, deliver: deliver)
                    let child = state.withLock { $0.children.start(id: toolCallID, tool: tool.name, input: tool.input, driver: "zcode") }
                    emit(.itemStarted(child), turn: turn)
                    return
                }
                guard let item = ZCodeMapping.toolItem(toolCallID: toolCallID, toolName: tool.name, input: tool.input,
                                                       result: nil, error: nil, completed: false, durationMs: nil) else { return }
                finishOpenItems(kinds: [.reasoning, .assistantMessage], turn: turn, deliver: deliver)
                emit(.itemStarted(item), turn: turn)
            case "progress":
                let activeBash = state.withLock { state -> (name: String, input: JSONValue?)? in
                    guard state.startedItems.contains(toolCallID), !state.completedTools.contains(toolCallID) else { return nil }
                    let tool = state.tools[toolCallID] ?? (payload?["toolName"]?.string ?? "", nil)
                    guard tool.name.lowercased() == "bash" else { return nil }
                    return tool
                }
                guard let tool = activeBash,
                      let preview = payload?["stdoutTail"]?.string ?? payload?["stderrTail"]?.string ?? payload?["outputPreview"]?.string,
                      !preview.isEmpty else { return }
                if let item = ZCodeMapping.toolItem(toolCallID: toolCallID, toolName: tool.name, input: tool.input,
                                                    result: .string(preview), error: nil, completed: false, durationMs: payload?["elapsedMs"]?.int) {
                    emit(.itemUpdated(item), turn: turn)
                }
            case "result", "error":
                let (tool, wasStarted) = state.withLock { state -> ((name: String, input: JSONValue?), Bool) in
                    let existing = state.tools[toolCallID]
                    let input = existing?.input ?? payload?["input"].flatMap { $0.isNull ? nil : $0 }
                    let name = existing?.name.isEmpty == false ? existing!.name : (payload?["toolName"]?.string ?? "")
                    state.tools[toolCallID] = (name, input)
                    state.completedTools.insert(toolCallID)
                    let started = !state.startedItems.insert(toolCallID).inserted
                    return ((name, input), started)
                }
                if !wasStarted {
                    finishOpenItems(kinds: [.reasoning, .assistantMessage], turn: turn, deliver: deliver)
                }
                let resultError = kind == "error" ? payload?["error"] : nil
                if tool.name == "Agent" {
                    let result = payload?["result"]
                    let text = result?["content"]?.string ?? ACPMapping.text(result?["content"]) ?? resultError?["message"]?.string
                    let child = state.withLock { state -> AgentItem? in
                        if state.children.children[toolCallID] == nil {
                            _ = state.children.start(id: toolCallID, tool: tool.name, input: tool.input, driver: "zcode")
                        }
                        return state.children.result(id: toolCallID, text: text, failed: kind == "error" || result?["success"]?.bool == false,
                                                     background: result?["status"] == "async_launched")
                    }
                    if let child { emit(child.status == .inProgress ? .itemUpdated(child) : .itemCompleted(child), turn: turn) }
                    return
                }
                guard let item = ZCodeMapping.toolItem(toolCallID: toolCallID, toolName: tool.name, input: tool.input,
                                                       result: payload?["result"], error: resultError, completed: true,
                                                       durationMs: payload?["duration"]?.int) else { return }
                emit(.itemCompleted(item), turn: turn)
            default:
                // raw: lifecycle noise the timeline does not need.
                break
            }
        case "turn.completed":
            let accepted = state.withLock { state -> (Bool, [(id: String, kind: ItemKind)]) in
                if let turn {
                    if state.ignoredTurnIDs.remove(turn) != nil { return (false, []) }
                    if let active = state.activeTurnID, turn != active { return (false, []) }
                }
                state.activeTurnID = nil
                let open = state.openItems
                state.text.removeAll()
                state.openItems.removeAll()
                state.tools.removeAll()
                state.startedItems.removeAll()
                state.completedTools.removeAll()
                state.children.pruneCompleted()
                return (true, open)
            }
            guard accepted.0 else { return }
            let dangling = accepted.1
            for item in dangling {
                emit(.itemCompleted(AgentItem(nativeID: item.id, kind: item.kind, status: .completed)), turn: turn)
            }
            if let usage = ZCodeMapping.usage(payload?["usage"]) { emit(.usageUpdated(usage), turn: turn) }
            let outcome: TurnOutcome
            let resultType = payload?["resultType"]?.string
            switch resultType {
            case "success":
                outcome = .completed
            case "cancelled":
                outcome = .interrupted
            default:
                let error = ZCodeMapping.failure(payload?["error"], instance: instance, model: model, fallbackReason: resultType)
                outcome = error.code == VPErrorCode.providerRateLimited ? .limited(resetAt: nil) : .failed(error)
            }
            emit(.turnCompleted(outcome), turn: turn)
        case "turn.failed":
            let accepted = state.withLock { state -> (Bool, [(id: String, kind: ItemKind)]) in
                if let turn {
                    if state.ignoredTurnIDs.remove(turn) != nil { return (false, []) }
                    if let active = state.activeTurnID, turn != active { return (false, []) }
                }
                state.activeTurnID = nil
                let open = state.openItems
                state.text.removeAll()
                state.openItems.removeAll()
                state.tools.removeAll()
                state.startedItems.removeAll()
                state.completedTools.removeAll()
                state.children.pruneCompleted()
                return (true, open)
            }
            guard accepted.0 else { return }
            let dangling = accepted.1
            for item in dangling {
                emit(.itemCompleted(AgentItem(nativeID: item.id, kind: item.kind, status: .failed)), turn: turn)
            }
            let error = ZCodeMapping.failure(payload?["error"], instance: instance, model: model)
            if error.code == VPErrorCode.providerRateLimited {
                emit(.turnCompleted(.limited(resetAt: nil)), turn: turn)
            } else {
                emit(.turnCompleted(.failed(error)), turn: turn)
            }
        default:
            // session.titleUpdated/closed, checkpoint.created, streamRecovery,
            // steer lifecycle and everything else has no consumer in Veil yet.
            break
        }
    }
}
