import Darwin
import Foundation
import os
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilTransport
@testable import VeilEngine
@testable import VeilHostServices
@testable import VeilProviders
@testable import VeilSystem

private final class StubDriver: ProviderDriver, @unchecked Sendable {
    let kind: String
    private let onOpen: @Sendable (SessionRequest) async throws -> any ProviderSession

    init(kind: String = "stub", onOpen: @escaping @Sendable (SessionRequest) async throws -> any ProviderSession) {
        self.kind = kind
        self.onOpen = onOpen
    }

    func probe(_ context: ProbeContext) async -> ProbeResult {
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .fullAccess])
        caps.resume = true
        return ProbeResult(state: .ready, capabilities: caps, models: [ModelInfo(id: "stub-1", isDefault: true)])
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        try await onOpen(request)
    }
}

private final class StubSession: ProviderSession, @unchecked Sendable {
    let capabilities: Capabilities
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private let onTurn: @Sendable (TurnStart, AsyncStream<SessionEvent>.Continuation) async throws -> Void
    private let onClose: @Sendable () async -> Void

    init(onTurn: @escaping @Sendable (TurnStart, AsyncStream<SessionEvent>.Continuation) async throws -> Void,
         onClose: @escaping @Sendable () async -> Void = {}) {
        var caps = Capabilities(permissionModes: [.supervised, .autoAcceptEdits, .fullAccess])
        caps.resume = true
        self.capabilities = caps
        var captured: AsyncStream<SessionEvent>.Continuation!
        self.events = AsyncStream { captured = $0 }
        self.continuation = captured
        self.onTurn = onTurn
        self.onClose = onClose
    }

    func startTurn(_ turn: TurnStart) async throws {
        try await onTurn(turn, continuation)
    }

    func steer(_ input: TurnInput) async throws {}
    func interrupt() async throws {}
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {}

    func close() async {
        await onClose()
        continuation.finish()
    }
}

@Suite(.serialized) struct HostHardeningTests {
    @Test func idleSessionReapingClosesProviderSessionAndRevokesMCPToken() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-reap-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-reap-\(UUID().uuidString.prefix(8)).sock"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: dir)
            try? FileManager.default.removeItem(atPath: socket)
        }

        let captured = OSAllocatedUnfairLock<(mcp: McpEndpoint?, closes: Int)>(initialState: (nil, 0))
        let turnEvents = OSAllocatedUnfairLock<AsyncStream<SessionEvent>.Continuation?>(initialState: nil)
        let driver = StubDriver(kind: "stubreap") { request in
            captured.withLock { $0.mcp = request.mcp }
            return StubSession(onTurn: { _, continuation in
                turnEvents.withLock { $0 = continuation }
                continuation.yield(SessionEvent(.sessionReady(nativeSessionID: "nat-reap")))
                continuation.yield(SessionEvent(.turnStarted(nativeTurnID: "turn-1")))
                continuation.yield(SessionEvent(.textDelta(nativeItemID: "m1", kind: .assistantMessage, text: "done")))
            }, onClose: {
                captured.withLock { $0.closes += 1 }
            })
        }

        var config = VeilHost.Configuration(
            dataDirectory: dir,
            socketPath: socket,
            worktreesRoot: (dir as NSString).appendingPathComponent("worktrees"),
            scratchRoot: (dir as NSString).appendingPathComponent("scratch"),
            drivers: [ReplayDriver(), driver],
            resolveLoginShell: false,
            appVersion: "test",
            probeOnStart: false
        )
        config.sessionIdleTimeout = .milliseconds(250)
        config.parkedSessionIdleTimeout = .milliseconds(250)
        config.sessionReapInterval = .milliseconds(50)

        let host = try await VeilHost.start(config)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()

        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        defer { client.close() }
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let inst = try #require(providers.providers.first { $0.driver == "stubreap" }).id

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = inst }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Hello"; $0.clientMessageID = "c-1" }
        })
        let sub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let active = try await follow(sub.items, into: ThreadModel(), apply: apply, until: { model in
            model.activeTurn != nil && model.timeline.contains { $0.kind == .assistantMessage }
        })

        let mcp = try #require(captured.withLock { $0.mcp })
        func postToolsList() async throws -> Int {
            var req = URLRequest(url: URL(string: mcp.url)!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(mcp.token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.connectionProxyDictionary = [:]
            let (_, resp) = try await URLSession(configuration: sessionConfig).data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode ?? 0
        }

        // Keep the session active while establishing the positive control.
        // Once idle, the reaper can legitimately win a race with the HTTP call.
        #expect(try await postToolsList() == 200)
        let events = try #require(turnEvents.withLock { $0 })
        events.yield(SessionEvent(.turnCompleted(.completed)))
        _ = try await follow(sub.items, into: active, apply: apply, until: { model in
            model.activeTurn == nil && model.turns.values.contains { $0.status == .completed }
        })
        client.cancel(stream: sub.sid)

        let deadline = ContinuousClock.now + .seconds(4)
        while captured.withLock({ $0.closes }) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(captured.withLock { $0.closes } >= 1)
        #expect(try await postToolsList() == 401)
    }

    @Test func mcpStdioBridgeRecoversFromServerErrorAndExitsCleanlyOn401() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let server = try LoopbackHTTPServer { _ in
            let n = count.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 1 {
                return LoopbackHTTPServer.Response(status: 500, body: Data("error".utf8))
            }
            if n == 2 {
                return LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "application/json"],
                                                   body: Data(#"{"jsonrpc":"2.0","id":2,"result":{"ok":true}}"#.utf8))
            }
            return LoopbackHTTPServer.Response(status: 401, body: Data("unauthorized".utf8))
        }
        defer { server.stop() }

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let token = String(repeating: "a", count: 64)
        defer {
            try? inputPipe.fileHandleForWriting.close()
            try? outputPipe.fileHandleForWriting.close()
        }

        let bridgeTask = Task.detached {
            try await MCPStdioBridge.forward(
                address: "http://127.0.0.1:\(server.port)/mcp",
                token: token,
                input: inputPipe.fileHandleForReading,
                output: outputPipe.fileHandleForWriting,
                requestTimeout: 1.0
            )
        }

        let lines = AsyncStream<String> { continuation in
            DispatchQueue.global().async {
                let handle = outputPipe.fileHandleForReading
                var buf = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    buf.append(chunk)
                    while let nl = buf.firstIndex(of: 10) {
                        let line = String(decoding: buf[..<nl], as: UTF8.self)
                        buf.removeSubrange(...nl)
                        continuation.yield(line)
                    }
                }
                continuation.finish()
            }
        }
        var iter = lines.makeAsyncIterator()

        try inputPipe.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n".utf8))
        let firstLine = try #require(await iter.next())
        let firstJSON = try JSONValue.parse(Data(firstLine.utf8))
        #expect(firstJSON["id"]?.int == 1)
        #expect(firstJSON["error"]?["code"]?.int == -32000)

        try inputPipe.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n".utf8))
        let secondLine = try #require(await iter.next())
        let secondJSON = try JSONValue.parse(Data(secondLine.utf8))
        #expect(secondJSON["id"]?.int == 2)
        #expect(secondJSON["result"]?["ok"]?.bool == true)

        try inputPipe.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}\n".utf8))
        try await bridgeTask.value
    }

    @Test func trackedSubprocessIsRejectedByHostUnixSocket() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-peer-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-peer-\(UUID().uuidString.prefix(8)).sock"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: dir)
            try? FileManager.default.removeItem(atPath: socket)
        }

        let probeResult = OSAllocatedUnfairLock<String?>(initialState: nil)
        let script = """
        import socket, sys
        sys.stdin.readline()
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(2.0)
        s.connect(sys.argv[1])
        try:
            chunk = s.recv(1024)
            print("rejected" if chunk == b"" else "accepted", flush=True)
        except (BrokenPipeError, ConnectionResetError, TimeoutError, OSError) as e:
            print("timeout" if isinstance(e, TimeoutError) else "rejected", flush=True)
        """
        let childHolder = OSAllocatedUnfairLock<ChildProcess?>(initialState: nil)
        let driver = StubDriver(kind: "stubpeer") { request in
            let proc = try ChildProcess(executable: "/usr/bin/python3", arguments: ["-u", "-c", script, socket],
                                        environment: [:], directory: nil, pipeStdin: true)
            childHolder.withLock { $0 = proc }
            request.processObserver?.started(proc.stamp, kind: "agent", owner: "test")
            _ = proc.write(Data("go\n".utf8))
            proc.closeStdin()
            return StubSession(onTurn: { _, continuation in
                var out = Data()
                for await chunk in proc.stdout { out.append(chunk) }
                _ = await proc.wait(timeout: .seconds(5))
                request.processObserver?.exited(proc.stamp)
                let text = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                probeResult.withLock { $0 = text }
                continuation.yield(SessionEvent(.sessionReady(nativeSessionID: "nat-peer")))
                continuation.yield(SessionEvent(.turnStarted(nativeTurnID: "turn-peer")))
                continuation.yield(SessionEvent(.turnCompleted(.completed)))
            }, onClose: {
                await proc.terminate(grace: .milliseconds(200))
                request.processObserver?.exited(proc.stamp)
            })
        }

        let config = VeilHost.Configuration(
            dataDirectory: dir,
            socketPath: socket,
            worktreesRoot: (dir as NSString).appendingPathComponent("worktrees"),
            scratchRoot: (dir as NSString).appendingPathComponent("scratch"),
            drivers: [ReplayDriver(), driver],
            resolveLoginShell: false,
            appVersion: "test",
            probeOnStart: false
        )
        let host = try await VeilHost.start(config)
        defer {
            Task {
                await childHolder.withLock { $0 }?.terminate(grace: .milliseconds(200))
                await host.shutdown()
            }
        }
        try await host.probeProviders()

        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        defer { client.close() }
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let inst = try #require(providers.providers.first { $0.driver == "stubpeer" }).id

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = inst }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Probe socket"; $0.clientMessageID = "c-peer" }
        })
        let sub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        _ = try await follow(sub.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { model in
            model.activeTurn == nil && model.turns.values.contains { $0.status == .completed }
        })
        client.cancel(stream: sub.sid)

        #expect(probeResult.withLock { $0 } == "rejected")
        let info: VPHostInfo = try await client.call(.hostInfo)
        #expect(!info.hostID.isEmpty)
    }

    @Test func gatewayOversizedResponseReturnsFrameTooLargeWithoutDroppingConnection() async throws {
        let fixture = Fixture()
        let huge = String(repeating: "x", count: 9 * 1024 * 1024)
        let driver = StubDriver(kind: "stubbig") { _ in
            StubSession(onTurn: { _, continuation in
                continuation.yield(SessionEvent(.sessionReady(nativeSessionID: "nat-big")))
                continuation.yield(SessionEvent(.turnStarted(nativeTurnID: "turn-big")))
                continuation.yield(SessionEvent(.itemStarted(AgentItem(nativeID: "big-item", kind: .assistantMessage, status: .completed, text: huge))))
                continuation.yield(SessionEvent(.turnCompleted(.completed)))
            })
        }
        let host = try await fixture.start(others: [driver])
        defer { Task { await host.shutdown() } }

        let client = try await fixture.client()
        defer { client.close() }
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let inst = try #require(providers.providers.first { $0.driver == "stubbig" }).id

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = inst }
            $0.runtimeMode = .fullAccess
            $0.initialMessage = .with { $0.text = "Send huge reply"; $0.clientMessageID = "c-big" }
        })
        let threadID = try #require(ThreadID(validating: created.threadID))
        var bigItemID: String?
        let deadline = ContinuousClock.now + .seconds(5)
        while bigItemID == nil && ContinuousClock.now < deadline {
            bigItemID = await host.context.processor.read { state in
                state.items.values.first {
                    $0.threadID == threadID && $0.kind == .assistantMessage && $0.status == .completed
                }?.id.rawValue
            }
            if bigItemID == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        let itemID = try #require(bigItemID)

        // Subscribing after completion uses a truncated snapshot (<8 MiB),
        // then item.body requests the full 9 MiB body.
        let sub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let model = try await follow(sub.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { model in
            model.hasSnapshot && model.timeline.contains { $0.id == itemID }
        })
        client.cancel(stream: sub.sid)

        let bigItem = try #require(model.timeline.first { $0.id == itemID })
        await #expect {
            let _: VPItemBodyResponse = try await client.call(.itemBody, VPItemBodyRequest.with { $0.itemID = bigItem.id }, as: VPItemBodyResponse.self)
        } throws: { error in
            (error as? VPRemoteError)?.code == VPErrorCode.protocolFrameTooLarge
        }

        let info: VPHostInfo = try await client.call(.hostInfo)
        #expect(!info.hostID.isEmpty)
    }

    @Test func threadSnapshotRespects100KBWireBudgetAndPagesEarlierItems() async throws {
        let fixture = Fixture()
        let paragraph = String(repeating: "Detailed response content with file references and verification notes. ", count: 24)
        let driver = StubDriver(kind: "stubbudget") { _ in
            StubSession(onTurn: { turn, continuation in
                continuation.yield(SessionEvent(.sessionReady(nativeSessionID: "nat-budget")))
                continuation.yield(SessionEvent(.turnStarted(nativeTurnID: "turn-\(turn.turnID.rawValue)")))
                let promptText = turn.input.map(\.text).joined(separator: "\n")
                if promptText == "Turn 1" {
                    var details = ToolCallDetails(tool: "spawnAgent", argumentsSummary: "helper")
                    details.subagent = NativeSubagent(driver: "codex", name: "early-helper")
                    continuation.yield(SessionEvent(.itemStarted(AgentItem(nativeID: "sub-early", kind: .toolCall, status: .completed, toolCall: details))))
                }
                for step in 1...4 {
                    let item = AgentItem(
                        nativeID: "reply-\(turn.turnID.rawValue)-\(step)",
                        kind: .assistantMessage,
                        status: .completed,
                        text: "## \(promptText) step \(step)\n\n" + paragraph
                    )
                    continuation.yield(SessionEvent(.itemStarted(item)))
                }
                continuation.yield(SessionEvent(.turnCompleted(.completed)))
            })
        }
        let host = try await fixture.start(others: [driver])
        defer { Task { await host.shutdown() } }

        let client = try await fixture.client()
        defer { client.close() }
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let inst = try #require(providers.providers.first { $0.driver == "stubbudget" }).id
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = inst }
            $0.runtimeMode = .fullAccess
        })

        for idx in 1...16 {
            let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = created.threadID
                $0.delivery = .queue
                $0.message.text = "Turn \(idx)"
                $0.message.clientMessageID = "c-budget-\(idx)"
            })
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                let done = await host.context.processor.read { state in
                    TurnID(validating: sent.turnID).map { state.turns[$0]?.status == .completed } ?? false
                }
                if done { break }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let sub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 200
        })
        var iterator = sub.items.makeAsyncIterator()
        let firstItem = try #require(await iterator.next())
        client.cancel(stream: sub.sid)

        let wireFrame = VPFrame.with {
            $0.streamItem = .with {
                $0.sid = sub.sid
                $0.seq = firstItem.seq
                $0.payload = firstItem.payload
            }
        }
        let encodedWireSize = try FrameCodec.encode(wireFrame).count
        #expect(encodedWireSize <= 100_000, "initial snapshot wire size \(encodedWireSize) exceeded 100 KB")

        let snapshot = try VPThreadUpdate(serializedBytes: firstItem.payload).snapshot
        #expect(snapshot.hasMoreBefore_p)
        #expect(!snapshot.items.isEmpty && snapshot.items.count < 80)
        #expect(snapshot.earlierSubagents.contains { $0.toolCall.subagent.name == "early-helper" })

        var collected = snapshot.items
        var cursorOrdinal = try #require(collected.first?.ordinal)
        var hasMore = snapshot.hasMoreBefore_p
        while hasMore {
            let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
                $0.threadID = created.threadID
                $0.beforeOrdinal = cursorOrdinal
                $0.limit = 100
            })
            #expect(!page.items.isEmpty)
            let turnIDs = Set(page.items.map(\.turnID).filter { !$0.isEmpty })
            #expect(Set(page.turns.map(\.id)) == turnIDs)
            #expect(page.turns.allSatisfy { $0.status == .completed && $0.selection.instanceID == inst })
            collected.insert(contentsOf: page.items, at: 0)
            cursorOrdinal = page.items.first!.ordinal
            hasMore = page.hasMoreBefore_p
        }
        #expect(collected.count == 81)
        #expect(zip(collected, collected.dropFirst()).allSatisfy { $0.ordinal < $1.ordinal })
    }

    @Test func gatewayCancelsOutstandingReadOnlyCalls() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }

        let wide = "\(fixture.directory)/wide"
        try FileManager.default.createDirectory(atPath: wide, withIntermediateDirectories: true)
        for index in 0..<10_001 {
            try FileManager.default.createDirectory(atPath: "\(wide)/d\(String(format: "%05d", index))", withIntermediateDirectories: false)
        }
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = wide })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = replay.id }
            $0.runtimeMode = .fullAccess
        })

        let raw = try UnixSocketConnector.connect(path: fixture.socket)
        defer { raw.close() }
        let frames = OSAllocatedUnfairLock(initialState: [VPFrame]())
        let collector = Task.detached {
            do {
                for try await frame in raw.inbound {
                    frames.withLock { $0.append(frame) }
                }
            } catch {}
        }
        defer { collector.cancel() }
        raw.send(.with {
            $0.hello = .with {
                $0.version = VPProtocol.current
                $0.schemaFingerprint = VPProtocol.schemaFingerprint
                $0.kind = .cli
                $0.appVersion = "test"
            }
        })
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let sawHello = frames.withLock { frames in
                frames.contains { frame in
                    if case .hello(_)? = frame.kind { return true }
                    return false
                }
            }
            if sawHello { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(frames.withLock { frames in frames.contains { if case .hello(_)? = $0.kind { return true }; return false } })
        frames.withLock { $0.removeAll() }

        let payload = try VPFileFindRequest.with {
            $0.threadID = created.threadID
            $0.query = ""
            $0.limit = 1
        }.serializedData()
        raw.send(.with {
            $0.request = .with {
                $0.id = 77
                $0.op = VPOperation.fileFind.rawValue
                $0.payload = payload
            }
        })
        // Frames are handled sequentially per connection, so the cancel is
        // guaranteed to be processed right after the request registered its
        // slot — long before a 10k-entry scan can finish. Sleeping here would
        // only open a flake window in which a fast scan completes first.
        raw.send(.with {
            $0.cancel = .with {
                $0.id = 77
                $0.isStream = false
            }
        })
        try await Task.sleep(for: .milliseconds(1500))

        let sawResponse = frames.withLock { frames in
            frames.contains { frame in
                if case let .response(response)? = frame.kind { return response.id == 77 }
                return false
            }
        }
        #expect(!sawResponse)
    }
}
