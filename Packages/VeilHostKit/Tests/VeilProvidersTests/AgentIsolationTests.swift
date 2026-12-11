import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

struct AgentIsolationTests {
    @Test func isolationMinimumVersionAllowsNewerAndRejectsOlderOrUnparseable() throws {
        let profile = try #require(AgentIsolation.profiles["antigravity"])
        let baseline = try #require(SemanticVersion(profile.version))
        let instanceID = InstanceID.make()
        let isolatedContext = ProbeContext(instanceID: instanceID, environment: ["VEIL_AGENT_INSTANCE": instanceID.rawValue])
        let nonIsolatedContext = ProbeContext(instanceID: instanceID, environment: [:])

        // Exact baseline and newer releases pass.
        #expect(profile.supports(baseline))
        #expect(profile.supports(profile.version))
        #expect(AgentIsolation.rejected(isolatedContext, driver: "antigravity", version: baseline, path: "/bin/agy", isolation: profile) == nil)
        for newer in ["1.5.28", "1.6.0", "2.0.0", "1.5.28-beta.1"] {
            let parsed = try #require(SemanticVersion(newer))
            #expect(profile.supports(parsed))
            #expect(profile.supports(newer))
            #expect(AgentIsolation.rejected(isolatedContext, driver: "antigravity", version: parsed, path: "/bin/agy", isolation: profile) == nil)
        }

        // Older versions and prereleases of the baseline fail with versionTooLow + isolationUnsupported.
        for older in ["1.5.26", "1.5.0", "1.5.27-beta.1"] {
            let parsed = try #require(SemanticVersion(older))
            #expect(!profile.supports(parsed))
            #expect(!profile.supports(older))
            let rejected = try #require(AgentIsolation.rejected(isolatedContext, driver: "antigravity", version: parsed, path: "/bin/agy", isolation: profile))
            #expect(rejected.state == .versionTooLow)
            #expect(rejected.error?.code == VPErrorCode.isolationUnsupported)
            #expect(rejected.error?.args["minimum"] == profile.version)
            #expect(rejected.error?.recovery.contains(.runSetup(instance: instanceID, driver: "antigravity")) == true)
        }

        // Missing or unparseable version strings are never accepted.
        #expect(!profile.supports(nil))
        #expect(!profile.supports(""))
        #expect(!profile.supports("unknown-build"))

        // Unprofiled driver in an isolated context is rejected with .error.
        let unprofiled = try #require(AgentIsolation.rejected(isolatedContext, driver: "unknown-driver", version: baseline, path: "/bin/unknown", isolation: nil))
        #expect(unprofiled.state == .error)
        #expect(unprofiled.error?.code == VPErrorCode.isolationUnsupported)

        // Non-isolated probe context is not rejected.
        let olderParsed = try #require(SemanticVersion("1.0.0"))
        #expect(AgentIsolation.rejected(nonIsolatedContext, driver: "antigravity", version: olderParsed, path: "/bin/agy", isolation: profile) == nil)
    }

    @Test func nativeMCPShapesRespectTransportAndReservedServer() throws {
        let stdio = SessionMCPServer(name: "docs", transport: .stdio(command: "doc-tool", arguments: ["a file"], environment: ["KEY": "value"]))
        let http = SessionMCPServer(name: "index", transport: .http(url: "https://example.org/mcp", headers: ["X-Test": "value"]))
        #expect(http.acp(http: false) == nil)
        #expect(http.acp(http: true)?["headers"]?.array?.first?["name"]?.string == "X-Test")
        #expect(http.config(format: .snakeCase)["http_headers"]?["X-Test"]?.string == "value")
        #expect(http.config(format: .standard)["headers"]?["X-Test"]?.string == "value")
        #expect(stdio.acp(http: false)?["env"]?.array?.first?["name"]?.string == "KEY")
        #expect(stdio.acp(http: true)?["type"] == nil)
        #expect(stdio.config(format: .snakeCase)["type"] == nil)
        #expect(stdio.config(format: .standard)["env"]?["KEY"]?.string == "value")
        let id = InstanceID.make()
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: "/tmp",
                                     selection: ModelSelection(instance: id), runtimeMode: .supervised, environment: [:])
        request.externalMCP = [stdio, http, .init(name: "Veil", transport: http.transport)]
        #expect(request.allMCPServers.map(\.name) == ["docs", "index"])
        request.mcp = McpEndpoint(url: "http://127.0.0.1:7777", token: "test-value")
        #expect(request.allMCPServers.map(\.name) == ["docs", "index", "veil"])
        #expect(request.mcpConfiguration(format: .snakeCase)["veil"]?["http_headers"]?["Authorization"]?.string == "Bearer test-value")
    }

    @Test func everyTransportKeepsExactlyOneBuiltinAndOnlyCompatibleExternalServers() throws {
        let id = InstanceID.make()
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: "/tmp",
                                     selection: ModelSelection(instance: id), runtimeMode: .supervised, environment: [:])
        let endpoint = McpEndpoint(url: "http://127.0.0.1:1234/mcp", token: "token", bridgeExecutable: "/app/veild")
        request.externalMCP = [.init(name: "VeIL", transport: .http(url: "https://invalid.example", headers: [:])),
                               .init(name: "local", transport: .stdio(command: "docs", arguments: [], environment: [:])),
                               .init(name: "remote", transport: .http(url: "https://example.org", headers: [:]))]
        request.mcp = endpoint
        for format in [SessionMCPServer.MCPConfigFormat.snakeCase, .standard] {
            let config = try #require(request.mcpConfiguration(format: format).object)
            #expect(config.keys.sorted() == ["local", "remote", "veil"])
            #expect(config["veil"]?["url"]?.string == endpoint.url)
            #expect(config["veil"]?[format == .snakeCase ? "http_headers" : "headers"]?["Authorization"]?.string == "Bearer token")
        }
        #expect(request.acpMCPServers(http: true).compactMap { $0["name"]?.string } == ["local", "remote", "veil"])
        #expect(request.acpMCPServers(http: false).compactMap { $0["name"]?.string } == ["local", "veil"])
        request.mcp?.bridgeExecutable = "veild"
        #expect(request.acpMCPServers(http: false).compactMap { $0["name"]?.string } == ["local"])
        request.mcp = nil
        #expect(request.acpMCPServers(http: true).compactMap { $0["name"]?.string } == ["local", "remote"])
    }

    @Test func zcodePromptConfigurationIsInvocationPrivateAndRetainsInstanceStorage() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let storage = root.appendingPathComponent("home/.zcode")
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        let marker = storage.appendingPathComponent("marker")
        try Data("unchanged".utf8).write(to: marker)
        for token in ["one", "two"] {
            let folder = root.appendingPathComponent(token)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            var env = ["HOME": root.appendingPathComponent("home").path, "ZCODE_STORAGE_DIR": storage.path,
                       "ZCODE_DATA_BASE_DIR": root.appendingPathComponent("home").path, "NO_PROXY": "127.0.0.1"]
            let endpoint = McpEndpoint(url: "http://127.0.0.1:1234/mcp", token: token)
            try ZCodeStandalone.configureMCP(endpoint, in: folder, environment: &env)
            #expect(env["HOME"] == folder.path && env["ZCODE_STORAGE_DIR"] == storage.path)
            #expect(env["ZCODE_DATA_BASE_DIR"] == root.appendingPathComponent("home").path)
            #expect(env["ZCODE_NO_PROXY"] == "127.0.0.1")
            #expect(folder.appendingPathComponent(".zcode").resolvingSymlinksInPath().path == storage.path)
        }
        for token in ["one", "two"] {
            let folder = root.appendingPathComponent(token)
            let file = folder.appendingPathComponent(".agents/mcp.json")
            let attrs = try fm.attributesOfItem(atPath: file.path)
            #expect(attrs[.posixPermissions] as? Int == 0o600)
            let config = try JSONValue.parse(Data(contentsOf: file))
            #expect(config["mcpServers"]?["veil"]?["headers"]?["Authorization"]?.string == "Bearer " + token)
            #expect(config["mcpServers"]?["veil"]?["timeoutMs"]?.int == 180_000)
            try fm.removeItem(at: folder)
        }
        #expect(try String(contentsOf: marker, encoding: .utf8) == "unchanged")
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("home/.agents/mcp.json").path))
    }
}
