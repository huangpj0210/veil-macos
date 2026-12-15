import Foundation
import VeilEngine

/// MA-33. One stable timeline item per native launch. Only named fields
/// intended for display cross the provider boundary, never a raw tool payload.
struct NativeChild: Sendable {
    let id: String
    let tool: String
    var info: NativeSubagent
    var task: String?
    var result: String?
    var status: ItemStatus = .inProgress
    private var tools: Set<String> = []
    private var reply = ""
    private(set) var changes: [SubagentContent] = []

    // Only the outgoing event carries writes. A later frame must never replay
    // text deltas from the previous frame.
    var settled: Self {
        var value = self
        value.changes = []
        return value
    }

    init(id: String, tool: String, driver: String) {
        self.id = id
        self.tool = tool
        info = NativeSubagent(driver: driver)
    }

    static func summary(_ value: String?, limit: Int = 1024) -> String? {
        guard let value else { return nil }
        let text = String(decoding: value.utf8.prefix(limit), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    mutating func describe(name: String?, task: String?, model: String? = nil) {
        info.name = Self.summary(name, limit: 160) ?? info.name
        info.model = Self.summary(model, limit: 160) ?? info.model
        if let task, !task.isEmpty, self.task != task {
            self.task = task
            changes.append(.init(.task, task))
        }
    }

    mutating func activity(_ text: String?, toolID: String? = nil) {
        let newTool = toolID.map { tools.insert($0).inserted } ?? false
        if newTool { info.toolCount = max(info.toolCount, UInt32(clamping: tools.count)) }
        guard let text, let label = Self.summary(text, limit: 512), newTool || label != info.progress else { return }
        info.progress = label
        reply = ""
        info.stepCount += 1
        changes.append(.init(.action, text, ordinal: info.stepCount))
    }

    mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        let continuing = !reply.isEmpty
        if !continuing { info.stepCount += 1 }
        changes.append(.init(.message, text, ordinal: info.stepCount, append: continuing))
        reply = String(decoding: (reply + text).utf8.suffix(512), as: UTF8.self)
        info.progress = Self.summary(reply, limit: 512) ?? info.progress
    }

    /// A complete block confirms (and can correct) the preceding stream.
    mutating func message(_ text: String) {
        guard !text.isEmpty else { return }
        if reply.isEmpty { info.stepCount += 1 }
        changes.append(.init(.message, text, ordinal: info.stepCount))
        info.progress = Self.summary(text, limit: 512)
        reply = ""
    }

    mutating func finish(_ status: ItemStatus, result: String?) {
        self.status = status
        info.reportedOutcome = true
        if let result, !result.isEmpty {
            self.result = Self.summary(result, limit: 512)
            changes.append(.init(.result, result))
        }
    }

    var item: AgentItem {
        var details = ToolCallDetails(tool: tool, argumentsSummary: Self.summary(task, limit: 512), resultSummary: result)
        details.subagent = info
        var value = AgentItem(nativeID: id, kind: .toolCall, status: status, toolCall: details)
        value.subagentContext = changes
        return value
    }
}

/// ACP flavors identify the native launch. Ordinary MCP calls remain tools.
public enum ACPSubagentFormat: Sendable {
    case kiro, antigravity, kimi, grok

    func nestedTask(_ update: JSONValue) -> String? {
        guard self == .kiro, let meta = update["_meta"]?["kiro"], meta["kind"] != "agent-subtask" else { return nil }
        return meta["agentSubtaskId"]?.string
    }

    func isLaunch(_ call: JSONValue) -> Bool {
        guard call["_meta"]?["is_mcp_tool_call"]?.bool != true else { return false }
        if self == .kiro {
            if call["_meta"]?["kiro"]?["serverName"] != nil { return false }
            if call["_meta"]?["kiro"]?["kind"] == "agent-subtask" { return true }
        }
        guard call["kind"] == nil || call["kind"] == "other" else { return false }
        let title = call["title"]?.string ?? ""
        switch self {
        case .kiro:
            return title == "Sub-agent execution" || title.hasPrefix("Sub-agent: ")
        case .antigravity:
            let native = ["Running start_subagent", "Run start_subagent?", "Running invoke_subagent", "Run invoke_subagent?", "Run invoke_subagent"]
            if native.contains(title) { return true }
            if let swarm = call["_meta"]?["antigravity"]?["swarm"],
               swarm["tool"]?.string == "swarm" || call["rawInput"]?["action"] == "add" {
                return true
            }
            return ["swarm", "Run swarm", "Run swarm?", "Running swarm"].contains(title)
                && call["rawInput"]?["action"] == "add"
        case .kimi:
            return title == "Agent" || title == "AgentSwarm"
        case .grok:
            return title == "spawn_subagent"
        }
    }
}

struct ACPChildren: Sendable {
    private var launches: [String: NativeChild] = [:]
    private var launchByTask: [String: String] = [:]
    private var sessions: [String: (child: NativeChild, turn: String)] = [:]

    mutating func endPrompt() {
        launches.removeAll()
        launchByTask.removeAll()
    }

    /// A spawn acknowledgement can precede work in a different ACP session.
    /// Bind only an id reported by the launch, never a foreign notification.
    mutating func receive(_ update: JSONValue, session: String) -> (AgentItem, String)? {
        guard var entry = sessions[session] else { return nil }
        let status = update["status"]?.string
        if update["toolCallId"]?.string == entry.child.id,
           status == "completed" || status == "failed" || status == "cancelled" {
            let output = update["rawOutput"]
            let text = output?.string ?? output?["content"]?.string ?? output?["text"]?.string ?? ACPMapping.text(update["content"])
            let itemStatus: ItemStatus = status == "failed" ? .failed : (status == "cancelled" ? .interrupted : .completed)
            entry.child.finish(itemStatus, result: text)
            sessions[session] = nil
        } else {
            guard Self.progress(update, child: &entry.child) else { return nil }
            sessions[session] = (entry.child.settled, entry.turn)
        }
        return (entry.child.item, entry.turn)
    }

    /// Kiro multiplexes child work into the parent's ACP session. Even when a
    /// child frame precedes the launch or follows its result it cannot become
    /// parent text, a parent plan, or an independent tool in the parent turn.
    mutating func route(_ update: JSONValue, task: String) -> AgentItem? {
        guard let id = launchByTask[task], var child = launches[id], child.status == .inProgress else { return nil }
        guard Self.progress(update, child: &child) else { return nil }
        launches[id] = child.settled
        return child.item
    }

    private static func progress(_ update: JSONValue, child: inout NativeChild) -> Bool {
        let previous = child.info
        switch update["sessionUpdate"]?.string {
        case "agent_message_chunk":
            guard let text = update["content"]?["text"]?.string, !text.isEmpty else { return false }
            child.append(text)
        case "tool_call", "tool_call_update":
            child.activity(update["title"]?.string, toolID: update["toolCallId"]?.string)
        default: return false
        }
        return previous != child.info || !child.changes.isEmpty
    }

    mutating func launch(_ call: JSONValue, update: JSONValue, format: ACPSubagentFormat, driver: String, turn: String) -> AgentItem? {
        guard let id = call["toolCallId"]?.string, launches[id] != nil || format.isLaunch(call) else { return nil }
        let title = call["title"]?.string ?? ""
        var child = launches[id] ?? NativeChild(id: id, tool: title, driver: driver)
        let input = call["rawInput"]
        let output = call["rawOutput"] ?? update["rawOutput"]
        let mergedContent = call["content"] ?? update["content"]
        var name = input?["name"]?.string ?? input?["subagent_type"]?.string
        var task = input?["prompt"]?.string ?? input?["description"]?.string
        switch format {
        case .kiro:
            if let key = call["_meta"]?["kiro"]?["agentSubtaskId"]?.string { launchByTask[key] = id }
            if name == nil, title.hasPrefix("Sub-agent: ") { name = String(title.dropFirst("Sub-agent: ".count)) }
        case .antigravity:
            name = input?["Role"]?.string ?? call["_meta"]?["antigravity"]?["swarm"]?["role"]?.string ?? name
            task = input?["Prompt"]?.string ?? input?["brief"]?.string ?? task
            if let batch = input?["Subagents"]?.array {
                name = batch.prefix(32).compactMap { $0["Role"]?.string }.joined(separator: ", ")
                task = batch.prefix(32).compactMap { $0["Prompt"]?.string }.joined(separator: "\n")
            }
        case .kimi, .grok:
            // Kimi replaces the launch title with status updates on the same id.
            if title != child.tool { child.activity(title) }
        }
        child.describe(name: name, task: task, model: output?["model"]?.string ?? input?["model"]?.string)
        let status = call["status"]?.string
        if status == "completed" || status == "failed" || status == "cancelled" {
            let result = output?.string ?? output?["text"]?.string ?? output?["content"]?.string ?? ACPMapping.text(mergedContent)
            var session = output?["conversation_id"]?.string
            if format == .grok, let text = output?["text"]?.string,
               let line = text.split(separator: "\n").first(where: { $0.hasPrefix("subagent_id:") }) {
                session = line.dropFirst("subagent_id:".count).trimmingCharacters(in: .whitespaces)
            }
            if let session, !session.isEmpty, status == "completed" {
                sessions[session] = (child.settled, turn)
            } else if output?["status"] == "async_launched", status == "completed" {
                child.activity(result)
            } else {
                let itemStatus: ItemStatus = status == "failed" ? .failed : (status == "cancelled" ? .interrupted : .completed)
                child.finish(itemStatus, result: result)
            }
        }
        launches[id] = child.settled
        return child.item
    }
}

/// Codex calls wait and close with their own call ids, sometimes for several
/// receivers. A successful spawn only says a child was started.
struct CodexChildren: Sendable {
    struct Entry: Sendable {
        var child: NativeChild
        let turn: String
        var finalMessage: String?

        var settled: Self {
            var entry = self
            entry.child = child.settled
            if child.status != .inProgress { entry.finalMessage = nil }
            return entry
        }
    }
    private var byReceiver: [String: Entry] = [:]
    private var pending: [String: Entry] = [:]
    private var earlyNotifications: [String: [(method: String, params: JSONValue)]] = [:]

    func owns(_ receiver: String) -> Bool { byReceiver[receiver] != nil }
    func turnForReceiver(_ receiver: String) -> String? { byReceiver[receiver]?.turn }

    mutating func subagentActivity(_ item: JSONValue, turn: String, completed: Bool) -> [Entry] {
        guard let id = item["id"]?.string else { return [] }
        let receiver = item["threadId"]?.string ?? item["receiverThreadId"]?.string
        var entry = (receiver.flatMap { byReceiver[$0] })
            ?? pending[id]
            ?? Entry(child: NativeChild(id: id, tool: "subAgentActivity", driver: "codex"), turn: turn)
        let name = item["agentPath"]?.string ?? item["agentNickname"]?.string ?? item["agentType"]?.string
        entry.child.describe(name: name, task: item["prompt"]?.string, model: item["model"]?.string)
        let statusStr = item["status"]?.string
        if statusStr == "interrupted" {
            entry.child.finish(.interrupted, result: item["message"]?.string)
        } else if statusStr == "failed" || statusStr == "errored" {
            entry.child.finish(.failed, result: item["message"]?.string)
        } else if completed || statusStr == "completed" {
            entry.child.finish(.completed, result: item["message"]?.string ?? entry.finalMessage)
        }
        if let receiver { byReceiver[receiver] = entry.settled } else { pending[id] = entry.settled }
        return [entry]
    }

    mutating func collaboration(_ call: JSONValue, turn: String, completed: Bool) -> [Entry] {
        guard let id = call["id"]?.string, let tool = call["tool"]?.string else { return [] }
        let states = call["agentsStates"]?.object ?? [:]
        let receivers = Set((call["receiverThreadIds"]?.array ?? []).compactMap(\.string)).union(states.keys).sorted()
        let spawning = tool == "spawnAgent"
        let reopening = ["sendInput", "sendMessage", "followupTask", "resumeAgent"].contains(tool)
        var launch = pending[id] ?? Entry(child: NativeChild(id: id, tool: tool, driver: "codex"), turn: turn)
        if spawning {
            launch.child.describe(name: nil, task: call["prompt"]?.string, model: call["model"]?.string)
            if completed { pending[id] = nil } else { pending[id] = launch.settled }
            if call["status"] == "failed" { launch.child.finish(.failed, result: nil) }
            if receivers.isEmpty { return [launch] }
        }
        var changes: [Entry] = []
        for (index, receiver) in receivers.enumerated() {
            var entry: Entry
            if let known = byReceiver[receiver] {
                entry = known
                if reopening && entry.child.status != .inProgress {
                    entry.child.status = .inProgress
                    entry.child.result = nil
                }
            } else if spawning && index == 0 {
                entry = launch
            } else {
                guard spawning || states[receiver] != nil else { continue }
                entry = Entry(child: NativeChild(id: "child-\(receiver)", tool: tool, driver: "codex"), turn: turn)
            }
            if spawning { entry.child.describe(name: nil, task: launch.child.task, model: launch.child.info.model) }
            byReceiver[receiver] = entry.settled
            if let buffered = earlyNotifications.removeValue(forKey: receiver) {
                for note in buffered {
                    if let updated = applyNotification(note.method, params: note.params, receiver: receiver) {
                        entry = updated
                    }
                }
            }
            let report = states[receiver]
            let result = report?["message"]?.string
            switch report?["status"]?.string {
            case "completed": entry.child.finish(.completed, result: result ?? entry.finalMessage)
            case "errored", "notFound": entry.child.finish(.failed, result: result ?? entry.finalMessage)
            case "interrupted", "shutdown":
                if entry.child.status == .inProgress { entry.child.finish(.interrupted, result: result ?? entry.finalMessage) }
            case "pendingInit", "running":
                if entry.child.status != .inProgress {
                    entry.child.status = .inProgress
                    entry.child.result = nil
                }
                entry.child.activity(result)
            default:
                if tool == "closeAgent", completed, call["status"] == "completed", entry.child.status == .inProgress {
                    entry.child.finish(.interrupted, result: nil)
                }
            }
            byReceiver[receiver] = entry.settled
            changes.append(entry)
        }
        return changes
    }

    mutating func notification(_ method: String, params: JSONValue, receiver: String) -> Entry? {
        if byReceiver[receiver] == nil {
            if method != "turn/completed" && earlyNotifications.count < 32 {
                var queue = earlyNotifications[receiver] ?? []
                if queue.count < 64 {
                    queue.append((method, params))
                    earlyNotifications[receiver] = queue
                }
            }
            return nil
        }
        return applyNotification(method, params: params, receiver: receiver)
    }

    private mutating func applyNotification(_ method: String, params: JSONValue, receiver: String) -> Entry? {
        guard var entry = byReceiver[receiver] else { return nil }
        if method == "turn/started" {
            if entry.child.status != .inProgress {
                entry.child.status = .inProgress
                entry.child.result = nil
                byReceiver[receiver] = entry.settled
                return entry
            }
            return nil
        }
        guard entry.child.status == .inProgress else { return nil }
        switch method {
        case "thread/tokenUsage/updated":
            guard let total = params["tokenUsage"]?["total"]?["totalTokens"]?.tokenCount,
                  total != entry.child.info.reportedTokens else { return nil }
            entry.child.info.reportedTokens = total
        case "item/agentMessage/delta":
            guard let delta = params["delta"]?.string else { return nil }
            entry.child.append(delta)
        case "item/completed":
            guard let item = params["item"], item["type"] == "agentMessage", let text = item["text"]?.string else { return nil }
            entry.child.message(text)
            if item["phase"] != "commentary" { entry.finalMessage = text }
        case "item/started":
            guard let item = params["item"], let kind = item["type"]?.string,
                  ["commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch"].contains(kind) else { return nil }
            entry.child.activity(item["tool"]?.string ?? item["command"]?.string ?? item["query"]?.string, toolID: item["id"]?.string)
        case "turn/completed":
            switch params["turn"]?["status"]?.string {
            case "completed": entry.child.finish(.completed, result: entry.finalMessage)
            case "interrupted": entry.child.finish(.interrupted, result: nil)
            case "failed": entry.child.finish(.failed, result: params["turn"]?["error"]?["message"]?.string)
            default: return nil
            }
        default: return nil
        }
        byReceiver[receiver] = entry.settled
        return entry
    }
}

/// Claude and ZCode expose one Agent tool and tag the nested work with the
/// parent's tool id. Shell tasks sharing the task notification API are ignored.
struct AgentTools: Sendable {
    var children: [String: NativeChild] = [:]
    private var taskCalls: [String: String] = [:]

    mutating func start(id: String, tool: String, input: JSONValue?, driver: String) -> AgentItem {
        var child = children[id] ?? NativeChild(id: id, tool: tool, driver: driver)
        child.describe(name: input?["name"]?.string ?? input?["subagent_type"]?.string,
                       task: input?["prompt"]?.string ?? input?["description"]?.string, model: input?["model"]?.string)
        children[id] = child.settled
        return child.item
    }

    mutating func result(id: String, text: String?, failed: Bool, background: Bool) -> AgentItem? {
        guard var child = children[id] else { return nil }
        if child.status == .inProgress {
            if background && !failed { child.activity(text) }
            else { child.finish(failed ? .failed : .completed, result: text) }
            children[id] = child.settled
        }
        return child.item
    }

    mutating func pruneCompleted() {
        children = children.filter { $0.value.status == .inProgress }
        let activeIDs = Set(children.keys)
        taskCalls = taskCalls.filter { activeIDs.contains($0.value) }
    }

    mutating func claude(_ frame: JSONValue) -> AgentItem? {
        if frame["type"] == "system" {
            let task = frame["task_id"]?.string
            let knownID = frame["tool_use_id"]?.string ?? task.flatMap { taskCalls[$0] }
            if let knownID, var child = children[knownID], child.status == .inProgress {
                if let task { taskCalls[task] = knownID }
                if let total = frame["usage"]?["total_tokens"]?.tokenCount {
                    child.info.reportedTokens = total
                }
                if let count = frame["usage"]?["tool_uses"]?.int {
                    child.info.toolCount = max(child.info.toolCount, UInt32(clamping: count))
                }
                switch frame["subtype"]?.string {
                case "task_started", "task_progress":
                    child.activity(frame["description"]?.string ?? frame["last_tool_name"]?.string)
                case "task_notification":
                    let status: ItemStatus
                    switch frame["status"]?.string {
                    case "completed": status = .completed
                    case "failed": status = .failed
                    case "stopped": status = .interrupted
                    default: return nil
                    }
                    child.finish(status, result: frame["summary"]?.string)
                default: return nil
                }
                children[knownID] = child.settled
                return child.item
            }
            if frame["subtype"]?.string == "task_started",
               frame["tool_use_id"]?.string != nil,
               frame["task_type"]?.string == nil || frame["task_type"]?.string == "local_agent" {
                // Only pre-register if it's an agent subtask or wait — bash tasks must be ignored!
                // Note: NativeSubagentTests passes task_started with tool_use_id: "bash" expecting nil when not started via Agent.
                return nil
            }
            return nil
        }
        guard let id = frame["parent_tool_use_id"]?.string ?? frame["agent_id"]?.string,
              var child = children[id], child.status == .inProgress else { return nil }
        let frameType = frame["type"]?.string
        if frameType == "stream_event" || (frameType == nil && frame["event"] != nil) {
            if let text = frame["event"]?["delta"]?["text"]?.string
                ?? frame["event"]?["content_block"]?["text"]?.string, !text.isEmpty {
                child.append(text)
            } else {
                return nil
            }
        } else if frameType == "assistant" || (frameType == nil && frame["message"] != nil) {
            guard let blocks = frame["message"]?["content"]?.array else { return nil }
            var changed = false
            for block in blocks {
                if block["type"] == "tool_use" {
                    child.activity(block["name"]?.string, toolID: block["id"]?.string)
                    changed = true
                } else if block["type"] == "text", let text = block["text"]?.string, !text.isEmpty {
                    child.message(text)
                    changed = true
                }
            }
            if let model = frame["message"]?["model"]?.string, model != "<synthetic>" {
                child.describe(name: nil, task: nil, model: model)
                changed = true
            }
            guard changed else { return nil }
        } else {
            return nil
        }
        children[id] = child.settled
        return child.item
    }

    mutating func zcode(_ payload: JSONValue) -> AgentItem? {
        guard let id = payload["parentToolCallId"]?.string, var child = children[id], child.status == .inProgress else { return nil }
        child.describe(name: payload["agentType"]?.string, task: nil)
        child.activity(payload["description"]?.string ?? payload["toolName"]?.string,
                       toolID: payload["childToolCallId"]?.string ?? payload["toolCallId"]?.string)
        children[id] = child.settled
        return child.item
    }
}
