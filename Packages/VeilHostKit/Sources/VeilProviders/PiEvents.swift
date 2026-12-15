import Foundation
import VeilEngine
import VeilProtocol

extension PiSession {
    func handle(_ frame: JSONValue) {
        guard let type = frame["type"]?.string else { return }
        if type == "response" {
            handleResponseFrame(frame)
            return
        }
        if type != "thinking_level_changed" && type != "extension_ui_request" && type != "compaction_end" {
            ensureTurnStarted(state.withLock(\.turn))
        }
        switch type {
        case "agent_start":
            state.withLock { $0.streamingSeen = true }

        case "message_start":
            guard frame["message"]?["role"]?.string == "assistant" else { return }
            let turn = state.withLock { state -> String? in
                state.streamingSeen = true
                state.messageCount += 1
                state.openTextBlocks = [:]
                state.openThinkingBlocks = [:]
                return state.turn
            }
            settleRetry(turn: turn, success: true, detail: nil)

        case "message_update":
            handleMessageUpdate(frame["assistantMessageEvent"], frameUsage: frame["usage"])

        case "message_end":
            handleMessageEnd(frame["message"])

        case "tool_execution_start":
            state.withLock { $0.streamingSeen = true }
            handleToolStart(frame)

        case "tool_execution_update":
            handleToolUpdate(frame)

        case "tool_execution_end":
            handleToolEnd(frame)

        case "auto_retry_start":
            handleRetryStart(frame)

        case "auto_retry_end":
            handleRetryEnd(frame)

        case "compaction_start":
            state.withLock { $0.compacting = true }

        case "compaction_end":
            handleCompactionEnd(frame)

        case "extension_error":
            handleExtensionError(frame)

        case "thinking_level_changed":
            if let level = frame["level"]?.string {
                state.withLock { $0.currentThinking = level }
            }

        case "agent_settled":
            handleAgentSettled(frame)

        case "extension_ui_request":
            handleExtensionUIRequest(frame)

        default:
            break
        }
    }

    private func handleResponseFrame(_ frame: JSONValue) {
        let id = frame["id"]?.string
        let command = frame["command"]?.string
        let success = frame["success"]?.bool == true

        if id == nil, command == "parse", !success {
            let msg = frame["error"]?.string ?? frame["error"].flatMap { ProviderMapping.compactJSON($0) } ?? "parse_error"
            failActiveTurn(message: msg)
            return
        }
        guard let id else { return }

        let matchesPrompt = state.withLock { state -> Bool in
            guard state.promptCommandID == id else { return false }
            state.promptCommandID = nil
            return true
        }
        guard matchesPrompt else { return }

        if !success {
            let msg = frame["error"]?.string ?? frame["error"].flatMap { ProviderMapping.compactJSON($0) } ?? "prompt_failed"
            failActiveTurn(message: msg)
            return
        }
        if frame["data"]?["disposition"]?.string == "handled" {
            let completedTurn = state.withLock { state -> String? in
                guard !state.compacting, !state.streamingSeen, let turn = state.turn else {
                    if state.compacting { state.handledPendingCompaction = true }
                    return nil
                }
                state.turn = nil
                return turn
            }
            if let completedTurn {
                emit(.turnCompleted(.completed), turn: completedTurn)
            }
        }
    }

    private func failActiveTurn(message: String) {
        let info = state.withLock { state -> (turn: String, model: String?, pending: [(String, Task<Void, Never>?)])? in
            guard let turn = state.turn else { return nil }
            let model = state.currentModel
            let pending = state.drainPendingUI()
            state.resetTurnState()
            return (turn, model, pending)
        }
        guard let info else { return }
        for (reqID, timer) in info.pending {
            timer?.cancel()
            emit(.requestWithdrawn(nativeRequestID: reqID), turn: info.turn)
        }
        let outcome = PiMapping.outcome(errorMessage: message, aborted: false, instance: instanceID, model: info.model)
        emit(.turnCompleted(outcome), turn: info.turn)
    }

    private func handleCompactionEnd(_ frame: JSONValue) {
        let (turn, window, deferredTurn) = state.withLock { state -> (String?, UInt64?, String?) in
            state.compacting = false
            if frame["willRetry"]?.bool == true {
                state.turnError = nil
            }
            let window = state.currentModel.flatMap { state.contextWindows[$0] }
            let deferred: String?
            if state.handledPendingCompaction, !state.compactingTurn, let active = state.turn {
                state.handledPendingCompaction = false
                state.turn = nil
                deferred = active
            } else {
                deferred = nil
            }
            return (state.turn ?? deferred, window, deferred)
        }
        if let after = frame["result"]?["estimatedTokensAfter"]?.tokenCount, after > 0 {
            emit(.contextUpdated(ContextUsage(usedTokens: after, windowTokens: window.flatMap { $0 > 0 ? $0 : nil })), turn: turn)
        } else if frame["result"] != nil && frame["result"]?.isNull != true {
            emit(.contextUpdated(nil), turn: turn)
        }
        if let deferredTurn {
            emit(.turnCompleted(.completed), turn: deferredTurn)
        }
    }

    private func handleExtensionError(_ frame: JSONValue) {
        let raw = frame["error"]?.string ?? frame["message"]?.string
            ?? frame["error"].flatMap { ProviderMapping.compactJSON($0) }
            ?? "extension_error"
        let msg = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else { return }
        let turn = state.withLock(\.turn)
        let item = AgentItem(
            nativeID: "pi-ext-error-\(UUID().uuidString)",
            kind: .error,
            status: .failed,
            text: msg,
            error: DomainError(VPErrorCode.providerTurnFailed, ["driver": "pi", "reason": msg])
        )
        emit(.itemCompleted(item), turn: turn)
    }

    private func handleMessageUpdate(_ event: JSONValue?, frameUsage: JSONValue?) {
        let (turn, window) = state.withLock { state in (state.turn, state.currentModel.flatMap { state.contextWindows[$0] }) }
        if let liveContext = PiMapping.contextUsage(frameUsage, window: window) {
            emit(.contextUpdated(liveContext), turn: turn)
        }
        guard let event, let kind = event["type"]?.string else { return }
        let index = event["contentIndex"]?.int ?? 0
        switch kind {
        case "text_start":
            state.withLock { state in
                let activeTurn = state.turn ?? "turn"
                let id = "pi-msg-\(activeTurn)-\(state.messageCount)-\(index)"
                state.openTextBlocks[index] = (id: id, emitted: false)
            }
        case "text_delta":
            guard let delta = event["delta"]?.string, !delta.isEmpty else { return }
            let id = state.withLock { state -> String in
                if var existing = state.openTextBlocks[index] {
                    existing.emitted = true
                    state.openTextBlocks[index] = existing
                    return existing.id
                }
                let activeTurn = state.turn ?? "turn"
                let id = "pi-msg-\(activeTurn)-\(state.messageCount)-\(index)"
                state.openTextBlocks[index] = (id: id, emitted: true)
                return id
            }
            emit(.textDelta(nativeItemID: id, kind: .assistantMessage, text: delta), turn: turn)
        case "text_end":
            let content = event["content"]?.string
            let finalText = content?.isEmpty == false ? content : nil
            let entry = state.withLock { $0.openTextBlocks.removeValue(forKey: index) }
            let id = entry?.id ?? "pi-msg-\(turn ?? "turn")-\(state.withLock(\.messageCount))-\(index)"
            if entry?.emitted == true || finalText != nil {
                emit(.itemCompleted(AgentItem(nativeID: id, kind: .assistantMessage, status: .completed, text: finalText)), turn: turn)
            }
        case "thinking_start":
            state.withLock { state in
                let activeTurn = state.turn ?? "turn"
                let id = "pi-thought-\(activeTurn)-\(state.messageCount)-\(index)"
                state.openThinkingBlocks[index] = (id: id, emitted: false)
            }
        case "thinking_delta":
            guard let delta = event["delta"]?.string, !delta.isEmpty else { return }
            let id = state.withLock { state -> String in
                if var existing = state.openThinkingBlocks[index] {
                    existing.emitted = true
                    state.openThinkingBlocks[index] = existing
                    return existing.id
                }
                let activeTurn = state.turn ?? "turn"
                let id = "pi-thought-\(activeTurn)-\(state.messageCount)-\(index)"
                state.openThinkingBlocks[index] = (id: id, emitted: true)
                return id
            }
            emit(.textDelta(nativeItemID: id, kind: .reasoning, text: delta), turn: turn)
        case "thinking_end":
            let content = event["thinking"]?.string ?? event["content"]?.string
            let finalText = content?.isEmpty == false ? content : nil
            let entry = state.withLock { $0.openThinkingBlocks.removeValue(forKey: index) }
            let id = entry?.id ?? "pi-thought-\(turn ?? "turn")-\(state.withLock(\.messageCount))-\(index)"
            if entry?.emitted == true || finalText != nil {
                emit(.itemCompleted(AgentItem(nativeID: id, kind: .reasoning, status: .completed, text: finalText)), turn: turn)
            }
        default:
            break
        }
    }

    private func handleMessageEnd(_ message: JSONValue?) {
        guard let message, message["role"]?.string == "assistant" else { return }
        let stopReason = message["stopReason"]?.string
        let status: ItemStatus = stopReason == "aborted" ? .interrupted : .completed
        let msgUsage = PiMapping.usage(message["usage"])
        let (turn, textBlocks, thinkingBlocks, window, totalUsage) = state.withLock { state -> (String?, [Int64: (id: String, emitted: Bool)], [Int64: (id: String, emitted: Bool)], UInt64?, Usage?) in
            defer {
                state.openTextBlocks = [:]
                state.openThinkingBlocks = [:]
                if stopReason == "error" {
                    let msg = message["errorMessage"]?.string
                    state.turnError = (msg?.isEmpty == false ? msg : "pi_turn_error")
                }
            }
            if let modelID = state.currentModel, let msgWindow = message["contextWindow"]?.tokenCount, msgWindow > 0 {
                state.contextWindows[modelID] = msgWindow
            }
            let cumulative = msgUsage.map { state.turnUsage.add($0) }
            let window = state.currentModel.flatMap { state.contextWindows[$0] }
            return (state.turn, state.openTextBlocks, state.openThinkingBlocks, window, cumulative)
        }
        let contents = message["content"]?.array ?? []
        for (idx, block) in thinkingBlocks.sorted(by: { $0.key < $1.key }) where block.emitted {
            let raw = idx >= 0 && Int(idx) < contents.count ? contents[Int(idx)]["thinking"]?.string : nil
            emit(.itemCompleted(AgentItem(nativeID: block.id, kind: .reasoning, status: status, text: raw?.isEmpty == false ? raw : nil)), turn: turn)
        }
        for (idx, block) in textBlocks.sorted(by: { $0.key < $1.key }) where block.emitted {
            let raw = idx >= 0 && Int(idx) < contents.count ? contents[Int(idx)]["text"]?.string : nil
            emit(.itemCompleted(AgentItem(nativeID: block.id, kind: .assistantMessage, status: status, text: raw?.isEmpty == false ? raw : nil)), turn: turn)
        }
        if let totalUsage {
            emit(.usageUpdated(totalUsage), turn: turn)
        }
        if let context = PiMapping.contextUsage(message["usage"], window: window) {
            emit(.contextUpdated(context), turn: turn)
        }
    }

    private func handleToolStart(_ frame: JSONValue) {
        guard let id = frame["toolCallId"]?.string, let name = frame["toolName"]?.string else { return }
        let args = frame["args"]
        let turn = state.withLock { state -> String? in
            state.activeTools[id] = (name: name, args: args)
            return state.turn
        }
        let item = PiMapping.toolItem(toolCallID: id, toolName: name, args: args, result: nil,
                                      isError: false, completed: false, durationMs: nil, cwd: workspace)
        emit(.itemStarted(item), turn: turn)
    }

    private static func utf8SafeSuffix(of text: String, byteCount: Int) -> String? {
        guard byteCount > 0 else { return nil }
        let utf8 = Data(text.utf8)
        guard !utf8.isEmpty else { return nil }
        var start = max(0, utf8.count - byteCount)
        while start < utf8.count && (utf8[start] & 0xC0) == 0x80 {
            start += 1
        }
        guard start < utf8.count else { return nil }
        return String(decoding: utf8[start...], as: UTF8.self)
    }

    private func handleToolUpdate(_ frame: JSONValue) {
        guard let id = frame["toolCallId"]?.string else { return }
        let (name, args, turn) = state.withLock { state -> (String, JSONValue?, String?) in
            let saved = state.activeTools[id]
            return (frame["toolName"]?.string ?? saved?.name ?? "tool", frame["args"] ?? saved?.args, state.turn)
        }
        let partialResult = frame["partialResult"]
        if (name == "bash" || name == "powershell"),
           let partial = PiMapping.resultText(partialResult), !partial.isEmpty {
            let totalBytes = partialResult?["details"]?["truncation"]?["totalBytes"]?.tokenCount
            let delta = state.withLock { state -> String? in
                if let totalBytes {
                    let prev = state.activeToolOutputTotalBytes[id] ?? 0
                    state.activeToolOutputTotalBytes[id] = totalBytes
                    guard totalBytes > prev else { return nil }
                    return Self.utf8SafeSuffix(of: partial, byteCount: Int(clamping: totalBytes - prev))
                } else {
                    let previous = state.activeToolOutputSnapshots[id] ?? ""
                    state.activeToolOutputSnapshots[id] = partial
                    guard partial.count > previous.count, partial.hasPrefix(previous) else { return nil }
                    return String(partial.dropFirst(previous.count))
                }
            }
            if let delta, !delta.isEmpty {
                emit(.commandOutputDelta(nativeItemID: id, chunk: delta), turn: turn)
            }
        }
        let item = PiMapping.toolItem(toolCallID: id, toolName: name, args: args, result: partialResult,
                                      isError: false, completed: false, durationMs: nil, cwd: workspace)
        emit(.itemUpdated(item), turn: turn)
    }

    private func handleToolEnd(_ frame: JSONValue) {
        guard let id = frame["toolCallId"]?.string else { return }
        let (name, args, turn, interrupted) = state.withLock { state -> (String, JSONValue?, String?, Bool) in
            let saved = state.activeTools.removeValue(forKey: id)
            state.activeToolOutputSnapshots.removeValue(forKey: id)
            state.activeToolOutputTotalBytes.removeValue(forKey: id)
            return (frame["toolName"]?.string ?? saved?.name ?? "tool", frame["args"] ?? saved?.args, state.turn, state.interrupted)
        }
        let isError = frame["isError"]?.bool == true
        let aborted = (frame["aborted"]?.bool == true) || interrupted
        let durationMs = frame["durationMs"]?.int
        let item = PiMapping.toolItem(toolCallID: id, toolName: name, args: args, result: frame["result"],
                                      isError: isError, completed: true, durationMs: durationMs, cwd: workspace, aborted: aborted)
        emit(.itemCompleted(item), turn: turn)
    }

    private func handleRetryStart(_ frame: JSONValue) {
        let attempt = frame["attempt"]?.int ?? 1
        let maxAttempts = frame["maxAttempts"]?.int ?? 0
        var detail = frame["errorMessage"]?.string ?? ""
        if detail.count > 240 { detail = String(detail.prefix(240)) }
        let error = DomainError("provider.upstream_retrying", [
            "attempt": String(attempt),
            "max": String(maxAttempts),
            "detail": detail,
        ])
        let item = AgentItem(nativeID: "upstream-retry", kind: .error, status: .inProgress, error: error)
        let (wasOpen, turn) = state.withLock { state -> (Bool, String?) in
            let open = state.retryOpen
            state.retryOpen = true
            return (open, state.turn)
        }
        emit(wasOpen ? .itemUpdated(item) : .itemStarted(item), turn: turn)
    }

    private func handleRetryEnd(_ frame: JSONValue) {
        let success = frame["success"]?.bool ?? true
        let finalError = frame["finalError"]?.string
        let turn = state.withLock { state -> String? in
            if success {
                state.turnError = nil
            } else if let finalError, !finalError.isEmpty {
                state.turnError = finalError
            }
            return state.turn
        }
        settleRetry(turn: turn, success: success, detail: finalError)
    }

    func settleRetry(turn: String?, success: Bool, detail: String?) {
        let wasOpen = state.withLock { state -> Bool in
            let open = state.retryOpen
            state.retryOpen = false
            return open
        }
        guard wasOpen else { return }
        var args: [String: String] = [:]
        if let detail, !detail.isEmpty {
            args["detail"] = String(detail.prefix(240))
        }
        let item = AgentItem(nativeID: "upstream-retry", kind: .error,
                             status: success ? .completed : .failed,
                             error: DomainError("provider.upstream_retrying", args))
        emit(.itemCompleted(item), turn: turn)
    }

    private func handleAgentSettled(_ frame: JSONValue) {
        let settled = state.withLock { state -> (turn: String, needsStarted: Bool, aborted: Bool, error: String?, model: String?, pending: [(String, Task<Void, Never>?)])? in
            guard !state.compactingTurn, let turn = state.turn else { return nil }
            let needsStarted = !state.turnStartedEmitted
            state.turnStartedEmitted = true
            let aborted = state.interrupted || frame["aborted"]?.bool == true
            let error = state.turnError
            let model = state.currentModel
            let pending = state.drainPendingUI()
            state.resetTurnState()
            return (turn, needsStarted, aborted, error, model, pending)
        }
        guard let settled else { return }
        for (reqID, timer) in settled.pending {
            timer?.cancel()
            emit(.requestWithdrawn(nativeRequestID: reqID), turn: settled.turn)
        }
        if settled.needsStarted {
            emit(.turnStarted(nativeTurnID: settled.turn), turn: settled.turn)
        }
        let outcome = PiMapping.outcome(errorMessage: settled.error, aborted: settled.aborted,
                                        instance: instanceID, model: settled.model)
        emit(.turnCompleted(outcome), turn: settled.turn)
    }

    private func handleExtensionUIRequest(_ frame: JSONValue) {
        guard let method = frame["method"]?.string else { return }
        if method == "notify" {
            let message = frame["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let message, !message.isEmpty else { return }
            let isError = frame["notifyType"]?.string == "error"
            let turn = state.withLock(\.turn)
            emit(.itemCompleted(AgentItem(nativeID: "pi-notify-\(UUID().uuidString)",
                                          kind: isError ? .error : .notice,
                                          status: isError ? .failed : .completed,
                                          text: message)), turn: turn)
            return
        }
        if method == "setStatus" { return }
        guard let id = frame["id"]?.string,
              ["confirm", "select", "input", "editor"].contains(method),
              let request = PiMapping.extensionUIRequest(id: id, frame: frame) else {
            return
        }
        let timeoutMs = frame["timeout"]?.int
        let timer: Task<Void, Never>? = timeoutMs.flatMap { ms in
            guard ms > 0 else { return nil }
            return Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(ms)))
                self?.expirePendingUI(id: id)
            }
        }
        let turn = state.withLock { state -> String? in
            state.pendingUI[id] = (method: method, timer: timer)
            return state.turn
        }
        emit(.requestOpened(request), turn: turn)
    }

    private func expirePendingUI(id: String) {
        let turn = state.withLock { state -> String? in
            guard state.pendingUI.removeValue(forKey: id) != nil else { return nil }
            return state.turn
        }
        if let turn {
            emit(.requestWithdrawn(nativeRequestID: id), turn: turn)
        }
    }
}
