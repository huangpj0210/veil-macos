import Foundation
import Testing
import os
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilSurfaces
import VeilSystem
@testable import VeilHostServices
@testable import VeilProviders

private final class InMemoryMCPSecrets: MCPSecretStore, Sendable {
    let entries = OSAllocatedUnfairLock(initialState: [String: [String: String]]())
    func read(_ id: String) throws -> [String: String] {
        guard let entry = entries.withLock({ $0[id] }) else { throw DomainError(VPErrorCode.secretUnavailable) }
        return entry
    }
    func add(_ values: [String: String], id: String) throws { entries.withLock { $0[id] = values } }
    func remove(_ id: String) { entries.withLock { $0[id] = nil } }
}

private final class NullObserver: ProcessObserver, Sendable {
    func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
    func exited(_ stamp: ProcessStamp) {}
}

struct MCPCompatTests {
    @Test func catalogProjectionValidationAndUniversalCompatibility() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let configuration = fixture.configuration(others: DriverRegistry.builtInDrivers())
        let host = try await VeilHost.start(configuration)
        let client = try await fixture.client()
        defer { client.close() }

        let initial: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
        #expect(initial.mcpCatalog.map(\.compatID) == ["context7", "figma"])

        // Direct AgentLibrary checks with isolated secrets (never touching Keychain).
        let root = URL(fileURLWithPath: fixture.directory).appendingPathComponent("lib")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try EngineStore(path: root.appendingPathComponent("lib.sqlite").path)
        let secrets = InMemoryMCPSecrets()
        let library = try AgentLibrary(
            store: store,
            environment: AgentEnvironment(data: root, base: { ["PATH": "/usr/bin:/bin"] }),
            drivers: DriverRegistry(DriverRegistry.builtInDrivers()),
            secrets: secrets
        )

        let kiro = InstanceRecord(id: .make(), driver: "kiro", authMode: .vendorCLI, state: .ready, capabilities: .init(), models: [], version: "3.10.0")
        let codex = InstanceRecord(id: .make(), driver: "codex", authMode: .vendorCLI, state: .ready, capabilities: .init(), models: [], version: "0.175.0")

        // 1. Keyless Context7 succeeds.
        let keylessReq = VPLibraryRequest.with {
            $0.server = .with { $0.name = "context7"; $0.enabled = true; $0.compatID = "context7" }
        }
        let afterKeyless = try await library.change(.mcpPut, request: keylessReq, records: [kiro, codex], command: UUID().uuidString)
        #expect(afterKeyless.servers.count == 1)
        #expect(try await library.compatServers(for: kiro).map(\.compatID) == ["context7"])
        #expect(try await library.compatServers(for: codex).map(\.compatID) == ["context7"])
        // Raw launch() stays empty for compat servers (SessionManager issues compat tokens separately).
        #expect(try await library.launch(kiro).servers.isEmpty)

        // 2. Context7 with optional secret + Figma API mode with secret.
        let secretVal = "figd_secret_do_not_leak"
        let figmaReq = VPLibraryRequest.with {
            $0.revision = afterKeyless.revision
            $0.server = .with {
                $0.name = "figma"
                $0.enabled = true
                $0.compatID = "figma"
                $0.compatOptions = ["mode": "api"]
                $0.secretKeys = ["FIGMA_API_KEY"]
            }
            $0.secrets = ["FIGMA_API_KEY": secretVal]
        }
        let afterFigma = try await library.change(.mcpPut, request: figmaReq, records: [kiro, codex], command: UUID().uuidString)
        let state = try #require(try store.setting(AgentLibrary.key, as: AgentLibrary.State.self))
        #expect(state.catalog.range(of: Data(secretVal.utf8)) == nil)
        #expect(try afterFigma.serializedData().range(of: Data(secretVal.utf8)) == nil)
        #expect(try await library.compatServers(for: kiro).count == 2)
        #expect(try await library.compatServers(for: codex).count == 2)

        // 3. Figma Desktop loopback mode succeeds.
        let desktopReq = VPLibraryRequest.with {
            $0.revision = afterFigma.revision
            $0.server = .with {
                $0.name = "figma_desktop"
                $0.enabled = true
                $0.compatID = "figma"
                $0.compatOptions = ["mode": "desktop", "endpoint": "http://127.0.0.1:3845/mcp"]
            }
        }
        let afterDesktop = try await library.change(.mcpPut, request: desktopReq, records: [kiro, codex], command: UUID().uuidString)
        #expect(afterDesktop.servers.count == 3)

        // 4. Reject invalid inputs.
        let badRequests: [VPLibraryRequest] = [
            // Missing required FIGMA_API_KEY in api mode
            .with {
                $0.revision = afterDesktop.revision
                $0.server = .with { $0.name = "bad_figma_nokey"; $0.enabled = true; $0.compatID = "figma"; $0.compatOptions = ["mode": "api"] }
            },
            // Non-loopback URL in desktop mode
            .with {
                $0.revision = afterDesktop.revision
                $0.server = .with { $0.name = "bad_figma_url"; $0.enabled = true; $0.compatID = "figma"; $0.compatOptions = ["mode": "desktop", "endpoint": "https://evil.example/mcp"] }
            },
            // Unknown compat_id
            .with {
                $0.revision = afterDesktop.revision
                $0.server = .with { $0.name = "bad_unknown"; $0.enabled = true; $0.compatID = "unknown_svc" }
            },
            // Mixing command and compat_id
            .with {
                $0.revision = afterDesktop.revision
                $0.server = .with { $0.name = "bad_mix"; $0.enabled = true; $0.command = "/bin/echo"; $0.compatID = "context7" }
            },
        ]
        for bad in badRequests {
            do {
                _ = try await library.change(.mcpPut, request: bad, records: [kiro, codex], command: UUID().uuidString)
                Issue.record("Expected invalidServer for \(bad.server.name)")
            } catch let error as DomainError {
                #expect(error.code == VPErrorCode.invalidServer)
            }
        }

        await host.shutdown()
    }

    @Test func context7SSEProxyWorksOverLoopbackHTTPAndStdioBridge() async throws {
        struct UpstreamLog {
            var seenAPIKeys: [String?] = []
            var sawDelete = false
        }
        let log = OSAllocatedUnfairLock(initialState: UpstreamLog())

        let mock = try LoopbackHTTPServer { req in
            if req.method == "DELETE" {
                log.withLock { $0.sawDelete = true }
                return .init(status: 204)
            }
            log.withLock { $0.seenAPIKeys.append(req.headers["context7-api-key"]) }
            guard let json = try? JSONValue.parse(req.body) else { return .init(status: 400) }
            let method = json["method"]?.string ?? ""
            if method == "notifications/initialized" {
                return .init(status: 202)
            }
            let result: JSONValue
            switch method {
            case "initialize":
                result = ["protocolVersion": "2025-06-18", "capabilities": ["tools": ["listChanged": false]]]
            case "tools/list":
                result = ["tools": [["name": "resolve-library-id"], ["name": "query-docs"]]]
            case "tools/call":
                let name = json["params"]?["name"]?.string ?? ""
                result = ["content": [["type": "text", "text": .string("called:\(name)")]], "isError": false]
            default:
                return .init(status: 404)
            }
            let reply: JSONValue = ["jsonrpc": "2.0", "id": json["id"] ?? .null, "result": result]
            let bodyData = (try? reply.serialized()) ?? Data()
            let sse = "event: message\ndata: " + String(decoding: bodyData, as: UTF8.self) + "\n\n"
            return .init(
                status: 200,
                headers: ["Content-Type": "text/event-stream", "Mcp-Session-Id": "ctx-sess-1"],
                body: Data(sse.utf8)
            )
        }
        defer { mock.stop() }

        let server = try HostMCPServer(
            browser: nil,
            bridgeExecutable: "/usr/bin/true",
            upstreamOverrides: .init(context7URL: "http://127.0.0.1:\(mock.port)/mcp")
        )
        defer { server.stop() }

        let spec = CompatServerSpec(
            id: "srv-c7",
            name: "context7",
            compatID: "context7",
            options: [:],
            secrets: ["CONTEXT7_API_KEY": "ctx7-test-key"]
        )

        // 1. Discovery-only endpoint discovers tools and blocks tools/call.
        let discovery = try server.issueCompat(spec, thread: nil)
        let tools = try await MCPConnectionTest.tools(discovery.httpServer(name: "context7"), environment: [:], observer: NullObserver())
        #expect(tools == ["query-docs", "resolve-library-id"])

        let blockedReply = try await postRPC(url: discovery.url, token: discovery.token, body: [
            "jsonrpc": "2.0", "id": 99, "method": "tools/call", "params": ["name": "resolve-library-id"],
        ])
        #expect(blockedReply["error"]?["code"]?.int == -32601)
        server.revoke(discovery.token)

        // 2. Thread-scoped endpoint works via HTTP AND via stdio bridge.
        let endpoint = try server.issueCompat(spec, thread: ThreadID.make())
        let callReply = try await postRPC(url: endpoint.url, token: endpoint.token, body: [
            "jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["name": "resolve-library-id"],
        ])
        #expect(callReply["result"]?["content"]?[0]?["text"]?.string == "called:resolve-library-id")

        let stdioLines = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"tools/list"}
        {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"query-docs"}}

        """
        let input = Pipe(), output = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data(stdioLines.utf8))
        try input.fileHandleForWriting.close()
        try await MCPStdioBridge.forward(
            address: endpoint.url,
            token: endpoint.token,
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting
        )
        try output.fileHandleForWriting.close()
        let stdioData = output.fileHandleForReading.readDataToEndOfFile()
        let stdioReplies = try stdioData.split(separator: 10).map { try JSONValue.parse(Data($0)) }
        #expect(stdioReplies.compactMap { $0["id"]?.int } == [1, 2, 3])
        #expect(stdioReplies.last?["result"]?["content"]?.array?.first?["text"]?.string == "called:query-docs")

        server.revoke(endpoint.token)
        try await Task.sleep(for: .milliseconds(150))

        let recorded = log.withLock { $0 }
        #expect(recorded.seenAPIKeys.contains("ctx7-test-key"))
        #expect(recorded.sawDelete)
    }

    @Test func nativeFigmaEngineVerifiesTokenDistillsDesignRendersScreenshotAndGuardsWorkspace() async throws {
        let validToken = "figd_valid_token"
        let pngFixture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let svgFixture = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".utf8)
        let portBox = OSAllocatedUnfairLock<UInt16>(initialState: 0)

        let mock = try LoopbackHTTPServer { req in
            if req.path == "/assets/node.png" {
                return .init(status: 200, headers: ["Content-Type": "image/png"], body: pngFixture)
            }
            if req.path == "/assets/icon.svg" {
                return .init(status: 200, headers: ["Content-Type": "image/svg+xml"], body: svgFixture)
            }
            guard req.headers["x-figma-token"] == validToken else {
                return .init(status: 403, headers: ["Content-Type": "application/json"], body: Data(#"{"err":"forbidden"}"#.utf8))
            }
            if req.path == "/v1/me" {
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(#"{"id":"u1","handle":"designer"}"#.utf8))
            }
            if req.path.hasPrefix("/v1/files/FileKey123/nodes") {
                let doc: JSON = [
                    "name": "SampleApp",
                    "lastModified": "2026-12-11T00:00:00Z",
                    "nodes": [
                        "12:34": [
                            "document": [
                                "id": "12:34",
                                "name": "PrimaryButton",
                                "type": "FRAME",
                                "layoutMode": "HORIZONTAL",
                                "itemSpacing": 8,
                                "fills": [["type": "SOLID", "color": ["r": 1.0, "g": 0.0, "b": 0.0, "a": 1.0]]],
                                "children": [
                                    ["id": "12:35", "name": "HiddenLayer", "type": "TEXT", "visible": false, "characters": "secret"],
                                    ["id": "12:36", "name": "Label", "type": "TEXT", "characters": "Continue", "style": ["fontSize": 14, "fontWeight": 600]],
                                ],
                            ]
                        ]
                    ],
                ]
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: doc.data())
            }
            if req.path.hasPrefix("/v1/images/FileKey123") {
                let port = portBox.withLock { $0 }
                let assetPath = req.path.contains("format=svg") ? "icon.svg" : "node.png"
                let payload: JSON = ["images": ["12:34": JSON("http://127.0.0.1:\(port)/assets/\(assetPath)")]]
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: payload.data())
            }
            return .init(status: 404)
        }
        portBox.withLock { $0 = mock.port }
        defer { mock.stop() }

        let server = try HostMCPServer(
            browser: nil,
            upstreamOverrides: .init(figmaAPIBaseURL: "http://127.0.0.1:\(mock.port)")
        )
        defer { server.stop() }

        // 1. Invalid token fails initialize/mcp.test.
        let badSpec = CompatServerSpec(id: "s-bad", name: "figma", compatID: "figma", options: ["mode": "api"], secrets: ["FIGMA_API_KEY": "bad"])
        let badEndpoint = try server.issueCompat(badSpec, thread: nil)
        await #expect(throws: Error.self) {
            _ = try await MCPConnectionTest.tools(badEndpoint.httpServer(name: "figma"), environment: [:], observer: NullObserver())
        }
        server.revoke(badEndpoint.token)

        // 2. Valid token discovers 3 Figma tools & discovery blocks tools/call.
        let goodSpec = CompatServerSpec(id: "s-good", name: "figma", compatID: "figma", options: ["mode": "api"], secrets: ["FIGMA_API_KEY": validToken])
        let discovery = try server.issueCompat(goodSpec, thread: nil)
        let tools = try await MCPConnectionTest.tools(discovery.httpServer(name: "figma"), environment: [:], observer: NullObserver())
        #expect(tools == ["download_figma_images", "get_figma_data", "get_figma_screenshot"])
        let blocked = try await postRPC(url: discovery.url, token: discovery.token, body: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "get_figma_data"],
        ])
        #expect(blocked["error"]?["code"]?.int == -32601)
        server.revoke(discovery.token)

        // 3. Thread-scoped Figma operations inside workspace.
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("figma-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let endpoint = try server.issueCompat(goodSpec, thread: ThreadID.make(), workspacePath: workspace.path)
        defer { server.revoke(endpoint.token) }

        let dataReply = try await postRPC(url: endpoint.url, token: endpoint.token, body: [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": [
                "name": "get_figma_data",
                "arguments": ["url": "https://www.figma.com/design/FileKey123/SampleApp?node-id=12-34"],
            ],
        ])
        let dataText = try #require(dataReply["result"]?["content"]?[0]?["text"]?.string)
        #expect(dataText.contains("\"fileKey\":\"FileKey123\""))
        #expect(dataText.contains("\"nodeId\":\"12:34\""))
        #expect(dataText.contains("#FF0000"))
        #expect(!dataText.contains("HiddenLayer"))

        let shotReply = try await postRPC(url: endpoint.url, token: endpoint.token, body: [
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": [
                "name": "get_figma_screenshot",
                "arguments": ["url": "https://www.figma.com/design/FileKey123/SampleApp?node-id=12-34"],
            ],
        ])
        #expect(shotReply["result"]?["content"]?[1]?["type"]?.string == "image")
        #expect(shotReply["result"]?["content"]?[1]?["mimeType"]?.string == "image/png")
        #expect(shotReply["result"]?["content"]?[1]?["data"]?.string == pngFixture.base64EncodedString())

        let downloadReply = try await postRPC(url: endpoint.url, token: endpoint.token, body: [
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": [
                "name": "download_figma_images",
                "arguments": [
                    "fileKey": "FileKey123",
                    "format": "svg",
                    "localPath": "assets",
                    "nodes": [["nodeId": "12:34", "fileName": "icon.svg"]],
                ],
            ],
        ])
        #expect(downloadReply["result"]?["isError"]?.bool == false)
        let savedData = try Data(contentsOf: workspace.appendingPathComponent("assets/icon.svg"))
        #expect(savedData == svgFixture)

        let traversalReply = try await postRPC(url: endpoint.url, token: endpoint.token, body: [
            "jsonrpc": "2.0", "id": 6, "method": "tools/call",
            "params": [
                "name": "download_figma_images",
                "arguments": [
                    "fileKey": "FileKey123",
                    "localPath": "../escape",
                    "nodes": [["nodeId": "12:34", "fileName": "evil.svg"]],
                ],
            ],
        ])
        #expect(traversalReply["result"]?["isError"]?.bool == true)
    }

    @Test func providerMappingsBridgeToAllAgentsWithoutLeakingSecrets() {
        let token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let endpoint = McpEndpoint(url: "http://127.0.0.1:43210/mcp", token: token, bridgeExecutable: "/Applications/Veil.app/Contents/MacOS/veild")
        let server = endpoint.httpServer(name: "context7")

        // ACP HTTP=true -> HTTP entry
        let acpHTTP = server.acp(http: true)
        #expect(acpHTTP?["type"]?.string == "http")
        #expect(acpHTTP?["url"]?.string == "http://127.0.0.1:43210/mcp")

        // ACP HTTP=false (e.g. Kiro) -> automatic veild --mcp-bridge stdio fallback
        let acpStdio = server.acp(http: false)
        #expect(acpStdio?["command"]?.string == "/Applications/Veil.app/Contents/MacOS/veild")
        #expect(acpStdio?["args"]?.array?.compactMap(\.string) == ["--mcp-bridge"])

        // Codex snakeCase config includes startup/tool timeouts
        let codexConfig = server.config(format: .snakeCase)
        #expect(codexConfig["startup_timeout_sec"]?.int == 10)
        #expect(codexConfig["tool_timeout_sec"]?.int == 180)

        // Pi config sets direct exposure & 180s timeout
        let piConfig = PiMapping.mcpServerConfig(server)
        #expect(piConfig["exposure"]?.string == "direct")
        #expect(piConfig["timeout"]?.int == 180)

        // OpenCode config disables OAuth on loopback compat gateway
        let opencodePayload = OpenCodeMapping.mcpServerPayload(server)
        #expect(opencodePayload["config"]?["oauth"]?.bool == false)

        // Real stdioServer fallback (for isolation?.http == false in SessionManager)
        let directStdio = endpoint.stdioServer(name: "figma")
        #expect(directStdio?.transport == .stdio(
            command: "/Applications/Veil.app/Contents/MacOS/veild",
            arguments: ["--mcp-bridge"],
            environment: ["VEIL_MCP_URL": "http://127.0.0.1:43210/mcp", "VEIL_MCP_TOKEN": token]
        ))
    }

    private func postRPC(url: String, token: String, body: JSON) async throws -> JSON {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = body.data()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let (data, _) = try await URLSession(configuration: config).data(for: req)
        return try JSON.parse(data)
    }
}
