import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilTransport
@testable import VeilHostServices

struct InboundMCPTests {
    private func rpcPost(url: String, token: String?, body: JSON) async throws -> (status: Int, json: JSON?) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body.data()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let (data, response) = try await URLSession(configuration: config).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let parsed = try? JSON.parse(data)
        return (status, parsed)
    }

    @Test func disabledByDefaultAndLocalOnlyManagementAndReadOnlyGating() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration()
        config.inboundMCPSecretVault = InMemorySecretVault()
        let host = try await VeilHost.start(config)
        try await host.probeProviders()
        let localClient = try await fixture.client()

        // Default state: disabled, no token, discovery file has URL without token
        let initial: VPInboundMcpStatus = try await localClient.call(.mcpInboundGet, VPInboundMcpRequest.with { $0.includeToken = true })
        #expect(initial.accessLevel == .disabled)
        #expect(initial.available && !initial.endpointURL.isEmpty)
        #expect(!initial.hasToken_p && initial.token.isEmpty)
        #expect(initial.tools.isEmpty)

        let discoveryURL = InboundMCPService.discoveryFileURL(dataDirectory: fixture.directory)
        let discoveryData = try Data(contentsOf: discoveryURL)
        let discoveryJSON = try JSON.parse(discoveryData)
        #expect(discoveryJSON["url"]?.string == initial.endpointURL)

        let disabledProbe = try await rpcPost(
            url: initial.endpointURL,
            token: "0000",
            body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        )
        #expect(disabledProbe.status == 403)

        // Remote device with .full scope cannot inspect or mutate inbound MCP config
        let (a, b) = InMemoryTransport.pair()
        host.serve(a, origin: .device(DeviceID.make()), scope: .full)
        let remoteClient = VPClient(transport: b)
        _ = try await remoteClient.handshake(kind: .macApp, appVersion: "test")
        for op: VPOperation in [.mcpInboundGet, .mcpInboundPut, .mcpInboundRotate] {
            await #expect(throws: VPRemoteError(code: VPErrorCode.notAuthorized, args: ["op": op.rawValue])) {
                let _: VPInboundMcpStatus = try await remoteClient.call(op, VPInboundMcpRequest())
            }
        }
        remoteClient.close()

        // Enable Read-only locally -> mints token
        let readOnly: VPInboundMcpStatus = try await localClient.call(.mcpInboundPut, VPInboundMcpRequest.with {
            $0.accessLevel = .readOnly
        })
        #expect(readOnly.accessLevel == .readOnly)
        #expect(readOnly.hasToken_p && readOnly.token.count == 64)
        #expect(readOnly.tools == InboundMCPToolCatalog.readOnlyTools.map(\.name))

        // Discovery file still contains NO token, and environmentList wire payload stays free of inbound URL / token / Bearer
        let discoveryAfter = try Data(contentsOf: discoveryURL)
        #expect(discoveryAfter.range(of: Data(readOnly.token.utf8)) == nil)
        let library: VPAgentLibrary = try await localClient.call(.environmentList, VPLibraryRequest())
        let wire = try library.serializedData()
        #expect(wire.range(of: Data(readOnly.endpointURL.utf8)) == nil)
        #expect(wire.range(of: Data(readOnly.token.utf8)) == nil)
        #expect(wire.range(of: Data("/inbound/mcp".utf8)) == nil)
        #expect(wire.range(of: Data("Bearer".utf8)) == nil)

        // Wrong token is rejected with 401
        let badAuth = try await rpcPost(
            url: readOnly.endpointURL,
            token: String(repeating: "0", count: 64),
            body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        )
        #expect(badAuth.status == 401)

        // Read-only tools/list & call work; supervised tool call is rejected with -32601
        let listRes = try await rpcPost(
            url: readOnly.endpointURL,
            token: readOnly.token,
            body: ["jsonrpc": "2.0", "id": 2, "method": "tools/list"]
        )
        #expect(listRes.status == 200)
        let listedNames = listRes.json?["result"]?["tools"]?.array?.compactMap { $0["name"]?.string } ?? []
        #expect(listedNames == InboundMCPToolCatalog.readOnlyTools.map(\.name))

        let statusCall = try await rpcPost(
            url: readOnly.endpointURL,
            token: readOnly.token,
            body: ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "veil_control_status", "arguments": [:]]]
        )
        #expect(statusCall.status == 200)
        #expect(statusCall.json?["result"]?["isError"]?.bool == false)

        let blockedWrite = try await rpcPost(
            url: readOnly.endpointURL,
            token: readOnly.token,
            body: ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "veil_control_create_thread", "arguments": [:]]]
        )
        #expect(blockedWrite.status == 200)
        #expect(blockedWrite.json?["error"]?["code"]?.int == -32601)

        localClient.close()
        await host.shutdown()
        #expect(!FileManager.default.fileExists(atPath: discoveryURL.path))
    }

    @Test func supervisedModeControlsThreadsApprovalsRotationAndStdioBridge() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let script = ReplayScript(turns: [[
            .command(id: "c1", command: "echo ok", approval: true, exitCode: 0, output: "ok"),
            .message(id: "m1", text: "Approved and finished"),
        ]])
        var config = fixture.configuration(script: script)
        config.inboundMCPSecretVault = InMemorySecretVault()
        let host = try await VeilHost.start(config)
        try await host.probeProviders()
        let localClient = try await fixture.client()
        let repo = try await fixture.repository()
        let addedProject: VPProjectAddResponse = try await localClient.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })

        let supervised: VPInboundMcpStatus = try await localClient.call(.mcpInboundPut, VPInboundMcpRequest.with {
            $0.accessLevel = .supervised
        })
        let token = supervised.token
        #expect(token.count == 64)

        // Rejects full_access runtime mode
        let rejectedMode = try await rpcPost(
            url: supervised.endpointURL,
            token: token,
            body: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": [
                    "name": "veil_control_create_thread",
                    "arguments": ["project_id": JSON(addedProject.projectID), "runtime_mode": "full_access"],
                ],
            ]
        )
        #expect(rejectedMode.json?["result"]?["isError"]?.bool == true)

        // Create supervised thread with initial message triggering approval
        let createdResp = try await rpcPost(
            url: supervised.endpointURL,
            token: token,
            body: [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "veil_control_create_thread",
                    "arguments": [
                        "project_id": JSON(addedProject.projectID),
                        "title": "Inbound Test",
                        "runtime_mode": "supervised",
                        "message": "Run command",
                    ],
                ],
            ]
        )
        #expect(createdResp.json?["result"]?["isError"]?.bool == false)
        let createdText = createdResp.json?["result"]?["content"]?.array?.first?["text"]?.string ?? "{}"
        let createdPayload = try JSON.parse(Data(createdText.utf8))
        let threadID = try #require(createdPayload["thread_id"]?.string)

        // Wait for pending approval to appear via veil_control_pending_actions
        var requestID: String?
        for _ in 0..<50 {
            let pendingResp = try await rpcPost(
                url: supervised.endpointURL,
                token: token,
                body: [
                    "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                    "params": ["name": "veil_control_pending_actions", "arguments": [:]],
                ]
            )
            let pendingText = pendingResp.json?["result"]?["content"]?.array?.first?["text"]?.string ?? "{}"
            let pendingPayload = try JSON.parse(Data(pendingText.utf8))
            if let first = pendingPayload["pending_actions"]?.array?.first?["request_id"]?.string {
                requestID = first
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        let openReqID = try #require(requestID)

        // Approve via veil_control_respond_approval
        let approveResp = try await rpcPost(
            url: supervised.endpointURL,
            token: token,
            body: [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "veil_control_respond_approval",
                    "arguments": ["request_id": JSON(openReqID), "decision": "accept"],
                ],
            ]
        )
        #expect(approveResp.json?["result"]?["isError"]?.bool == false)

        // Verify thread history via veil_control_get_thread
        let threadResp = try await rpcPost(
            url: supervised.endpointURL,
            token: token,
            body: [
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": ["name": "veil_control_get_thread", "arguments": ["thread_id": JSON(threadID)]],
            ]
        )
        #expect(threadResp.json?["result"]?["isError"]?.bool == false)

        // Rotate token -> old token immediately 401, new token works
        let rotated: VPInboundMcpStatus = try await localClient.call(.mcpInboundRotate, VPInboundMcpRequest())
        #expect(rotated.token != token && rotated.token.count == 64)
        let oldTokenCheck = try await rpcPost(
            url: supervised.endpointURL,
            token: token,
            body: ["jsonrpc": "2.0", "id": 6, "method": "ping"]
        )
        #expect(oldTokenCheck.status == 401)

        // Verify MCPStdioBridge.forward works with /inbound/mcp and rotated token
        let input = Pipe(), output = Pipe()
        let bridgeReq = """
        {"jsonrpc":"2.0","method":"initialize","id":1,"params":{"protocolVersion":"2025-06-18"}}
        {"jsonrpc":"2.0","method":"tools/list","id":2}

        """
        try input.fileHandleForWriting.write(contentsOf: Data(bridgeReq.utf8))
        try input.fileHandleForWriting.close()
        try await MCPStdioBridge.forward(
            address: rotated.endpointURL,
            token: rotated.token,
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting
        )
        try output.fileHandleForWriting.close()
        let lines = output.fileHandleForReading.readDataToEndOfFile().split(separator: 10)
        #expect(lines.count == 2)
        let initReply = try JSONValue.parse(Data(lines[0]))
        #expect(initReply["result"]?["serverInfo"]?["name"]?.string == "veil-control")

        localClient.close()
        await host.shutdown()
    }
}
