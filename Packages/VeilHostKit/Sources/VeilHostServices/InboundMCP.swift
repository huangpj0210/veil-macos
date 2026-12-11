import CryptoKit
import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSurfaces
import VeilSystem

struct InboundMCPConfig: Codable, Sendable, Equatable {
    enum AccessLevel: String, Codable, Sendable, Equatable {
        case disabled
        case readOnly
        case supervised

        var proto: VPInboundMcpAccessLevel {
            switch self {
            case .disabled: .disabled
            case .readOnly: .readOnly
            case .supervised: .supervised
            }
        }

        init(proto: VPInboundMcpAccessLevel) {
            switch proto {
            case .readOnly: self = .readOnly
            case .supervised: self = .supervised
            default: self = .disabled
            }
        }
    }

    var accessLevel: AccessLevel = .disabled
}

enum InboundMCPToolCatalog {
    private static func obj(_ properties: [String: JSON], required: [String] = []) -> JSON {
        ["type": "object", "properties": .object(properties), "required": .array(required.map { JSON.string($0) }), "additionalProperties": false]
    }

    static let readOnlyTools: [HostToolCatalog.Tool] = [
        HostToolCatalog.Tool(
            name: "veil_control_status",
            description: "Inspect the running Veil host daemon version, inbound access level, and counts of projects, threads, and pending approvals.",
            schema: obj([:]),
            readOnly: true
        ),
        HostToolCatalog.Tool(
            name: "veil_control_list_projects",
            description: "List projects registered in Veil.",
            schema: obj([:]),
            readOnly: true
        ),
        HostToolCatalog.Tool(
            name: "veil_control_list_threads",
            description: "List Veil threads with optional project or group filters.",
            schema: obj([
                "project_id": ["type": "string"],
                "group": ["type": "string", "enum": ["pinned", "needs_you", "running", "done", "later", "archived"]],
                "limit": ["type": "integer", "description": "Max threads to return (1-100, default 30)."],
            ]),
            readOnly: true
        ),
        HostToolCatalog.Tool(
            name: "veil_control_get_thread",
            description: "Get thread metadata, open approval/input requests, and bounded recent timeline items.",
            schema: obj([
                "thread_id": ["type": "string"],
                "limit": ["type": "integer", "description": "Max recent items to return (1-50, default 20)."],
            ], required: ["thread_id"]),
            readOnly: true
        ),
        HostToolCatalog.Tool(
            name: "veil_control_pending_actions",
            description: "List all open approval and user-input requests across Veil threads.",
            schema: obj([:]),
            readOnly: true
        ),
    ]

    static let supervisedTools: [HostToolCatalog.Tool] = [
        HostToolCatalog.Tool(
            name: "veil_control_create_thread",
            description: "Create a new Veil thread in supervised or auto_accept_edits mode and optionally send an initial message.",
            schema: obj([
                "project_id": ["type": "string"],
                "title": ["type": "string"],
                "instance_id": ["type": "string"],
                "workspace_mode": ["type": "string", "enum": ["main", "worktree", "scratch"]],
                "runtime_mode": ["type": "string", "enum": ["supervised", "auto_accept_edits"]],
                "message": ["type": "string"],
            ]),
            readOnly: false
        ),
        HostToolCatalog.Tool(
            name: "veil_control_send_message",
            description: "Send a user message to an existing Veil thread.",
            schema: obj([
                "thread_id": ["type": "string"],
                "text": ["type": "string"],
                "delivery": ["type": "string", "enum": ["queue", "steer"]],
            ], required: ["thread_id", "text"]),
            readOnly: false
        ),
        HostToolCatalog.Tool(
            name: "veil_control_interrupt_thread",
            description: "Interrupt the active turn or clear queued turns on a Veil thread.",
            schema: obj([
                "thread_id": ["type": "string"],
            ], required: ["thread_id"]),
            readOnly: false
        ),
        HostToolCatalog.Tool(
            name: "veil_control_respond_approval",
            description: "Respond to an open Veil approval or user-input request.",
            schema: obj([
                "request_id": ["type": "string"],
                "decision": ["type": "string", "enum": ["accept", "decline", "cancel", "answer"]],
                "option_id": ["type": "string"],
                "feedback": ["type": "string"],
                "answers": ["type": "object", "additionalProperties": true],
            ], required: ["request_id", "decision"]),
            readOnly: false
        ),
    ]

    static func tools(for level: InboundMCPConfig.AccessLevel) -> [HostToolCatalog.Tool] {
        switch level {
        case .disabled: []
        case .readOnly: readOnlyTools
        case .supervised: readOnlyTools + supervisedTools
        }
    }

    static func isAllowed(_ name: String, at level: InboundMCPConfig.AccessLevel) -> Bool {
        tools(for: level).contains { $0.name == name }
    }
}

/// Opt-in local Inbound MCP server (`/inbound/mcp`, §8.6) allowing external
/// local clients to inspect or supervise Veil with a rotatable Keychain token.
actor InboundMCPService {
    static let settingKey = "mcp.inbound.v1"
    static let tokenEntry = "bearer"
    static let discoveryRelativePath = "run/inbound-mcp.json"

    private let store: EngineStore
    private let processor: CommandProcessor
    private let vault: any SecretVault
    private let appVersion: String
    private let dataDirectory: String
    private var config: InboundMCPConfig
    private var cachedToken: String?
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "inbound-mcp")

    init(store: EngineStore, processor: CommandProcessor, vault: any SecretVault, appVersion: String, dataDirectory: String) {
        self.store = store
        self.processor = processor
        self.vault = vault
        self.appVersion = appVersion
        self.dataDirectory = dataDirectory
        self.config = (try? store.setting(Self.settingKey, as: InboundMCPConfig.self)) ?? InboundMCPConfig()
        let stored = try? vault.get(Self.tokenEntry)
        self.cachedToken = (stored?.isEmpty == false) ? stored : nil
    }

    static func discoveryFileURL(dataDirectory: String) -> URL {
        URL(fileURLWithPath: dataDirectory).appendingPathComponent(discoveryRelativePath)
    }

    func writeDiscoveryFile(url: String) {
        let fileURL = Self.discoveryFileURL(dataDirectory: dataDirectory)
        let runDir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let payload = JSON.object(["url": JSON(url)]).data()
            try payload.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            log.error("failed writing inbound mcp discovery file: \(String(describing: error), privacy: .public)")
        }
    }

    func removeDiscoveryFile() {
        try? FileManager.default.removeItem(at: Self.discoveryFileURL(dataDirectory: dataDirectory))
    }

    func status(includeToken: Bool, endpointURL: String?, bridgeCommand: String, bridgeArguments: [String]) -> VPInboundMcpStatus {
        buildStatus(
            includeToken: includeToken,
            endpointURL: endpointURL,
            bridgeCommand: bridgeCommand,
            bridgeArguments: bridgeArguments
        )
    }

    func setAccessLevel(_ level: VPInboundMcpAccessLevel, includeToken: Bool,
                        endpointURL: String?, bridgeCommand: String, bridgeArguments: [String]) throws -> VPInboundMcpStatus {
        let nextLevel = InboundMCPConfig.AccessLevel(proto: level)
        let wasDisabled = config.accessLevel == .disabled
        var minted = false
        if nextLevel != .disabled && cachedToken == nil {
            let token = Self.randomToken()
            try vault.set(Self.tokenEntry, value: token)
            cachedToken = token
            minted = true
        }
        var next = config
        next.accessLevel = nextLevel
        try store.setSetting(Self.settingKey, next)
        config = next
        let exposeToken = nextLevel != .disabled && (wasDisabled || minted || includeToken)
        return buildStatus(
            includeToken: exposeToken,
            endpointURL: endpointURL,
            bridgeCommand: bridgeCommand,
            bridgeArguments: bridgeArguments
        )
    }

    func rotateToken(endpointURL: String?, bridgeCommand: String, bridgeArguments: [String]) throws -> VPInboundMcpStatus {
        let token = Self.randomToken()
        try vault.set(Self.tokenEntry, value: token)
        cachedToken = token
        return buildStatus(
            includeToken: true,
            endpointURL: endpointURL,
            bridgeCommand: bridgeCommand,
            bridgeArguments: bridgeArguments
        )
    }

    private func buildStatus(includeToken: Bool, endpointURL: String?, bridgeCommand: String, bridgeArguments: [String]) -> VPInboundMcpStatus {
        .with {
            $0.accessLevel = config.accessLevel.proto
            $0.available = endpointURL != nil
            $0.endpointURL = endpointURL ?? ""
            $0.bridgeCommand = bridgeCommand
            $0.bridgeArguments = bridgeArguments
            $0.hasToken_p = cachedToken != nil
            $0.token = includeToken ? (cachedToken ?? "") : ""
            $0.tools = InboundMCPToolCatalog.tools(for: config.accessLevel).map(\.name)
        }
    }

    // MARK: HTTP / JSON-RPC Handler

    func handle(_ request: LoopbackHTTPServer.Request) async -> LoopbackHTTPServer.Response {
        guard let hostHeader = request.headers["host"], HostMCPServer.isLoopbackAuthority(hostHeader) else {
            return .text(403, "forbidden")
        }
        if let origin = request.headers["origin"], !HostMCPServer.isLoopbackOrigin(origin) {
            return .text(403, "forbidden")
        }
        guard config.accessLevel != .disabled else {
            return .text(403, "inbound mcp disabled")
        }
        let supplied = request.headers["authorization"].flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil }
        guard let supplied, let expected = cachedToken, Self.constantTimeEquals(supplied, expected) else {
            return .text(401, "unauthorized")
        }
        switch request.method {
        case "POST":
            break
        case "DELETE":
            return LoopbackHTTPServer.Response(status: 200)
        default:
            return LoopbackHTTPServer.Response(status: 405, headers: ["Allow": "POST, DELETE"])
        }
        guard let message = try? JSON.parse(request.body) else {
            return HostMCPServer.reply(HostMCPServer.error(.null, -32700, "parse error"))
        }
        let messages = message.array ?? [message]
        guard messages.count <= 64 else {
            return HostMCPServer.reply(HostMCPServer.error(.null, -32600, "batch too large"))
        }
        var replies: [JSON] = []
        for msg in messages {
            if let answer = await respond(msg) {
                replies.append(answer)
            }
        }
        guard !replies.isEmpty else { return LoopbackHTTPServer.Response(status: 202) }
        var response = HostMCPServer.reply(message.array == nil ? replies[0] : .array(replies))
        if messages.contains(where: { $0["method"]?.string == "initialize" }) {
            response.headers["Mcp-Session-Id"] = UUID().uuidString
        }
        return response
    }

    private func respond(_ message: JSON) async -> JSON? {
        guard let method = message["method"]?.string, let id = message["id"], !id.isNull else { return nil }
        let level = config.accessLevel
        let tools = InboundMCPToolCatalog.tools(for: level)
        switch method {
        case "initialize":
            let requested = message["params"]?["protocolVersion"]?.string ?? HostMCPServer.protocolVersions[0]
            let guide = "Veil inbound control plane (access level: \(level.rawValue))."
            return HostMCPServer.result(id, [
                "protocolVersion": JSON(HostMCPServer.protocolVersions.contains(requested) ? requested : HostMCPServer.protocolVersions[0]),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "veil-control", "title": "Veil Control", "version": JSON(appVersion)],
                "instructions": JSON(guide),
            ])
        case "ping":
            return HostMCPServer.result(id, [:])
        case "tools/list":
            return HostMCPServer.result(id, ["tools": .array(tools.map { tool in
                ["name": JSON(tool.name), "description": JSON(tool.description), "inputSchema": tool.schema,
                 "annotations": ["readOnlyHint": JSON(tool.readOnly), "openWorldHint": false]]
            })])
        case "tools/call":
            guard let name = message["params"]?["name"]?.string else {
                return HostMCPServer.error(id, -32602, "invalid params")
            }
            guard InboundMCPToolCatalog.isAllowed(name, at: level) else {
                return HostMCPServer.error(id, -32601, "method not permitted at current access level")
            }
            let args = message["params"]?["arguments"] ?? [:]
            let outcome = await callTool(name, arguments: args)
            return HostMCPServer.result(id, HostMCPServer.content(outcome))
        default:
            return HostMCPServer.error(id, -32601, "method not found")
        }
    }

    // MARK: Tool Dispatch

    private func okResult(_ obj: [String: JSON]) -> HostToolResult {
        HostToolResult(json: .object(obj), isError: false)
    }

    private func errorResult(_ message: String, args: [String: String] = [:]) -> HostToolResult {
        var obj: [String: JSON] = ["ok": false, "error": JSON(message)]
        if !args.isEmpty { obj["args"] = .object(args.mapValues(JSON.string)) }
        return HostToolResult(json: .object(obj), isError: true)
    }

    private func callTool(_ name: String, arguments: JSON) async -> HostToolResult {
        do {
            switch name {
            case "veil_control_status":
                return await handleStatus()
            case "veil_control_list_projects":
                return try handleListProjects()
            case "veil_control_list_threads":
                return try handleListThreads(arguments: arguments)
            case "veil_control_get_thread":
                return try await handleGetThread(arguments: arguments)
            case "veil_control_pending_actions":
                return await handlePendingActions()
            case "veil_control_create_thread":
                return try await handleCreateThread(arguments: arguments)
            case "veil_control_send_message":
                return try await handleSendMessage(arguments: arguments)
            case "veil_control_interrupt_thread":
                return try await handleInterruptThread(arguments: arguments)
            case "veil_control_respond_approval":
                return try await handleRespondApproval(arguments: arguments)
            default:
                return errorResult("unknown tool \(name)")
            }
        } catch let error as DomainError {
            return errorResult(error.code, args: error.args)
        } catch {
            return errorResult(String(describing: error))
        }
    }

    private func handleStatus() async -> HostToolResult {
        let counts = await processor.read { state in
            (
                projects: state.projects.count,
                threads: state.threads.count,
                pendingRequests: state.requests.values.filter { $0.status == .open }.count
            )
        }
        return okResult([
            "ok": true,
            "app_version": JSON(appVersion),
            "access_level": JSON(config.accessLevel.rawValue),
            "project_count": JSON(counts.projects),
            "thread_count": JSON(counts.threads),
            "pending_request_count": JSON(counts.pendingRequests),
        ])
    }

    private func handleListProjects() throws -> HostToolResult {
        let projects = try store.projects()
        return okResult([
            "ok": true,
            "projects": .array(projects.map { project in
                [
                    "id": JSON(project.id.rawValue),
                    "name": JSON(project.name),
                    "root_path": JSON(project.rootPath),
                    "status": JSON(project.status.rawValue),
                    "is_git_repo": JSON(project.git?.isRepository ?? false),
                    "default_branch": JSON(project.git?.defaultBranch ?? ""),
                ]
            }),
        ])
    }

    private func handleListThreads(arguments: JSON) throws -> HostToolResult {
        let projectID: ProjectID?
        if let rawProject = arguments["project_id"]?.string, !rawProject.isEmpty {
            guard let parsed = ProjectID(validating: rawProject) else {
                return errorResult("invalid project_id")
            }
            projectID = parsed
        } else {
            projectID = nil
        }
        let group: ThreadGroup?
        if let rawGroup = arguments["group"]?.string, !rawGroup.isEmpty {
            switch rawGroup {
            case "pinned": group = .pinned
            case "needs_you": group = .needsYou
            case "running": group = .inProgress
            case "done": group = .done
            case "later": group = .later
            case "archived": group = .archived
            default:
                return errorResult("invalid group")
            }
        } else {
            group = nil
        }
        let limit = max(1, min(arguments["limit"]?.int ?? 30, 100))
        let threads = try store.threads(group: group, projectID: projectID, limit: limit, offset: 0)
        return okResult([
            "ok": true,
            "threads": .array(threads.map(Self.encodeThread)),
        ])
    }

    private func handleGetThread(arguments: JSON) async throws -> HostToolResult {
        guard let rawID = arguments["thread_id"]?.string, let threadID = ThreadID(validating: rawID) else {
            return errorResult("invalid thread_id")
        }
        guard let thread = try store.thread(threadID) else {
            return errorResult("thread_not_found")
        }
        let limit = max(1, min(arguments["limit"]?.int ?? 20, 50))
        let page = try store.items(in: threadID, before: nil, limit: limit, maxTextBytes: 16_384)
        let openRequests = await processor.read { state in
            state.requests.values
                .filter { $0.status == .open && ($0.threadID == threadID || $0.presentThreadID == threadID) }
                .sorted { $0.createdAt < $1.createdAt }
        }
        return okResult([
            "ok": true,
            "thread": Self.encodeThread(thread),
            "open_requests": .array(openRequests.map(Self.encodeRequest)),
            "items": .array(page.items.map { entry in
                var obj: [String: JSON] = [
                    "id": JSON(entry.item.id.rawValue),
                    "ordinal": JSON(Int(clamping: entry.item.ordinal)),
                    "kind": JSON(entry.item.kind.rawValue),
                    "status": JSON(entry.item.status.rawValue),
                    "text": JSON(entry.text),
                    "truncated": JSON(entry.truncated),
                ]
                if let tool = entry.item.toolCall {
                    obj["tool"] = JSON(tool.tool)
                }
                if let command = entry.item.command {
                    obj["command"] = JSON(command.command)
                }
                return .object(obj)
            }),
            "has_more_before": JSON(page.hasMore),
        ])
    }

    private func handlePendingActions() async -> HostToolResult {
        let open = await processor.read { state in
            state.requests.values
                .filter { $0.status == .open }
                .sorted { $0.createdAt < $1.createdAt }
        }
        return okResult([
            "ok": true,
            "pending_actions": .array(open.map(Self.encodeRequest)),
        ])
    }

    private func handleCreateThread(arguments: JSON) async throws -> HostToolResult {
        let projectID: ProjectID?
        if let rawProject = arguments["project_id"]?.string, !rawProject.isEmpty {
            guard let parsed = ProjectID(validating: rawProject) else {
                return errorResult("invalid project_id")
            }
            guard try store.project(parsed) != nil else {
                return errorResult("project_not_found")
            }
            projectID = parsed
        } else {
            projectID = nil
        }

        let instances = await processor.read { Array($0.instances.values) }
        let selectedInstance: InstanceRecord
        if let rawInstance = arguments["instance_id"]?.string, !rawInstance.isEmpty {
            guard let parsed = InstanceID(validating: rawInstance),
                  let found = instances.first(where: { $0.id == parsed && $0.state.isRunnable }) else {
                return errorResult("invalid or unavailable instance_id")
            }
            selectedInstance = found
        } else if let defaultReady = instances.first(where: { $0.state.isRunnable && $0.isDefault })
            ?? instances.first(where: { $0.state.isRunnable }) {
            selectedInstance = defaultReady
        } else {
            return errorResult("no runnable agent instance")
        }

        let workspaceMode: WorkspaceMode
        if let rawWS = arguments["workspace_mode"]?.string, !rawWS.isEmpty {
            switch rawWS {
            case "main": workspaceMode = projectID == nil ? .scratch : .main
            case "worktree": workspaceMode = projectID == nil ? .scratch : .worktree
            case "scratch": workspaceMode = .scratch
            default: return errorResult("invalid workspace_mode")
            }
        } else {
            workspaceMode = projectID == nil ? .scratch : .main
        }

        let runtimeMode: RuntimeMode
        if let rawMode = arguments["runtime_mode"]?.string, !rawMode.isEmpty {
            switch rawMode {
            case "supervised": runtimeMode = .supervised
            case "auto_accept_edits": runtimeMode = .autoAcceptEdits
            default:
                return errorResult("runtime_mode must be supervised or auto_accept_edits")
            }
        } else {
            runtimeMode = .supervised
        }

        let title = arguments["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let messageText = arguments["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialMessage = (messageText?.isEmpty == false) ? MessageInput(text: messageText!) : nil

        let spec = NewThread(
            projectID: projectID,
            title: (title?.isEmpty == false) ? title : nil,
            workMode: .direct,
            workspaceMode: workspaceMode,
            selection: ModelSelection(instance: selectedInstance.id, model: nil, options: [:]),
            runtimeMode: runtimeMode,
            initialMessage: initialMessage
        )
        let receipt = try await processor.submit(.createThread(spec), origin: .local)
        guard case let .thread(threadID, turnID) = receipt.result else {
            return errorResult("host_internal")
        }
        return okResult([
            "ok": true,
            "thread_id": JSON(threadID.rawValue),
            "turn_id": JSON(turnID?.rawValue ?? ""),
            "runtime_mode": JSON(runtimeMode.rawValue),
        ])
    }

    private func handleSendMessage(arguments: JSON) async throws -> HostToolResult {
        guard let rawThread = arguments["thread_id"]?.string, let threadID = ThreadID(validating: rawThread) else {
            return errorResult("invalid thread_id")
        }
        guard let rawText = arguments["text"]?.string, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return errorResult("text is required")
        }
        let delivery: Delivery = (arguments["delivery"]?.string == "steer") ? .steer : .queue
        let receipt = try await processor.submit(
            .sendMessage(threadID: threadID, message: MessageInput(text: rawText), delivery: delivery, route: nil),
            origin: .local
        )
        guard case let .sent(turnID, itemID, queued) = receipt.result else {
            return errorResult("host_internal")
        }
        return okResult([
            "ok": true,
            "thread_id": JSON(threadID.rawValue),
            "turn_id": JSON(turnID.rawValue),
            "item_id": JSON(itemID.rawValue),
            "queued": JSON(queued),
        ])
    }

    private func handleInterruptThread(arguments: JSON) async throws -> HostToolResult {
        guard let rawThread = arguments["thread_id"]?.string, let threadID = ThreadID(validating: rawThread) else {
            return errorResult("invalid thread_id")
        }
        _ = try await processor.submit(.interruptTurn(threadID: threadID), origin: .local)
        return okResult(["ok": true, "thread_id": JSON(threadID.rawValue)])
    }

    private func handleRespondApproval(arguments: JSON) async throws -> HostToolResult {
        guard let rawRequest = arguments["request_id"]?.string, let requestID = RequestID(validating: rawRequest) else {
            return errorResult("invalid request_id")
        }
        guard let rawDecision = arguments["decision"]?.string else {
            return errorResult("decision is required")
        }
        let kind: DecisionKind
        switch rawDecision {
        case "accept": kind = .accept
        case "decline": kind = .decline
        case "cancel": kind = .cancel
        case "answer": kind = .answer
        default: return errorResult("invalid decision")
        }
        let optionID = arguments["option_id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let feedback = arguments["feedback"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        var answers: [RequestDecision.Answer] = []
        if let rawAnswers = arguments["answers"]?.object {
            for (questionID, value) in rawAnswers.sorted(by: { $0.key < $1.key }) {
                if let s = value.string {
                    answers.append(RequestDecision.Answer(questionID: questionID, values: [s]))
                } else if let arr = value.array {
                    answers.append(RequestDecision.Answer(questionID: questionID, values: arr.compactMap(\.string)))
                }
            }
        }
        let decision = RequestDecision(kind: kind, optionID: optionID, feedback: feedback, answers: answers)
        _ = try await processor.submit(.respondToRequest(requestID: requestID, decision: decision, signatureVerified: false), origin: .local)
        return okResult(["ok": true, "request_id": JSON(requestID.rawValue)])
    }

    // MARK: Serialization Helpers

    private static func encodeThread(_ thread: ThreadRecord) -> JSON {
        [
            "id": JSON(thread.id.rawValue),
            "project_id": JSON(thread.projectID?.rawValue ?? ""),
            "title": JSON(thread.title ?? ""),
            "group": JSON(thread.group.rawValue),
            "lifecycle": JSON(thread.lifecycle.rawValue),
            "status": JSON(thread.status.rawValue),
            "runtime_mode": JSON(thread.runtimeMode.rawValue),
            "workspace_mode": JSON(thread.workspaceMode.rawValue),
            "instance_id": JSON(thread.selection.instance.rawValue),
            "pending_request_count": JSON(thread.pendingRequestCount),
        ]
    }

    private static func encodeRequest(_ req: RequestRecord) -> JSON {
        let summaryParts = [req.command, req.reason, req.paths.isEmpty ? nil : req.paths.joined(separator: ", ")]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return [
            "request_id": JSON(req.id.rawValue),
            "thread_id": JSON(req.threadID.rawValue),
            "present_thread_id": JSON(req.presentThreadID.rawValue),
            "kind": JSON(req.kind.rawValue),
            "risk": JSON(req.risk.rawValue),
            "summary": JSON(summaryParts.joined(separator: " · ")),
            "available_decisions": .array(req.options.map { opt in
                ["id": JSON(opt.id), "kind": JSON(opt.kind.rawValue), "label": JSON(opt.label ?? "")]
            }),
            "questions": .array(req.questions.map { q in
                ["id": JSON(q.id), "header": JSON(q.header ?? ""), "text": JSON(q.text),
                 "options": .array(q.options.map { JSON($0.label) })]
            }),
        ]
    }

    private static func randomToken() -> String {
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let digestA = Array(SHA256.hash(data: Data(a.utf8)))
        let digestB = Array(SHA256.hash(data: Data(b.utf8)))
        var diff: UInt8 = 0
        for i in 0..<digestA.count {
            diff |= digestA[i] ^ digestB[i]
        }
        return diff == 0
    }
}
