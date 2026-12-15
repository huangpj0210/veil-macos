import Foundation
import VeilEngine
import VeilProtocol

extension OpenCodeSession {
    func ensureTurnStarted(nativeTurnID: String) {
        let shouldEmit = state.withLock { state -> Bool in
            guard var turn = state.activeTurn, turn.nativeTurnID == nativeTurnID, !turn.turnStartedEmitted else {
                return false
            }
            turn.turnStartedEmitted = true
            state.activeTurn = turn
            return true
        }
        if shouldEmit {
            emit(.turnStarted(nativeTurnID: nativeTurnID), turn: nativeTurnID)
        }
    }

    func handleEvent(_ event: JSONValue) {
        guard let type = event["type"]?.string,
              let props = event["properties"] else {
            return
        }

        switch type {
        case "server.connected":
            break

        case "session.created", "session.updated":
            let info = props["info"]
            if let id = info?["id"]?.string, let parentID = info?["parentID"]?.string {
                state.withLock { state in
                    if parentID == state.nativeSessionID || state.childSessionOwners.contains(parentID) {
                        state.childSessionOwners.insert(id)
                    }
                }
            }

        case "session.deleted":
            if let id = props["info"]?["id"]?.string {
                let (turnID, item) = state.withLock { state -> (String?, AgentItem?) in
                    state.childSessionOwners.remove(id)
                    guard let callID = state.childSessionToCallID.removeValue(forKey: id),
                          var child = state.children[callID],
                          child.status == .inProgress else {
                        return (nil, nil)
                    }
                    child.finish(.interrupted, result: nil)
                    state.children[callID] = child.settled
                    return (state.activeTurn?.nativeTurnID, child.item)
                }
                if let item, let turnID {
                    emit(.itemCompleted(item), turn: turnID)
                }
            }

        case "message.updated":
            handleMessageUpdated(props)

        case "message.part.updated":
            handlePartUpdated(props)

        case "message.part.delta":
            handlePartDelta(props)

        case "todo.updated":
            let sessionID = props["sessionID"]?.string
            let turnID = state.withLock { state -> String? in
                guard sessionID == state.nativeSessionID else { return nil }
                return state.activeTurn?.nativeTurnID
            }
            if let turnID, let plan = OpenCodeMapping.plan(from: props["todos"]) {
                ensureTurnStarted(nativeTurnID: turnID)
                emit(.planUpdated(plan), turn: turnID)
            }

        case "permission.asked":
            handlePermissionAsked(props)

        case "question.asked":
            handleQuestionAsked(props)

        case "permission.replied", "question.replied", "question.rejected":
            if let reqID = props["requestID"]?.string {
                let (withdrawn, turnID) = state.withLock { state -> (Bool, String?) in
                    state.settledRequestIDs.insert(reqID)
                    let removed = state.pendingRequests.removeValue(forKey: reqID) != nil
                    return (removed, state.activeTurn?.nativeTurnID)
                }
                if withdrawn {
                    emit(.requestWithdrawn(nativeRequestID: reqID), turn: turnID)
                }
            }

        case "session.compacted":
            let sessionID = props["sessionID"]?.string
            let turnID = state.withLock { state -> String? in
                guard sessionID == state.nativeSessionID, var turn = state.activeTurn else { return nil }
                turn.contextOverflowError = nil
                turn.lastStepFinish = nil
                state.activeTurn = turn
                return turn.nativeTurnID
            }
            if let turnID {
                emit(.contextUpdated(nil), turn: turnID)
            }

        case "session.status":
            let sessionID = props["sessionID"]?.string
            let status = props["status"]
            let statusType = status?["type"]?.string
            if statusType == "idle", let sessionID {
                handleSessionIdle(sessionID: sessionID)
            } else if statusType == "retry", let sessionID {
                handleSessionRetry(sessionID: sessionID, status: status)
            } else if statusType == "busy", let sessionID {
                settleRetryIfOpen(sessionID: sessionID, status: .completed)
            }

        case "session.idle":
            if let sessionID = props["sessionID"]?.string {
                handleSessionIdle(sessionID: sessionID)
            }

        case "session.error":
            handleSessionError(props)

        default:
            break
        }
    }

    private func handleMessageUpdated(_ props: JSONValue) {
        guard let info = props["info"],
              let messageID = info["id"]?.string,
              let role = info["role"]?.string else {
            return
        }
        let sessionID = props["sessionID"]?.string ?? info["sessionID"]?.string

        enum Action {
            case none
            case userObserved(turnID: String)
            case assistantCompleted(turnID: String, items: [AgentItem], usage: Usage?, context: ContextUsage?)
            case assistantUsage(turnID: String, usage: Usage, context: ContextUsage?)
            case childUpdated(turnID: String, item: AgentItem)
        }

        let action = state.withLock { state -> Action in
            if let sessionID, let callID = state.childSessionToCallID[sessionID],
               var child = state.children[callID], child.status == .inProgress,
               role == "assistant", let modelID = info["modelID"]?.string, !modelID.isEmpty {
                let providerID = info["providerID"]?.string
                let fullModel = providerID.map { "\($0)/\(modelID)" } ?? modelID
                child.describe(name: nil, task: nil, model: fullModel)
                state.children[callID] = child.settled
                if let turnID = state.activeTurn?.nativeTurnID {
                    return .childUpdated(turnID: turnID, item: child.item)
                }
                return .none
            }

            guard sessionID == state.nativeSessionID, var turn = state.activeTurn else {
                return .none
            }

            turn.messageRoles[messageID] = role

            if role == "user" {
                if let receipt = state.commandReceipts.removeValue(forKey: messageID) {
                    receipt.resume()
                }
                if turn.promptMessageIDs.isEmpty || turn.promptMessageIDs.contains(messageID) {
                    turn.promptMessageIDs.insert(messageID)
                    turn.admissionMessageObserved = true
                    if turn.admissionAccepted && turn.admissionPending && !turn.idleDuringAdmission {
                        turn.admissionPending = false
                    }
                }
                state.activeTurn = turn
                return .userObserved(turnID: turn.nativeTurnID)
            }

            guard role == "assistant" else {
                state.activeTurn = turn
                return .none
            }

            let parentID = info["parentID"]?.string
            let prior = turn.assistantOwnership[messageID]
            let ownership: Ownership
            if let prior, prior != .unknown {
                ownership = prior
            } else if let parentID, !parentID.isEmpty {
                ownership = turn.promptMessageIDs.contains(parentID) ? .owned : .other
            } else {
                ownership = .unknown
            }
            turn.assistantOwnership[messageID] = ownership

            var usageChanged = false
            if ownership == .owned, let pendingSteps = turn.unresolvedSteps.removeValue(forKey: messageID) {
                for (_, stepPart) in pendingSteps {
                    if Self.accumulateStep(stepPart, into: &turn) {
                        usageChanged = true
                    }
                }
            } else if ownership == .other {
                turn.unresolvedSteps.removeValue(forKey: messageID)
            }

            let isCompleted = info["time"]?["completed"] != nil && info["time"]?["completed"]?.isNull != true
            if isCompleted {
                turn.admissionAccepted = true
                turn.admissionMessageObserved = true
                turn.admissionPending = false
                var completed: [AgentItem] = []
                for partID in turn.partIDsByMessage[messageID] ?? [] {
                    guard !turn.completedItemIDs.contains(partID),
                          let part = turn.parts[partID],
                          let item = Self.completedTextItem(from: part, status: .completed) else {
                        continue
                    }
                    turn.completedItemIDs.insert(partID)
                    turn.openPartIDs.remove(partID)
                    completed.append(item)
                }
                let usage = usageChanged ? turn.usage : nil
                let window = state.contextWindows[turn.modelSlug]
                let context = usageChanged ? turn.lastStepFinish.flatMap { OpenCodeMapping.contextUsage(from: $0, window: window) } : nil
                state.activeTurn = turn
                return .assistantCompleted(turnID: turn.nativeTurnID, items: completed, usage: usage, context: context)
            }

            let window = state.contextWindows[turn.modelSlug]
            let context = usageChanged ? turn.lastStepFinish.flatMap { OpenCodeMapping.contextUsage(from: $0, window: window) } : nil
            state.activeTurn = turn
            if usageChanged {
                return .assistantUsage(turnID: turn.nativeTurnID, usage: turn.usage, context: context)
            }
            return .none
        }

        switch action {
        case .none:
            break
        case let .userObserved(turnID):
            ensureTurnStarted(nativeTurnID: turnID)
        case let .assistantCompleted(turnID, items, usage, context):
            ensureTurnStarted(nativeTurnID: turnID)
            for item in items { emit(.itemCompleted(item), turn: turnID) }
            if let usage { emit(.usageUpdated(usage), turn: turnID) }
            if let context { emit(.contextUpdated(context), turn: turnID) }
        case let .assistantUsage(turnID, usage, context):
            ensureTurnStarted(nativeTurnID: turnID)
            emit(.usageUpdated(usage), turn: turnID)
            if let context { emit(.contextUpdated(context), turn: turnID) }
        case let .childUpdated(turnID, item):
            emit(.itemUpdated(item), turn: turnID)
        }
    }

    private func handlePartUpdated(_ props: JSONValue) {
        guard let part = props["part"],
              let partID = part["id"]?.string,
              let partType = part["type"]?.string,
              let messageID = part["messageID"]?.string else {
            return
        }
        let sessionID = props["sessionID"]?.string ?? part["sessionID"]?.string

        if let sessionID, let callID = state.withLock({ $0.childSessionToCallID[sessionID] }) {
            handleChildPartUpdated(callID: callID, part: part, partType: partType)
            return
        }

        guard let sessionID else { return }

        enum Action {
            case none
            case usage(turnID: String, usage: Usage, context: ContextUsage?)
            case textPart(turnID: String, event: AgentEvent, settleRetry: Bool)
            case toolPart(turnID: String, event: AgentEvent, delta: (id: String, chunk: String)?, settleRetry: Bool)
        }

        let action = state.withLock { state -> Action in
            guard sessionID == state.nativeSessionID, var turn = state.activeTurn else { return .none }

            if partType == "step-finish" {
                let ownership = turn.assistantOwnership[messageID]
                if ownership == .owned {
                    let changed = Self.accumulateStep(part, into: &turn)
                    let window = state.contextWindows[turn.modelSlug]
                    let context = changed ? OpenCodeMapping.contextUsage(from: part, window: window) : nil
                    let usage = turn.usage
                    state.activeTurn = turn
                    return changed ? .usage(turnID: turn.nativeTurnID, usage: usage, context: context) : .none
                }
                if ownership == .unknown || (ownership == nil && turn.messageRoles[messageID] == nil) {
                    turn.unresolvedSteps[messageID, default: [:]][partID] = part
                    state.activeTurn = turn
                }
                return .none
            }

            if partType == "text" || partType == "reasoning" {
                guard turn.messageRoles[messageID] != "user" else { return .none }
                if partType == "text", part["ignored"]?.bool == true || part["synthetic"]?.bool == true {
                    return .none
                }
                turn.parts[partID] = part
                var list = turn.partIDsByMessage[messageID] ?? []
                if !list.contains(partID) { list.append(partID) }
                turn.partIDsByMessage[messageID] = list

                let text = part["text"]?.string ?? ""
                let kind: ItemKind = (partType == "text") ? .assistantMessage : .reasoning
                let isEnded = part["time"]?["end"] != nil && part["time"]?["end"]?.isNull != true
                guard !text.isEmpty || isEnded else {
                    state.activeTurn = turn
                    return .none
                }

                if isEnded {
                    guard !turn.completedItemIDs.contains(partID) else {
                        state.activeTurn = turn
                        return .none
                    }
                    guard !text.isEmpty || turn.openPartIDs.contains(partID) else {
                        state.activeTurn = turn
                        return .none
                    }
                    turn.completedItemIDs.insert(partID)
                    turn.openPartIDs.remove(partID)
                    let settleRetry = turn.retryOpen
                    turn.retryOpen = false
                    state.activeTurn = turn
                    let item = AgentItem(nativeID: partID, kind: kind, status: .completed,
                                         text: text.isEmpty ? nil : text)
                    return .textPart(turnID: turn.nativeTurnID, event: .itemCompleted(item), settleRetry: settleRetry)
                } else {
                    let wasOpen = turn.openPartIDs.contains(partID)
                    turn.openPartIDs.insert(partID)
                    let settleRetry = turn.retryOpen
                    turn.retryOpen = false
                    state.activeTurn = turn
                    if !wasOpen {
                        let item = AgentItem(nativeID: partID, kind: kind, status: .inProgress, text: text)
                        return .textPart(turnID: turn.nativeTurnID, event: .itemStarted(item), settleRetry: settleRetry)
                    } else {
                        let item = AgentItem(nativeID: partID, kind: kind, status: .inProgress, text: text)
                        return .textPart(turnID: turn.nativeTurnID, event: .itemUpdated(item), settleRetry: settleRetry)
                    }
                }
            }

            guard partType == "tool", let callID = part["callID"]?.string, let toolName = part["tool"]?.string else {
                return .none
            }
            turn.toolNamesByCallID[callID] = toolName

            if toolName.lowercased() == "task" {
                let statusText = part["state"]?["status"]?.string ?? "pending"
                let input = part["state"]?["input"]
                let childSessID = part["state"]?["metadata"]?["sessionId"]?.string
                    ?? part["state"]?["metadata"]?["sessionID"]?.string
                if let childSessID, !childSessID.isEmpty {
                    state.childSessionToCallID[childSessID] = callID
                    state.childSessionOwners.insert(childSessID)
                }
                var child = state.children[callID] ?? NativeChild(id: callID, tool: "Task", driver: "opencode")
                child.describe(
                    name: input?["subagent_type"]?.string ?? input?["agent"]?.string,
                    task: input?["description"]?.string ?? input?["prompt"]?.string
                )
                let wasStarted = turn.openPartIDs.contains(callID)
                if statusText == "completed" {
                    let output = part["state"]?["output"]?.string
                    child.finish(.completed, result: output)
                    turn.openPartIDs.remove(callID)
                    turn.completedItemIDs.insert(callID)
                } else if statusText == "error" {
                    let errText = part["state"]?["error"]?.string
                    let cancelled = part["state"]?["metadata"]?["interrupted"]?.bool == true || errText == "Task cancelled"
                    child.finish(cancelled ? .interrupted : .failed, result: errText)
                    turn.openPartIDs.remove(callID)
                    turn.completedItemIDs.insert(callID)
                } else {
                    turn.openPartIDs.insert(callID)
                }
                let item = child.item
                state.children[callID] = child.settled
                let settleRetry = turn.retryOpen
                turn.retryOpen = false
                state.activeTurn = turn
                let event: AgentEvent = item.status == .inProgress
                    ? (wasStarted ? .itemUpdated(item) : .itemStarted(item))
                    : .itemCompleted(item)
                return .toolPart(turnID: turn.nativeTurnID, event: event, delta: nil, settleRetry: settleRetry)
            }

            guard let item = OpenCodeMapping.toolItem(part: part, cwd: workspace) else {
                state.activeTurn = turn
                return .none
            }

            var delta: (id: String, chunk: String)?
            if item.status == .inProgress, let fullOutput = OpenCodeMapping.commandLiveOutput(part: part) {
                let prevLen = turn.commandOutputLengths[callID] ?? 0
                if fullOutput.utf8.count > prevLen {
                    let chunk = String(decoding: Data(fullOutput.utf8.dropFirst(prevLen)), as: UTF8.self)
                    turn.commandOutputLengths[callID] = fullOutput.utf8.count
                    if !chunk.isEmpty { delta = (callID, chunk) }
                }
            }

            let wasStarted = turn.openPartIDs.contains(callID)
            let event: AgentEvent
            if item.status == .inProgress {
                turn.openPartIDs.insert(callID)
                event = wasStarted ? .itemUpdated(item) : .itemStarted(item)
            } else {
                turn.openPartIDs.remove(callID)
                turn.completedItemIDs.insert(callID)
                turn.commandOutputLengths.removeValue(forKey: callID)
                event = .itemCompleted(item)
            }
            let settleRetry = turn.retryOpen
            turn.retryOpen = false
            state.activeTurn = turn
            return .toolPart(turnID: turn.nativeTurnID, event: event, delta: delta, settleRetry: settleRetry)
        }

        switch action {
        case .none:
            break
        case let .usage(turnID, usage, context):
            ensureTurnStarted(nativeTurnID: turnID)
            emit(.usageUpdated(usage), turn: turnID)
            if let context { emit(.contextUpdated(context), turn: turnID) }
        case let .textPart(turnID, event, settleRetry):
            ensureTurnStarted(nativeTurnID: turnID)
            if settleRetry { emit(Self.settledRetryEvent(status: .completed), turn: turnID) }
            emit(event, turn: turnID)
        case let .toolPart(turnID, event, delta, settleRetry):
            ensureTurnStarted(nativeTurnID: turnID)
            if settleRetry { emit(Self.settledRetryEvent(status: .completed), turn: turnID) }
            emit(event, turn: turnID)
            if let delta {
                emit(.commandOutputDelta(nativeItemID: delta.id, chunk: delta.chunk), turn: turnID)
            }
        }
    }

    private func handleChildPartUpdated(callID: String, part: JSONValue, partType: String) {
        let result = state.withLock { state -> (String, AgentItem)? in
            guard var child = state.children[callID], child.status == .inProgress,
                  let turnID = state.activeTurn?.nativeTurnID else {
                return nil
            }
            if partType == "text", part["synthetic"]?.bool != true, part["ignored"]?.bool != true,
               let text = part["text"]?.string, !text.isEmpty {
                child.message(text)
            } else if partType == "tool", let tool = part["tool"]?.string, !tool.isEmpty {
                let toolCallID = part["callID"]?.string ?? part["id"]?.string
                let label = part["state"]?["title"]?.string ?? tool
                child.activity(label, toolID: toolCallID)
            } else {
                return nil
            }
            let item = child.item
            state.children[callID] = child.settled
            return (turnID, item)
        }
        if let (turnID, item) = result {
            emit(.itemUpdated(item), turn: turnID)
        }
    }

    private func handlePartDelta(_ props: JSONValue) {
        guard props["field"]?.string == "text",
              let sessionID = props["sessionID"]?.string,
              let partID = props["partID"]?.string,
              let delta = props["delta"]?.string, !delta.isEmpty else {
            return
        }

        let childUpdate = state.withLock { state -> (String, AgentItem)? in
            guard let callID = state.childSessionToCallID[sessionID],
                  var child = state.children[callID], child.status == .inProgress,
                  let turnID = state.activeTurn?.nativeTurnID else {
                return nil
            }
            child.append(delta)
            let item = child.item
            state.children[callID] = child.settled
            return (turnID, item)
        }
        if let (turnID, item) = childUpdate {
            emit(.itemUpdated(item), turn: turnID)
            return
        }

        let action = state.withLock { state -> (String, ItemKind, Bool)? in
            guard sessionID == state.nativeSessionID, var turn = state.activeTurn,
                  var part = turn.parts[partID],
                  let partType = part["type"]?.string,
                  partType == "text" || partType == "reasoning" else {
                return nil
            }
            let messageID = part["messageID"]?.string ?? ""
            guard turn.messageRoles[messageID] != "user" else { return nil }
            if partType == "text", part["ignored"]?.bool == true || part["synthetic"]?.bool == true {
                return nil
            }
            let updatedText = (part["text"]?.string ?? "") + delta
            var obj = part.object ?? [:]
            obj["text"] = .string(updatedText)
            part = .object(obj)
            turn.parts[partID] = part
            turn.openPartIDs.insert(partID)
            let settleRetry = turn.retryOpen
            turn.retryOpen = false
            state.activeTurn = turn
            let kind: ItemKind = (partType == "text") ? .assistantMessage : .reasoning
            return (turn.nativeTurnID, kind, settleRetry)
        }
        if let (turnID, kind, settleRetry) = action {
            ensureTurnStarted(nativeTurnID: turnID)
            if settleRetry { emit(Self.settledRetryEvent(status: .completed), turn: turnID) }
            emit(.textDelta(nativeItemID: partID, kind: kind, text: delta), turn: turnID)
        }
    }

    private func handlePermissionAsked(_ props: JSONValue) {
        guard let sessionID = props["sessionID"]?.string,
              let reqID = props["id"]?.string else {
            return
        }
        let callID = props["tool"]?["callID"]?.string
        let check = state.withLock { state -> (Bool, String?, String?) in
            let owns = sessionID == state.nativeSessionID || state.childSessionOwners.contains(sessionID)
            guard owns, !state.settledRequestIDs.contains(reqID), state.pendingRequests[reqID] == nil else {
                return (false, nil, nil)
            }
            let toolName = callID.flatMap { state.activeTurn?.toolNamesByCallID[$0] }
            return (true, state.activeTurn?.nativeTurnID, toolName)
        }
        guard check.0, let request = OpenCodeMapping.permissionRequest(from: props, toolName: check.2) else { return }
        state.withLock {
            $0.pendingRequests[reqID] = PendingRequest(
                nativeID: reqID,
                sessionID: sessionID,
                kind: request.kind,
                isQuestion: false,
                questionIDs: []
            )
        }
        emit(.requestOpened(request), turn: check.1)
    }

    private func handleQuestionAsked(_ props: JSONValue) {
        guard let sessionID = props["sessionID"]?.string,
              let reqID = props["id"]?.string else {
            return
        }
        let check = state.withLock { state -> (Bool, String?) in
            let owns = sessionID == state.nativeSessionID || state.childSessionOwners.contains(sessionID)
            guard owns, !state.settledRequestIDs.contains(reqID), state.pendingRequests[reqID] == nil else {
                return (false, nil)
            }
            return (true, state.activeTurn?.nativeTurnID)
        }
        guard check.0, let mapped = OpenCodeMapping.questionRequest(from: props) else { return }
        state.withLock {
            $0.pendingRequests[reqID] = PendingRequest(
                nativeID: reqID,
                sessionID: sessionID,
                kind: .question,
                isQuestion: true,
                questionIDs: mapped.questionIDs
            )
        }
        emit(.requestOpened(mapped.request), turn: check.1)
    }

    private func handleSessionIdle(sessionID: String) {
        let childFinish = state.withLock { state -> (String, AgentItem)? in
            guard let callID = state.childSessionToCallID[sessionID],
                  var child = state.children[callID], child.status == .inProgress,
                  let turnID = state.activeTurn?.nativeTurnID else {
                return nil
            }
            child.finish(.completed, result: nil)
            let item = child.item
            state.children[callID] = child.settled
            return (turnID, item)
        }
        if let (turnID, item) = childFinish {
            emit(.itemCompleted(item), turn: turnID)
            return
        }

        enum IdleAction {
            case none
            case deferredAdmission
            case finalize(turnID: String, outcome: TurnOutcome)
        }

        let action = state.withLock { state -> IdleAction in
            guard sessionID == state.nativeSessionID, var turn = state.activeTurn, !turn.isCompaction else {
                return .none
            }
            if turn.admissionPending && !(turn.admissionAccepted && turn.admissionMessageObserved) {
                turn.idleDuringAdmission = true
                state.activeTurn = turn
                return .deferredAdmission
            }
            if let overflow = turn.contextOverflowError {
                return .finalize(turnID: turn.nativeTurnID, outcome: OpenCodeMapping.turnOutcome(
                    error: overflow, aborted: turn.interrupted, instance: instanceID, model: turn.modelSlug
                ))
            }
            return .finalize(turnID: turn.nativeTurnID, outcome: turn.interrupted ? .interrupted : .completed)
        }

        if case let .finalize(turnID, outcome) = action {
            finalizeTurn(expectedID: turnID, outcome: outcome)
        }
    }

    private func handleSessionError(_ props: JSONValue) {
        let sessionID = props["sessionID"]?.string
        let error = props["error"]

        if let sessionID, let callID = state.withLock({ $0.childSessionToCallID[sessionID] }) {
            let childUpdate = state.withLock { state -> (String, AgentItem)? in
                guard var child = state.children[callID], child.status == .inProgress,
                      let turnID = state.activeTurn?.nativeTurnID else {
                    return nil
                }
                let aborted = error?["name"]?.string == "MessageAbortedError"
                let msg = OpenCodeMapping.readableErrorMessage(
                    message: error?["data"]?["message"]?.string,
                    status: error?["data"]?["statusCode"]?.int.map(Int.init),
                    body: error?["data"]?["responseBody"]?.string
                )
                child.finish(aborted ? .interrupted : .failed, result: msg)
                let item = child.item
                state.children[callID] = child.settled
                return (turnID, item)
            }
            if let (turnID, item) = childUpdate {
                emit(.itemCompleted(item), turn: turnID)
            }
            return
        }

        let outcome = state.withLock { state -> (String, TurnOutcome)? in
            guard sessionID == nil || sessionID == state.nativeSessionID,
                  var turn = state.activeTurn else {
                return nil
            }
            if error?["name"]?.string == "ContextOverflowError" {
                turn.contextOverflowError = error
                state.activeTurn = turn
                return nil
            }
            return (turn.nativeTurnID, OpenCodeMapping.turnOutcome(
                error: error, aborted: turn.interrupted, instance: instanceID, model: turn.modelSlug
            ))
        }
        if let (turnID, resolved) = outcome {
            finalizeTurn(expectedID: turnID, outcome: resolved)
        }
    }

    private func handleSessionRetry(sessionID: String, status: JSONValue?) {
        let attempt = status?["attempt"]?.int ?? 0
        var detail = OpenCodeMapping.readableErrorMessage(message: status?["message"]?.string, status: nil, body: nil) ?? ""
        if detail.count > 240 { detail = String(detail.prefix(240)) }
        var args: [String: String] = [:]
        if !detail.isEmpty { args["detail"] = detail }
        if attempt > 0 { args["attempt"] = String(attempt) }

        let update = state.withLock { state -> (turnID: String, wasOpen: Bool)? in
            guard sessionID == state.nativeSessionID, var turn = state.activeTurn, !turn.isCompaction else {
                return nil
            }
            let wasOpen = turn.retryOpen
            turn.retryOpen = true
            state.activeTurn = turn
            return (turn.nativeTurnID, wasOpen)
        }
        guard let update else { return }
        ensureTurnStarted(nativeTurnID: update.turnID)
        let item = AgentItem(
            nativeID: "upstream-retry",
            kind: .error,
            status: .inProgress,
            error: DomainError("provider.upstream_retrying", args)
        )
        emit(update.wasOpen ? .itemUpdated(item) : .itemStarted(item), turn: update.turnID)
    }

    private func settleRetryIfOpen(sessionID: String, status: ItemStatus) {
        let turnID = state.withLock { state -> String? in
            guard sessionID == state.nativeSessionID, var turn = state.activeTurn, turn.retryOpen else {
                return nil
            }
            turn.retryOpen = false
            state.activeTurn = turn
            return turn.nativeTurnID
        }
        guard let turnID else { return }
        emit(Self.settledRetryEvent(status: status), turn: turnID)
    }

    private static func settledRetryEvent(status: ItemStatus) -> AgentEvent {
        .itemCompleted(AgentItem(
            nativeID: "upstream-retry",
            kind: .error,
            status: status,
            error: DomainError("provider.upstream_retrying", [:])
        ))
    }

    func finalizeTurn(expectedID: String, outcome: TurnOutcome) {
        let finalized = state.withLock { state -> (
            turnID: String,
            needStart: Bool,
            openItems: [AgentItem],
            withdrawnRequests: [String],
            usage: Usage?,
            context: ContextUsage?
        )? in
            guard let turn = state.activeTurn, turn.nativeTurnID == expectedID else { return nil }
            state.activeTurn = nil
            let needStart = !turn.turnStartedEmitted
            var openItems: [AgentItem] = []
            let itemStatus: ItemStatus = if case .interrupted = outcome { .interrupted } else { .completed }
            if turn.retryOpen {
                let retryStatus: ItemStatus = switch outcome {
                case .completed: .completed
                case .interrupted: .interrupted
                case .failed, .limited: .failed
                }
                openItems.append(AgentItem(
                    nativeID: "upstream-retry",
                    kind: .error,
                    status: retryStatus,
                    error: DomainError("provider.upstream_retrying", [:])
                ))
            }
            for partID in turn.openPartIDs {
                if let part = turn.parts[partID],
                   let item = Self.completedTextItem(from: part, status: itemStatus) {
                    openItems.append(item)
                }
            }
            let withdrawn = Array(state.pendingRequests.keys)
            state.pendingRequests.removeAll()
            let usage = turn.seenStepPartIDs.isEmpty ? nil : turn.usage
            let window = state.contextWindows[turn.modelSlug]
            let context = turn.lastStepFinish.flatMap { OpenCodeMapping.contextUsage(from: $0, window: window) }
            return (turn.nativeTurnID, needStart, openItems, withdrawn, usage, context)
        }
        guard let finalized else { return }
        if finalized.needStart {
            emit(.turnStarted(nativeTurnID: finalized.turnID), turn: finalized.turnID)
        }
        for reqID in finalized.withdrawnRequests {
            emit(.requestWithdrawn(nativeRequestID: reqID), turn: finalized.turnID)
        }
        for item in finalized.openItems {
            emit(.itemCompleted(item), turn: finalized.turnID)
        }
        if let usage = finalized.usage {
            emit(.usageUpdated(usage), turn: finalized.turnID)
        }
        if let context = finalized.context {
            emit(.contextUpdated(context), turn: finalized.turnID)
        }
        emit(.turnCompleted(outcome), turn: finalized.turnID)
    }

    private static func accumulateStep(_ part: JSONValue, into turn: inout ActiveTurn) -> Bool {
        guard let partID = part["id"]?.string, turn.seenStepPartIDs.insert(partID).inserted,
              let step = OpenCodeMapping.stepUsage(from: part) else {
            return false
        }
        turn.usage.inputTokens += step.inputTokens
        turn.usage.cachedInputTokens += step.cachedInputTokens
        turn.usage.outputTokens += step.outputTokens
        turn.usage.reasoningTokens += step.reasoningTokens
        turn.lastStepFinish = part
        return true
    }

    private static func completedTextItem(from part: JSONValue, status: ItemStatus) -> AgentItem? {
        guard let id = part["id"]?.string, let type = part["type"]?.string,
              type == "text" || type == "reasoning" else {
            return nil
        }
        let kind: ItemKind = (type == "text") ? .assistantMessage : .reasoning
        let text = part["text"]?.string
        return AgentItem(nativeID: id, kind: kind, status: status, text: text?.isEmpty == false ? text : nil)
    }
}
