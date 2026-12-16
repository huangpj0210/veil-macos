import Foundation
import Network
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

private final class MockOpenCodeServer: @unchecked Sendable {
    struct RecordedRequest: Sendable {
        var method: String
        var path: String
        var body: JSONValue?
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.veildawn.veil.test.mock-opencode")
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private(set) var port: UInt16 = 0

    private struct State {
        var sseConnections: [NWConnection] = []
        var requests: [RecordedRequest] = []
        var handler: (@Sendable (String, String, JSONValue?) -> (Int, JSONValue))?
    }

    init(handler: @escaping @Sendable (String, String, JSONValue?) -> (Int, JSONValue)) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
        lock.withLock { $0.handler = handler }

        let sem = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { sem.signal() }
            if case .failed = state { sem.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + 5)
        guard let bound = listener.port?.rawValue else {
            listener.cancel()
            throw POSIXError(.EADDRNOTAVAIL)
        }
        port = bound
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    var recordedRequests: [RecordedRequest] {
        lock.withLock(\.requests)
    }

    func sendSSE(_ payload: JSONValue) {
        guard let data = try? payload.serialized() else { return }
        var frame = Data("data: ".utf8)
        frame.append(data)
        frame.append(Data("\n\n".utf8))
        let conns = lock.withLock(\.sseConnections)
        for conn in conns {
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    func stop() {
        listener.cancel()
        let conns = lock.withLock { state -> [NWConnection] in
            defer { state.sseConnections.removeAll() }
            return state.sseConnections
        }
        for conn in conns { conn.cancel() }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHTTP(conn, buffer: Data())
    }

    private func readHTTP(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let chunk { buf.append(chunk) }
            if let sep = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headData = buf[..<sep.lowerBound]
                let headStr = String(decoding: headData, as: UTF8.self)
                let lines = headStr.split(separator: "\r\n", omittingEmptySubsequences: false)
                let reqLine = lines.first?.split(separator: " ") ?? []
                let method = reqLine.count > 0 ? String(reqLine[0]) : "GET"
                let fullTarget = reqLine.count > 1 ? String(reqLine[1]) : "/"
                let path = fullTarget.split(separator: "?").first.map(String.init) ?? fullTarget

                var contentLength = 0
                for line in lines.dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                       let len = Int(parts[1].trimmingCharacters(in: .whitespaces)) {
                        contentLength = len
                    }
                }
                let bodyStart = sep.upperBound
                if buf.count - bodyStart >= contentLength {
                    let bodyData = Data(buf[bodyStart..<(bodyStart + contentLength)])
                    let parsedBody = bodyData.isEmpty ? nil : (try? JSONValue.parse(bodyData))
                    self.dispatch(conn: conn, method: method, path: path, body: parsedBody)
                    return
                }
            }
            if isComplete {
                conn.cancel()
            } else {
                self.readHTTP(conn, buffer: buf)
            }
        }
    }

    private func dispatch(conn: NWConnection, method: String, path: String, body: JSONValue?) {
        lock.withLock { $0.requests.append(RecordedRequest(method: method, path: path, body: body)) }
        if method == "GET" && path == "/event" {
            let head = Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n".utf8)
            lock.withLock { $0.sseConnections.append(conn) }
            conn.send(content: head, completion: .contentProcessed { _ in })
            sendSSE(["type": "server.connected", "properties": [:]])
            return
        }
        let handler = lock.withLock(\.handler)
        let (status, json) = handler?(method, path, body) ?? (200, .null)
        let bodyData = (json == .null) ? Data() : ((try? json.serialized()) ?? Data())
        let head = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(bodyData)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }
}

private func makeOpenCodeSessionRequest(
    resumeID: String? = nil,
    runtimeMode: RuntimeMode = .supervised
) -> SessionRequest {
    var req = SessionRequest(
        threadID: ThreadID("thr_oc_1"),
        sessionID: SessionID("ses_oc_1"),
        instanceID: InstanceID("ins_oc_1"),
        workspacePath: "/tmp/oc-work",
        selection: ModelSelection(instance: InstanceID("ins_oc_1"), model: "opencode/coder-2", options: ["effort": "medium"]),
        runtimeMode: runtimeMode,
        resumeNativeSessionID: resumeID,
        systemInstructions: "Follow Veil rules.",
        environment: [:],
        mcp: McpEndpoint(url: "http://127.0.0.1:9999/mcp", token: "secret-mcp-token")
    )
    req.defaultModelID = "opencode/coder-2"
    return req
}

@Suite(.serialized) struct OpenCodeSessionTests {
    @Test(arguments: [true, false])
    func sessionLifecycleStreamingApprovalsQuestionsCompactInterruptAndRollback(accepted: Bool) async throws {
        let serverRef = OSAllocatedUnfairLock<MockOpenCodeServer?>(initialState: nil)
        let server = try MockOpenCodeServer { method, path, body in
            switch (method, path) {
            case ("POST", "/mcp"):
                return (200, ["veil": ["status": "connected"]])
            case ("GET", "/provider"):
                return (200, [
                    "connected": ["opencode"],
                    "default": ["opencode": "coder-2"],
                    "all": [[
                        "id": "opencode",
                        "name": "OpenCode",
                        "models": [
                            "coder-2": [
                                "id": "coder-2",
                                "name": "Coder 2",
                                "limit": ["context": 128_000],
                                "variants": ["low": [:], "medium": [:], "high": [:]],
                            ],
                        ],
                    ]],
                ])
            case ("GET", "/command"):
                return (200, [["name": "review", "description": "Review changes", "hints": ["target"]]])
            case ("POST", "/session"):
                return (200, ["id": "ses_native_1", "directory": "/tmp/oc-work"])
            case ("GET", "/session/ses_native_1"):
                return (200, ["id": "ses_native_1", "directory": "/tmp/oc-work"])
            case ("PATCH", "/session/ses_native_1"), ("PATCH", "/session/ses_forked_1"):
                return (200, ["id": "ses_native_1"])
            case ("POST", "/session/ses_native_1/prompt_async"):
                let msgID = body?["messageID"]?.string ?? "msg_1"
                let firstPrompt = !(body?["parts"]?.array?.first?["text"]?.string?.contains("Steer") ?? false)
                let s = serverRef.withLock { $0 }
                if firstPrompt {
                    Task.detached {
                        try? await Task.sleep(for: .milliseconds(20))
                        s?.sendSSE([
                            "type": "message.updated",
                            "properties": ["sessionID": "ses_native_1", "info": ["id": .string(msgID), "role": "user"]],
                        ])
                        s?.sendSSE([
                            "type": "message.updated",
                            "properties": ["sessionID": "ses_native_1", "info": ["id": "msg_asst_1", "role": "assistant", "parentID": .string(msgID)]],
                        ])
                        s?.sendSSE([
                            "type": "message.part.updated",
                            "properties": [
                                "sessionID": "ses_native_1",
                                "part": ["id": "prt_txt_1", "sessionID": "ses_native_1", "messageID": "msg_asst_1", "type": "text", "text": "Hel"],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "message.part.delta",
                            "properties": [
                                "sessionID": "ses_native_1",
                                "messageID": "msg_asst_1",
                                "partID": "prt_txt_1",
                                "field": "text",
                                "delta": "lo!",
                            ],
                        ])
                        s?.sendSSE([
                            "type": "message.part.updated",
                            "properties": [
                                "sessionID": "ses_native_1",
                                "part": [
                                    "id": "prt_bash_1",
                                    "sessionID": "ses_native_1",
                                    "messageID": "msg_asst_1",
                                    "type": "tool",
                                    "callID": "call_bash_1",
                                    "tool": "bash",
                                    "state": [
                                        "status": "running",
                                        "input": ["command": "echo hi"],
                                        "metadata": ["output": "hi\n"],
                                        "time": ["start": 1],
                                    ],
                                ],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "message.part.updated",
                            "properties": [
                                "sessionID": "ses_native_1",
                                "part": [
                                    "id": "prt_task_1",
                                    "sessionID": "ses_native_1",
                                    "messageID": "msg_asst_1",
                                    "type": "tool",
                                    "callID": "call_task_1",
                                    "tool": "task",
                                    "state": [
                                        "status": "running",
                                        "input": ["description": "Inspect subagent", "subagent_type": "explore"],
                                        "metadata": ["sessionId": "ses_sub_1"],
                                    ],
                                ],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "message.part.updated",
                            "properties": [
                                "sessionID": "ses_sub_1",
                                "part": [
                                    "id": "prt_sub_1",
                                    "sessionID": "ses_sub_1",
                                    "messageID": "msg_sub_1",
                                    "type": "text",
                                    "text": "Subagent finished step",
                                ],
                            ],
                        ])
                        s?.sendSSE(["type": "session.idle", "properties": ["sessionID": "ses_sub_1"]])
                        s?.sendSSE([
                            "type": "permission.asked",
                            "properties": [
                                "id": "per_1",
                                "sessionID": "ses_native_1",
                                "permission": "bash",
                                "patterns": ["rm -rf tmp"],
                                "metadata": ["command": "rm -rf tmp"],
                                "tool": ["messageID": "msg_asst_1", "callID": "call_bash_1"],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "question.asked",
                            "properties": [
                                "id": "que_1",
                                "sessionID": "ses_native_1",
                                "questions": [[
                                    "header": "Mode",
                                    "question": "Proceed?",
                                    "options": [["label": "Yes"], ["label": "No"]],
                                    "multiple": false,
                                    "custom": true,
                                ]],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "todo.updated",
                            "properties": [
                                "sessionID": "ses_native_1",
                                "todos": [["content": "Run checks", "status": "in_progress"]],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "message.part.updated",
                            "properties": [
                                "sessionID": "ses_native_1",
                                "part": [
                                    "id": "prt_step_1",
                                    "sessionID": "ses_native_1",
                                    "messageID": "msg_asst_1",
                                    "type": "step-finish",
                                    "tokens": ["input": 50, "output": 20, "reasoning": 5, "cache": ["read": 100, "write": 0]],
                                ],
                            ],
                        ])
                    }
                } else {
                    s?.sendSSE([
                        "type": "message.updated",
                        "properties": ["sessionID": "ses_native_1", "info": ["id": "msg_asst_1", "role": "assistant", "parentID": .string(msgID), "time": ["completed": 2]]],
                    ])
                }
                return (204, .null)
            case ("POST", "/permission/per_1/reply"):
                return (200, .bool(accepted))
            case ("POST", "/question/que_1/reply"):
                return (200, .bool(true))
            case ("POST", "/session/ses_native_1/summarize"):
                return (200, .bool(true))
            case ("POST", "/session/ses_native_1/abort"):
                return (200, .bool(true))
            case ("GET", "/session/ses_native_1/children"):
                return (200, [["id": "ses_child_1"]])
            case ("POST", "/session/ses_child_1/abort"):
                return (200, .bool(true))
            case ("GET", "/session/ses_native_1/message"):
                return (200, [
                    ["info": ["id": "msg_u1", "role": "user"]],
                    ["info": ["id": "msg_a1", "role": "assistant"]],
                    ["info": ["id": "msg_u2", "role": "user"]],
                ])
            case ("POST", "/session/ses_native_1/fork"):
                return (200, ["id": "ses_forked_1"])
            default:
                return (200, .null)
            }
        }
        serverRef.withLock { $0 = server }
        defer { server.stop() }

        let client = OpenCodeClient(baseURL: server.baseURL, password: "pw", directory: "/tmp/oc-work", trace: nil)
        let session = OpenCodeSession(client: client, server: nil, workspace: "/tmp/oc-work", request: makeOpenCodeSessionRequest())
        try await session.initialize()

        let collectorLock = OSAllocatedUnfairLock<[SessionEvent]>(initialState: [])
        let requestsReady = AsyncStream<Void>.makeStream()
        let firstTurnDone = AsyncStream<Void>.makeStream()
        let secondTurnDone = AsyncStream<Void>.makeStream()

        let collectTask = Task {
            var seenRequests = 0
            var completedTurns = 0
            for await evt in session.events {
                collectorLock.withLock { $0.append(evt) }
                if case .requestOpened = evt.event {
                    seenRequests += 1
                    if seenRequests == 2 { requestsReady.continuation.finish() }
                }
                if case .turnCompleted = evt.event {
                    completedTurns += 1
                    if completedTurns == 1 { firstTurnDone.continuation.finish() }
                    if completedTurns == 2 {
                        secondTurnDone.continuation.finish()
                        break
                    }
                }
            }
        }

        try await session.startTurn(TurnStart(
            turnID: TurnID("trn_1"),
            input: [TurnInput(itemID: ItemID("itm_1"), text: "Hello OpenCode")],
            selection: ModelSelection(instance: InstanceID("ins_oc_1"), model: "opencode/coder-2", options: ["effort": "medium"]),
            runtimeMode: .supervised
        ))

        for await _ in requestsReady.stream {}
        try await session.steer(TurnInput(itemID: ItemID("itm_2"), text: "Steer follow-up"))
        let permission = try await session.deliverDecision(requestID: .make(), nativeRequestID: "per_1", kind: .commandApproval,
                                                           decision: RequestDecision(kind: .decline, feedback: "No rm -rf"))
        #expect(permission == (accepted ? .confirmed : .failed))
        let question = try await session.deliverDecision(requestID: .make(), nativeRequestID: "que_1", kind: .question,
            decision: RequestDecision(kind: .answer, answers: [.init(questionID: "question-0-mode", values: ["Yes"])]))
        #expect(question == .confirmed)
        // A session becoming idle withdraws outstanding native requests. The
        // mock must finish this turn only after both replies, never on steer.
        server.sendSSE(["type": "session.idle", "properties": ["sessionID": "ses_native_1"]])
        for await _ in firstTurnDone.stream {}

        // Compact turn
        try await session.compact()
        for await _ in secondTurnDone.stream {}
        _ = await collectTask.value

        // Interrupt and Rollback
        try await session.interrupt()
        try await session.rollback(turns: 1)
        await session.close()

        let collector = collectorLock.withLock { $0 }
        let requests = server.recordedRequests
        #expect(requests.contains { $0.method == "POST" && $0.path == "/mcp" })
        #expect(requests.filter { $0.method == "POST" && $0.path == "/session/ses_native_1/prompt_async" }.count == 2)
        #expect(requests.contains { $0.method == "POST" && $0.path == "/permission/per_1/reply" && $0.body?["reply"] == "reject" && $0.body?["message"] == "No rm -rf" })
        #expect(requests.contains { $0.method == "POST" && $0.path == "/question/que_1/reply" && $0.body?["answers"] == [["Yes"]] })
        #expect(requests.contains { $0.method == "POST" && $0.path == "/session/ses_native_1/summarize" })
        #expect(requests.contains { $0.method == "POST" && $0.path == "/session/ses_native_1/abort" })
        #expect(requests.contains { $0.method == "POST" && $0.path == "/session/ses_child_1/abort" })
        #expect(requests.contains { $0.method == "POST" && $0.path == "/session/ses_native_1/fork" && $0.body?["messageID"] == "msg_u2" })

        #expect(collector.contains { if case .modelsPublished = $0.event { true } else { false } })
        #expect(collector.contains { if case .slashCommandsPublished = $0.event { true } else { false } })
        #expect(collector.contains { if case .sessionReady("ses_native_1") = $0.event { true } else { false } })
        #expect(collector.contains { if case .textDelta(nativeItemID: "prt_txt_1", kind: .assistantMessage, text: "lo!") = $0.event { true } else { false } })
        #expect(collector.contains { if case .commandOutputDelta(nativeItemID: "call_bash_1", chunk: "hi\n") = $0.event { true } else { false } })
        #expect(collector.contains { if case let .itemCompleted(item) = $0.event, item.nativeID == "call_task_1" { item.toolCall?.subagent?.driver == "opencode" } else { false } })
        #expect(collector.contains { if case .planUpdated = $0.event { true } else { false } })
        #expect(collector.contains { if case .contextUpdated(nil) = $0.event { true } else { false } })
    }

    @Test func localIsolatedProbeAndCatalogHarvest() async throws {
        let inheritedPath = ProcessInfo.processInfo.environment["PATH"]
        guard let executable = ExecutableLocator.find("opencode", path: inheritedPath, extraDirectories: OpenCodeDriver.defaultDirectories),
              let verOut = try? await CommandRunner.run(executable, ["--version"], environment: ["PATH": inheritedPath ?? "/usr/bin:/bin"], timeout: .seconds(15)),
              verOut.succeeded,
              let version = SemanticVersion(verOut.stdout),
              version >= OpenCodeDriver.minimumVersion else {
            return
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("veil-opencode-live-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let config = root.appendingPathComponent("config")
        let data = root.appendingPathComponent("data")
        let state = root.appendingPathComponent("state")
        let cache = root.appendingPathComponent("cache")
        let tmp = root.appendingPathComponent("tmp")
        let work = root.appendingPathComponent("work")
        for dir in [home, config, data, state, cache, tmp, work] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let env: [String: String] = [
            "PATH": inheritedPath ?? "/usr/bin:/bin",
            "HOME": home.path,
            "XDG_CONFIG_HOME": config.path,
            "XDG_DATA_HOME": data.path,
            "XDG_STATE_HOME": state.path,
            "XDG_CACHE_HOME": cache.path,
            "TMPDIR": tmp.path + "/",
            "OPENCODE_CONFIG_CONTENT": "{}",
            "VEIL_AGENT_INSTANCE": "ins_oc_live_test",
        ]

        let driver = OpenCodeDriver()
        let probeResult = await driver.probe(ProbeContext(instanceID: InstanceID("ins_oc_live_test"), environment: env, executablePath: executable))
        #expect(probeResult.state == .ready)
        #expect(probeResult.version == version.description)

        let harvestResult = await driver.harvestCatalog(HarvestContext(
            instanceID: InstanceID("ins_oc_live_test"),
            environment: env,
            executablePath: executable,
            workspacePath: work.path
        ))
        #expect(harvestResult.error == nil)
        #expect(!harvestResult.models.isEmpty)
        #expect(harvestResult.models.allSatisfy { $0.providerID != nil && $0.effortOptionsKnown })
    }

    @Test func sessionStatusRetryEmitsAndSettlesOnBusyAndError() async throws {
        let serverRef = OSAllocatedUnfairLock<MockOpenCodeServer?>(initialState: nil)
        let server = try MockOpenCodeServer { method, path, body in
            switch (method, path) {
            case ("POST", "/mcp"):
                return (200, ["veil": ["status": "connected"]])
            case ("GET", "/provider"):
                return (200, [
                    "connected": ["opencode"],
                    "default": ["opencode": "coder-2"],
                    "all": [[
                        "id": "opencode",
                        "name": "OpenCode",
                        "models": ["coder-2": ["id": "coder-2", "name": "Coder 2"]],
                    ]],
                ])
            case ("GET", "/command"):
                return (200, [])
            case ("POST", "/session"):
                return (200, ["id": "ses_native_retry", "directory": "/tmp/oc-work"])
            case ("PATCH", "/session/ses_native_retry"):
                return (200, ["id": "ses_native_retry"])
            case ("POST", "/session/ses_native_retry/prompt_async"):
                let s = serverRef.withLock { $0 }
                let msgID = body?["messageID"]?.string ?? "msg_1"
                let text = body?["parts"]?.array?.first?["text"]?.string ?? ""
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(20))
                    s?.sendSSE([
                        "type": "message.updated",
                        "properties": ["sessionID": "ses_native_retry", "info": ["id": .string(msgID), "role": "user"]],
                    ])
                    if text == "recover" {
                        s?.sendSSE([
                            "type": "session.status",
                            "properties": [
                                "sessionID": "ses_native_retry",
                                "status": ["type": "retry", "attempt": 1, "next": 1900000000123, "message": "Temporary hiccup. For more information, pass `verbose: true` in the second argument to fetch()"],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "session.status",
                            "properties": ["sessionID": "ses_native_retry", "status": ["type": "busy"]],
                        ])
                        s?.sendSSE(["type": "session.idle", "properties": ["sessionID": "ses_native_retry"]])
                    } else {
                        s?.sendSSE([
                            "type": "session.status",
                            "properties": [
                                "sessionID": "ses_native_retry",
                                "status": ["type": "retry", "attempt": 1, "message": "Cannot connect to API: ECONNRESET. For more information, pass `verbose: true` in the second argument to fetch()"],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "session.status",
                            "properties": [
                                "sessionID": "ses_native_retry",
                                "status": ["type": "retry", "attempt": 2, "message": "Cannot connect to API: ECONNRESET"],
                            ],
                        ])
                        s?.sendSSE([
                            "type": "session.error",
                            "properties": [
                                "sessionID": "ses_native_retry",
                                "error": ["name": "APIError", "data": ["message": "Cannot connect to API: ECONNRESET. For more information, pass `verbose: true` in the second argument to fetch()"]],
                            ],
                        ])
                    }
                }
                return (204, .null)
            default:
                return (200, [:])
            }
        }
        serverRef.withLock { $0 = server }
        defer { server.stop() }

        let client = OpenCodeClient(baseURL: server.baseURL, password: nil, directory: "/tmp/oc-work", trace: nil)
        let session = OpenCodeSession(client: client, server: nil, workspace: "/tmp/oc-work", request: makeOpenCodeSessionRequest())
        try await session.initialize()

        let collected = OSAllocatedUnfairLock<[SessionEvent]>(initialState: [])
        let turn1Done = AsyncStream<Void>.makeStream()
        let turn2Done = AsyncStream<Void>.makeStream()
        let collectorTask = Task {
            var completed = 0
            for await ev in session.events {
                collected.withLock { $0.append(ev) }
                if case .turnCompleted = ev.event {
                    completed += 1
                    if completed == 1 { turn1Done.continuation.finish() }
                    if completed == 2 { turn2Done.continuation.finish(); break }
                }
            }
        }

        // Turn 1: retry settles cleanly when session.status becomes busy.
        try await session.startTurn(TurnStart(
            turnID: TurnID("trn_retry_1"),
            input: [TurnInput(itemID: ItemID("itm_retry_1"), text: "recover")],
            selection: ModelSelection(instance: InstanceID("ins_oc_1"), model: "opencode/coder-2"),
            runtimeMode: .supervised
        ))
        for await _ in turn1Done.stream {}

        // Turn 2: retry updates on attempt 2 and settles as failed on session.error.
        try await session.startTurn(TurnStart(
            turnID: TurnID("trn_retry_2"),
            input: [TurnInput(itemID: ItemID("itm_retry_2"), text: "fail")],
            selection: ModelSelection(instance: InstanceID("ins_oc_1"), model: "opencode/coder-2"),
            runtimeMode: .supervised
        ))
        for await _ in turn2Done.stream {}
        _ = await collectorTask.value
        await session.close()

        let events = collected.withLock { $0 }.map(\.event)
        let retryStarts = events.compactMap { ev -> AgentItem? in
            if case let .itemStarted(item) = ev, item.nativeID == "upstream-retry" { return item }
            return nil
        }
        #expect(retryStarts.count == 2)
        #expect(retryStarts[0].error?.args["attempt"] == "1")
        #expect(retryStarts[0].error?.args["retryAtMs"] == "1900000000123")
        #expect(retryStarts[0].error?.args["detail"] == "Temporary hiccup.")

        let retryUpdates = events.compactMap { ev -> AgentItem? in
            if case let .itemUpdated(item) = ev, item.nativeID == "upstream-retry" { return item }
            return nil
        }
        #expect(retryUpdates.count == 1)
        #expect(retryUpdates[0].error?.args["retryAtMs"] == nil)
        #expect(retryUpdates[0].error?.args["attempt"] == "2")

        let retryCompletions = events.compactMap { ev -> AgentItem? in
            if case let .itemCompleted(item) = ev, item.nativeID == "upstream-retry" { return item }
            return nil
        }
        #expect(retryCompletions.count == 2)
        #expect(retryCompletions[0].status == .completed)
        #expect(retryCompletions[1].status == .failed)

        let outcomes = events.compactMap { ev -> TurnOutcome? in
            if case let .turnCompleted(outcome) = ev { return outcome }
            return nil
        }
        #expect(outcomes.count == 2)
        #expect(outcomes[0] == .completed)
        #expect(outcomes[1] == .failed(DomainError(VPErrorCode.providerTurnFailed, [
            "driver": "opencode",
            "reason": "Cannot connect to API: ECONNRESET.",
        ])))
    }
}
