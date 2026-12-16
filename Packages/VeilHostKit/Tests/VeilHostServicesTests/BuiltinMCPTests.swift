import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
@testable import VeilHostServices

struct BuiltinMCPTests {
    @Test func libraryProjectsTheLiveCatalogForEveryAdapterWithoutStoringIt() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var configuration = fixture.configuration(others: DriverRegistry.builtInDrivers())
        // Only tools/list is allowed. An executable marker makes the test independent
        // of CEF, and no browser process should ever be launched.
        let bundle = URL(fileURLWithPath: fixture.directory).appendingPathComponent("test.app")
        let executable = bundle.appendingPathComponent("Contents/MacOS/veil-browser")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: executable.path, withDestinationPath: "/usr/bin/false")
        configuration.browserApp = bundle.path
        let host = try await VeilHost.start(configuration)
        let client = try await fixture.client()
        let list: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
        let builtin = list.builtinMcp
        #expect(list.servers.isEmpty && list.hasBuiltinMcp)
        #expect(builtin.name == "veil" && builtin.available)
        #expect(builtin.tools == HostToolCatalog.tools.map(\.name) + BrowserCatalog.tools.map(\.name))
        let instances = await host.context.processor.read { $0.instances }
        #expect(builtin.instanceIds == instances.keys.map(\.rawValue).sorted())
        #expect(builtin.instanceIds.count == 11)
        var runtimeOnly = list
        runtimeOnly.mcpCatalog = []
        let wire = try runtimeOnly.serializedData()
        #expect(wire.range(of: Data("127.0.0.1".utf8)) == nil)
        #expect(try list.serializedData().range(of: Data("Bearer".utf8)) == nil)
        let test: VPMcpTestResult = try await client.call(.mcpTest, VPLibraryRequest.with { $0.id = builtin.name })
        #expect(test.tools == builtin.tools.sorted())
        #expect(await host.context.processor.read { $0.browserPages.isEmpty && $0.threads.isEmpty })
        let changed: VPAgentLibrary = try await client.call(.mcpPut, VPLibraryRequest.with {
            $0.server.name = "example"; $0.server.command = "/usr/bin/false"
        })
        #expect(changed.builtinMcp == builtin && changed.servers.count == 1)
        let state = try #require(try host.context.store.setting(AgentLibrary.key, as: AgentLibrary.State.self))
        #expect(try !VPAgentLibrary(serializedBytes: state.catalog).hasBuiltinMcp)
        for op: VPOp<VPLibraryRequest, VPAgentLibrary> in [.mcpPut, .mcpDelete] {
            do {
                let _: VPAgentLibrary = try await client.call(op, VPLibraryRequest.with {
                    $0.id = builtin.name; $0.revision = changed.revision; $0.server.name = "veil"; $0.server.command = "other"
                })
                Issue.record("modified the built-in service")
            } catch let error as VPRemoteError { #expect(error.error.code == VPErrorCode.invalidServer) }
        }
        client.close()
        await host.shutdown()
    }

    @Test func serviceWithoutKernelIsDiscoverableButOffersNoBrowserTools() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration()
        config.browserApp = fixture.directory + "/missing.app"
        let host = try await VeilHost.start(config)
        let client = try await fixture.client()
        let list: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
        #expect(list.builtinMcp.available && list.builtinMcp.tools == HostToolCatalog.tools.map(\.name))
        let result: VPMcpTestResult = try await client.call(.mcpTest, VPLibraryRequest.with { $0.id = "veil" })
        #expect(result.tools == HostToolCatalog.tools.map(\.name).sorted())
        client.close()
        await host.shutdown()
    }

    @Test func readOnlyPipelineSessionOnlyExposesReportTool() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        let server = try #require(host.context.mcp)
        let thread = ThreadID.make()
        let ordinary = server.issue(for: thread, sessionID: .make())
        #expect(!ordinary.builtinTools.contains("veil_stage_report"))
        let endpoint = server.issue(for: thread, sessionID: .make(), reportOnly: true)
        #expect(endpoint.builtinTools == ["veil_stage_report"])
        let input = Pipe(), output = Pipe()
        let body = """
        {"jsonrpc":"2.0","method":"tools/list","id":1}
        {"jsonrpc":"2.0","method":"tools/call","id":2,"params":{"name":"veil_thread_read"}}
        {"jsonrpc":"2.0","method":"resources/list","id":3}

        """
        try input.fileHandleForWriting.write(contentsOf: Data(body.utf8))
        try input.fileHandleForWriting.close()
        try await MCPStdioBridge.forward(address: endpoint.url, token: endpoint.token, input: input.fileHandleForReading,
                                        output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        let replies = try output.fileHandleForReading.readDataToEndOfFile().split(separator: 10).map { try JSONValue.parse(Data($0)) }
        // tools/call runs concurrently with resources/list. Match their errors by RPC ID.
        #expect(replies.count == 3)
        #expect(replies.first?["id"]?.int == 1)
        #expect(replies.first?["result"]?["tools"]?.array?.compactMap { $0["name"]?.string } == ["veil_stage_report"])
        #expect(replies.first(where: { $0["id"]?.int == 2 })?["error"]?["code"]?.int == -32602)
        #expect(replies.first(where: { $0["id"]?.int == 3 })?["error"]?["code"]?.int == -32601)
        server.revoke(endpoint.token)
        server.revoke(ordinary.token)
        await host.shutdown()
    }

    @Test func stdioBridgePreservesIdsOmitsNotificationsAndHonorsRevocation() async throws {
        let server = try HostMCPServer(browser: nil)
        defer { server.stop() }
        let endpoint = server.issue(for: nil)
        let request = """
        {"jsonrpc":"2.0","method":"initialize","id":"hello","params":{"protocolVersion":"2025-06-18"}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","method":"tools/list","id":2}
        {"jsonrpc":"2.0","method":"tools/call","id":3,"params":{"name":"veil_browser_pages"}}

        """
        func forward(_ url: String) async throws -> [JSONValue] {
            let input = Pipe(), output = Pipe()
            try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
            try input.fileHandleForWriting.close()
            try await MCPStdioBridge.forward(address: url, token: endpoint.token, input: input.fileHandleForReading,
                                            output: output.fileHandleForWriting)
            try output.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            #expect(data.range(of: Data(endpoint.token.utf8)) == nil)
            return try data.split(separator: 10).map { try JSONValue.parse(Data($0)) }
        }
        let messages = try await forward(endpoint.url)
        #expect(messages.compactMap { $0["id"]?.idString } == ["hello", "2", "3"])
        #expect(messages.first?["result"]?["serverInfo"]?["name"]?.string == "veil")
        #expect(messages.last?["error"]?["code"]?.int == -32601)
        await #expect(throws: MCPStdioBridge.Failure.configuration) { try await forward("http://example.org/mcp") }
        server.revoke(endpoint.token)
        let revoked = try await forward(endpoint.url)
        #expect(revoked.isEmpty)
    }

    @Test func serverValidatesExactPathHostAndOrigin() async throws {
        let server = try HostMCPServer(browser: nil)
        defer { server.stop() }
        let endpoint = server.issue(for: nil)
        defer { server.revoke(endpoint.token) }

        func send(path: String, host: String, origin: String? = nil) async throws -> Int {
            let url = URL(string: endpoint.url.replacingOccurrences(of: "/mcp", with: path))!
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            request.setValue(host, forHTTPHeaderField: "Host")
            if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(#"{"jsonrpc":"2.0","method":"ping","id":1}"#.utf8)
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:]
            let (_, response) = try await URLSession(configuration: config).data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }

        let port = URL(string: endpoint.url)!.port!
        #expect(try await send(path: "/mcp", host: "127.0.0.1:\(port)") == 200)
        #expect(try await send(path: "/mcp/extra", host: "127.0.0.1:\(port)") == 404)
        #expect(try await send(path: "/mcp", host: "evil.example:\(port)") == 403)
        #expect(try await send(path: "/mcp", host: "127.0.0.1:\(port)", origin: "https://evil.example") == 403)
        #expect(try await send(path: "/mcp", host: "127.0.0.1:\(port)", origin: "http://127.0.0.1:\(port)") == 200)
    }

    @Test func videoCapabilitiesTailorInitializeGuidanceAndEncodeVideoResources() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration()
        let bundle = URL(fileURLWithPath: fixture.directory).appendingPathComponent("test.app")
        let executable = bundle.appendingPathComponent("Contents/MacOS/veil-browser")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: executable.path, withDestinationPath: "/usr/bin/false")
        config.browserApp = bundle.path

        let host = try await VeilHost.start(config)
        let mcp = try #require(host.context.mcp)
        let thread = ThreadID.make()

        let initReq: JSON = ["jsonrpc": "2.0", "method": "initialize", "id": 1, "params": ["protocolVersion": "2025-06-18"]]
        let fileClient = HostMCPServer.Client(thread: thread, videoInput: true, inlineVideoResource: false)
        let fileInitRaw = await HostMCPServer.respond(initReq, client: fileClient, browser: host.context.browser, hostTools: nil)
        let fileInit = try #require(fileInitRaw)
        #expect(fileInit["result"]?["capabilities"]?["resources"] != nil)
        let fileInstructions = fileInit["result"]?["instructions"]?.string ?? ""
        #expect(fileInstructions.contains("read_file"))

        let inlineClient = HostMCPServer.Client(thread: thread, videoInput: true, inlineVideoResource: true)
        let inlineInitRaw = await HostMCPServer.respond(initReq, client: inlineClient, browser: host.context.browser, hostTools: nil)
        let inlineInit = try #require(inlineInitRaw)
        let inlineInstructions = inlineInit["result"]?["instructions"]?.string ?? ""
        #expect(inlineInstructions.contains("video/mp4"))

        let textClient = HostMCPServer.Client(thread: thread, videoInput: false, inlineVideoResource: false)
        let textInitRaw = await HostMCPServer.respond(initReq, client: textClient, browser: host.context.browser, hostTools: nil)
        let textInit = try #require(textInitRaw)
        let textInstructions = textInit["result"]?["instructions"]?.string ?? ""
        #expect(!textInstructions.contains("Video watching:"))

        let outcome = BrowserToolResult(
            ["ok": true, "path": "/tmp/demo.mp4"],
            resource: BrowserToolResult.EmbeddedResource(uri: "veil://browser/recordings/demo.mp4", mimeType: "video/mp4", data: Data("ftyp".utf8))
        )
        let encoded = HostMCPServer.content(outcome)
        let blocks = encoded["content"]?.array ?? []
        let resourceBlock = blocks.first { $0["type"]?.string == "resource" }
        #expect(resourceBlock != nil)
        #expect(resourceBlock?["resource"]?["uri"]?.string == "veil://browser/recordings/demo.mp4")
        #expect(resourceBlock?["resource"]?["mimeType"]?.string == "video/mp4")
        #expect(resourceBlock?["resource"]?["blob"]?.string == Data("ftyp".utf8).base64EncodedString())

        // Thread-scoped resources/list and resources/read refuse unauthorized URIs.
        let otherThread = ThreadID.make()
        let clip = BrowserVideoClip(
            id: "rec-1", threadID: thread, surfaceID: SurfaceID.make(), pageLabel: "p1",
            path: fixture.directory + "/missing.mp4", width: 640, height: 480, fps: 15, frames: 10, durationMs: 600, bytes: 100
        )
        let listRaw = await HostMCPServer.respond(
            ["jsonrpc": "2.0", "method": "resources/list", "id": 2],
            client: HostMCPServer.Client(thread: otherThread, videoInput: true, inlineVideoResource: true),
            browser: host.context.browser,
            hostTools: nil
        )
        let listResp = try #require(listRaw)
        #expect(listResp["result"]?["resources"]?.array?.isEmpty == true)

        let readOtherRaw = await HostMCPServer.respond(
            ["jsonrpc": "2.0", "method": "resources/read", "id": 3, "params": ["uri": JSON(clip.uri)]],
            client: HostMCPServer.Client(thread: otherThread, videoInput: true, inlineVideoResource: true),
            browser: host.context.browser,
            hostTools: nil
        )
        let readOther = try #require(readOtherRaw)
        #expect(readOther["error"]?["code"]?.int == -32602)

        _ = mcp
        await host.shutdown()
    }

    @Test func builtinGroupPoliciesPersistValidateCleanUpAndEnforceDisabledTools() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        var config = fixture.configuration(others: DriverRegistry.builtInDrivers())
        let bundle = URL(fileURLWithPath: fixture.directory).appendingPathComponent("test.app")
        let executable = bundle.appendingPathComponent("Contents/MacOS/veil-browser")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: executable.path, withDestinationPath: "/usr/bin/false")
        config.browserApp = bundle.path

        let host = try await VeilHost.start(config)
        let client = try await fixture.client()
        let instances = await host.context.processor.read { Array($0.instances.values) }
        let firstInstance = try #require(instances.first(where: { $0.driver == "codex" }))
        let repo = fixture.directory + "/demo-repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let addedProject: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repo
            $0.name = "Demo"
        })
        let projectID = ProjectID(addedProject.projectID)

        let initial: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
        #expect(initial.builtinPolicies.isEmpty)

        // Reject invalid group_id, unknown instance, and unknown project.
        for badPolicy in [
            VPBuiltinMcpPolicy.with { $0.groupID = "bogus"; $0.enabled = true },
            VPBuiltinMcpPolicy.with { $0.groupID = "browser"; $0.enabled = true; $0.excludedInstances = ["missing-instance"] },
            VPBuiltinMcpPolicy.with { $0.groupID = "browser"; $0.enabled = true; $0.projectOverrides = ["missing-project": true] },
        ] {
            do {
                let _: VPAgentLibrary = try await client.call(.mcpBuiltinPut, VPLibraryRequest.with {
                    $0.revision = initial.revision
                    $0.builtinPolicy = badPolicy
                })
                Issue.record("expected invalidServer for \(badPolicy.groupID)")
            } catch let error as VPRemoteError {
                #expect(error.error.code == VPErrorCode.invalidServer)
            }
        }

        // Disable schedules globally with a project override, and exclude browser on firstInstance.
        let afterSchedules: VPAgentLibrary = try await client.call(.mcpBuiltinPut, VPLibraryRequest.with {
            $0.revision = initial.revision
            $0.builtinPolicy = .with {
                $0.groupID = VPBuiltinMcpGroup.schedules.rawValue
                $0.enabled = false
                $0.projectOverrides = [projectID.rawValue: true]
            }
        })
        let afterBrowser: VPAgentLibrary = try await client.call(.mcpBuiltinPut, VPLibraryRequest.with {
            $0.revision = afterSchedules.revision
            $0.builtinPolicy = .with {
                $0.groupID = VPBuiltinMcpGroup.browser.rawValue
                $0.enabled = true
                $0.excludedInstances = [firstInstance.id.rawValue]
            }
        })
        #expect(afterBrowser.builtinPolicies.count == 2)

        let disabledDefault = await host.context.library.disabledBuiltinGroups(for: firstInstance, projectID: nil)
        #expect(disabledDefault == Set([VPBuiltinMcpGroup.browser, .schedules]))
        let disabledInProject = await host.context.library.disabledBuiltinGroups(for: firstInstance, projectID: projectID)
        #expect(disabledInProject == Set([VPBuiltinMcpGroup.browser]))

        // HostMCPServer enforces disabledGroups on initialize, tools/list, and tools/call.
        let mcp = try #require(host.context.mcp)
        let thread = ThreadID.make()
        let endpoint = mcp.issue(for: thread, videoInput: true, inlineVideoResource: true, disabledGroups: [.browser, .schedules])
        defer { mcp.revoke(endpoint.token) }
        let bridgePayload = """
        {"jsonrpc":"2.0","method":"initialize","id":1,"params":{"protocolVersion":"2025-06-18"}}
        {"jsonrpc":"2.0","method":"tools/list","id":2}
        {"jsonrpc":"2.0","method":"tools/call","id":3,"params":{"name":"veil_schedule_list","arguments":{}}}

        """
        let input = Pipe(), output = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data(bridgePayload.utf8))
        try input.fileHandleForWriting.close()
        try await MCPStdioBridge.forward(address: endpoint.url, token: endpoint.token, input: input.fileHandleForReading,
                                        output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        let responses = try output.fileHandleForReading.readDataToEndOfFile().split(separator: 10).map { try JSONValue.parse(Data($0)) }
        #expect(responses.count == 3)
        #expect(responses[0]["result"]?["capabilities"]?["resources"] == nil)
        let listedNames = (responses[1]["result"]?["tools"]?.array ?? []).compactMap { $0["name"]?.string }
        #expect(!listedNames.contains(where: { $0.hasPrefix("veil_browser_") || $0.hasPrefix("veil_schedule_") }))
        #expect(listedNames.contains("veil_work_list"))
        #expect(responses[2]["error"]?["code"]?.int == -32602)

        // Removing instance and project cleans up policy references and prunes default-equivalent rows.
        try await host.context.library.removeInstance(firstInstance.id)
        try await host.context.library.removeProject(projectID)
        let cleaned = await host.context.library.list(instances.filter { $0.id != firstInstance.id })
        #expect(cleaned.builtinPolicies.map(\.groupID) == [VPBuiltinMcpGroup.schedules.rawValue])
        #expect(cleaned.builtinPolicies.first?.projectOverrides.isEmpty == true)

        client.close()
        await host.shutdown()
    }
}
