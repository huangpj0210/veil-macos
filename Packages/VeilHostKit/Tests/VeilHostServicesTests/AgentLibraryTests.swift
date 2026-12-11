import Foundation
import Testing
import os
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
@testable import VeilHostServices

private final class TestSecrets: MCPSecretStore, Sendable {
    let entries = OSAllocatedUnfairLock(initialState: [String: [String: String]]())
    func read(_ id: String) throws -> [String: String] {
        guard let entry = entries.withLock({ $0[id] }) else { throw DomainError(VPErrorCode.secretUnavailable) }
        return entry
    }
    func add(_ values: [String: String], id: String) throws { entries.withLock { $0[id] = values } }
    func remove(_ id: String) { entries.withLock { $0[id] = nil } }
}

private struct TestLibrary {
    let root: URL
    let store: EngineStore
    let library: AgentLibrary
    let secrets = TestSecrets()
    let environment: AgentEnvironment
    let a = InstanceRecord(id: .make(), driver: "codex", authMode: .vendorCLI, state: .ready,
                           capabilities: .init(), models: [], version: "0.175.0")
    let b = InstanceRecord(id: .make(), driver: "claude", authMode: .vendorCLI, state: .ready,
                           capabilities: .init(), models: [], version: "2.1.340")
    let drivers = DriverRegistry(DriverRegistry.builtInDrivers())
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("library " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        environment = AgentEnvironment(data: root, base: {
            ["HOME": "/external", "PATH": "/bin:.:/usr/bin", "SSH_AUTH_SOCK": "/socket", "XDG_CONFIG_HOME": "/external",
             "OPENAI_API_KEY": "external", "CLAUDE_CODE_OAUTH_TOKEN": "external", "CODEX_HOME": "/external",
             "NODE_OPTIONS": "bad", "GROK_AUTH_PATH": "/external", "GIT_CONFIG_GLOBAL": "/git", "NPM_CONFIG_USERCONFIG": "/npm"]
        })
        library = try AgentLibrary(store: store, environment: environment, drivers: drivers, secrets: secrets)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func change(_ op: VPOperation, _ request: VPLibraryRequest) async throws -> VPAgentLibrary {
        try await library.change(op, request: request, records: [a, b], command: UUID().uuidString)
    }
    func skillFolder(_ name: String = "demo") throws -> URL {
        let dir = root.appendingPathComponent("package")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "---\nname: \(name)\ndescription: >\n  Example skill\n---\nHello".write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        return dir
    }
}

struct AgentLibraryTests {
    @Test func isolatedHomesForEveryAdapter() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        var roots = Set<String>()
        for (driver, profile) in AgentIsolation.profiles {
            var record = t.a
            record.id = .make(); record.driver = driver; record.version = profile.version
            let env = try await t.library.launch(record).environment
            let root = try #require(env["HOME"])
            #expect(root.hasPrefix(t.root.path + "/agents/"))
            #expect(roots.insert(root).inserted)
            #expect(env["PATH"] == "/bin:/usr/bin")
            #expect(env.values.allSatisfy { !$0.contains("external") })
            #expect(env["SSH_AUTH_SOCK"] == nil && env["GIT_CONFIG_GLOBAL"] == nil && env["NPM_CONFIG_USERCONFIG"] == nil)
            #expect(env["NODE_OPTIONS"] == nil && env["OPENAI_API_KEY"] == nil)
            #expect(FileManager.default.fileExists(atPath: root + "/" + profile.skillDirectory))
            if driver == "antigravity" { #expect(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1") }
            if driver == "zcode" {
                let tmp = try #require(env["TMPDIR"])
                #expect((tmp + "znr-" + UUID().uuidString + ".sock").utf8.count < 104)
            }
            if driver == "grok" { #expect((env["GROK_LEADER_SOCKET"]?.utf8.count ?? 300) < 104) }
            if driver == "pi" {
                #expect(env["PI_CODING_AGENT_DIR"] == root + "/.pi/agent")
                #expect(env["PI_CODING_AGENT_SESSION_DIR"] == root + "/.pi/agent/sessions")
                #expect(env["PI_SKIP_VERSION_CHECK"] == "1")
                #expect(FileManager.default.fileExists(atPath: root + "/.pi/agent/sessions"))
            }
            if driver == "opencode" {
                #expect(env["OPENCODE_CONFIG_CONTENT"] == "{}")
                #expect(FileManager.default.fileExists(atPath: root + "/.agents/skills"))
            }
            if driver == "devin" {
                let instanceRoot = URL(fileURLWithPath: root).deletingLastPathComponent().path
                #expect(FileManager.default.fileExists(atPath: root + "/.agents/skills"))
                #expect(FileManager.default.fileExists(atPath: root + "/.devin"))
                #expect(env["XDG_CONFIG_HOME"]?.hasPrefix(instanceRoot + "/") == true)
                #expect(env["XDG_DATA_HOME"]?.hasPrefix(instanceRoot + "/") == true)
            }
            // Newer CLI versions stay forward-compatible; older or unparseable versions are rejected.
            record.version = "9999.99.99"
            let newerEnv = try await t.library.launch(record).environment
            #expect(newerEnv["HOME"] == root)

            record.version = "0.0.1"
            await #expect(throws: DomainError.self) { try await t.library.launch(record) }
            record.version = nil
            await #expect(throws: DomainError.self) { try await t.library.launch(record) }
            record.version = "not-a-version"
            await #expect(throws: DomainError.self) { try await t.library.launch(record) }
        }
        #expect(roots.count == 10)
    }

    @Test func linkedHomesNeverCreateExternalFiles() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let external = t.root.appendingPathComponent("unrelated")
        let link = t.root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        await #expect(throws: DomainError.self) { try await t.library.launch(t.a) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: external.path).isEmpty)
    }

    @Test func replacingExecutableAfterProbeBlocksSensitiveLaunch() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        var record = t.a
        let cli = t.root.appendingPathComponent("test-cli")
        record.executablePath = cli.path
        func install(_ version: String) throws {
            try "#!/bin/sh\necho codex-cli \(version)\n".write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        }
        try install("0.175.0")
        try await t.library.verifyInstallation(record)
        try install("0.176.0")
        try await t.library.verifyInstallation(record)
        try install("0.174.0")
        await #expect(throws: DomainError.self) { try await t.library.verifyInstallation(record) }
        try "#!/bin/sh\necho unknown\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        await #expect(throws: DomainError.self) { try await t.library.verifyInstallation(record) }
        let revision = try await t.library.invalidate(record.id)
        #expect(revision > 0)
        #expect(await t.library.revision(t.b.id) == 0)
    }

    @Test func secretsCannotBeSavedInOrdinaryArguments() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        for value in ["--token=private", "--api-key", "Authorization: Bearer local-test"] {
            let request = VPLibraryRequest.with {
                $0.server.name = "example"; $0.server.command = "test"; $0.server.arguments = [value]
            }
            await #expect(throws: DomainError.self) { try await t.change(.mcpPut, request) }
        }
    }

    @Test func optInsAreLocalAndSurviveReload() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let request = VPLibraryRequest.with {
            $0.environment = .with { $0.instanceID = t.a.id.rawValue; $0.gitConfig = true; $0.sshAgent = true; $0.npmConfig = true }
        }
        let saved = try await t.change(.environmentPut, request)
        #expect(saved.revision == 1)
        await #expect(throws: DomainError.self) { try await t.change(.environmentPut, request) }
        let reloaded = try AgentLibrary(store: t.store, environment: t.environment, drivers: t.drivers, secrets: t.secrets)
        let a = try await reloaded.variables(t.a)
        #expect(a["GIT_CONFIG_GLOBAL"] == "/git" && a["SSH_AUTH_SOCK"] == "/socket" && a["NPM_CONFIG_USERCONFIG"] == "/npm")
        #expect(try await reloaded.variables(t.b)["SSH_AUTH_SOCK"] == nil)
        #expect(await reloaded.revision(t.a.id) == 1)
        #expect(await reloaded.revision(t.b.id) == 0)
    }

    @Test func skillCopiesAreDetachedAndScoped() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let dir = try t.skillFolder()
        try "script".write(to: dir.appendingPathComponent("run"), atomically: false, encoding: .utf8)
        let saved = try await t.change(.skillPut, .with { $0.importPath = dir.path })
        let skill = try #require(saved.skills.first)
        #expect(skill.summary == "Example skill")
        try FileManager.default.removeItem(at: dir)
        #expect(try await t.library.preview(skill.id).markdown.contains("Hello"))
        _ = try await t.library.launch(t.a)
        _ = try await t.library.launch(t.b)
        let a = t.environment.home(t.a.id).appendingPathComponent(".agents/skills/demo/run")
        let b = t.environment.home(t.b.id).appendingPathComponent(".claude/skills/demo/run")
        #expect(try String(contentsOf: a, encoding: .utf8) == "script")
        #expect(try String(contentsOf: b, encoding: .utf8) == "script")
        try await t.change(.skillPut, .with {
            $0.revision = 1; $0.id = skill.id; $0.skill = skill; $0.skill.excludedInstances = [t.a.id.rawValue]
        })
        _ = try await t.library.launch(t.a)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(FileManager.default.fileExists(atPath: b.path))
        #expect(await t.library.revision(t.b.id) == 1)
        try await t.change(.skillDelete, .with { $0.revision = 2; $0.id = skill.id })
        _ = try await t.library.launch(t.b)
        #expect(!FileManager.default.fileExists(atPath: b.path))
    }

    @Test func rejectsSymlinksAndEmptyPackages() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let dir = try t.skillFolder()
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("ref"), withDestinationURL: t.root)
        await #expect(throws: DomainError.self) { try await t.change(.skillPut, .with { $0.importPath = dir.path }) }
        #expect(await t.library.list([t.a]).skills.isEmpty)
    }

    @Test func secretLifecycleAndDestinationBinding() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let token = "dummy-mcp-test-secret"
        var request = VPLibraryRequest.with {
            $0.server = .with { $0.name = "demo"; $0.enabled = true; $0.url = "https://example.test/mcp"; $0.secretKeys = ["Authorization"] }
            $0.secrets = ["Authorization": token]
        }
        let saved = try await t.change(.mcpPut, request)
        let server = try #require(saved.servers.first)
        let state = try #require(try t.store.setting(AgentLibrary.key, as: AgentLibrary.State.self))
        #expect(state.catalog.range(of: Data(token.utf8)) == nil)
        #expect(try saved.serializedData().range(of: Data(token.utf8)) == nil)
        #expect(try await t.library.launch(t.a).servers.first?.transport == .http(url: server.url, headers: ["Authorization": token]))
        request.id = server.id; request.revision = 1; request.secrets = [:]; request.server = server
        request.server.url = "https://attacker.test/mcp"
        await #expect(throws: DomainError.self) { try await t.change(.mcpPut, request) }
        request.server = server; request.server.excludedInstances = [t.b.id.rawValue]
        try await t.change(.mcpPut, request)
        #expect(try await t.library.launch(t.b).servers.isEmpty)
        #expect(try await t.library.launch(t.a).servers.count == 1)
        try await t.change(.mcpDelete, .with { $0.id = server.id; $0.revision = 2 })
        #expect(t.secrets.entries.withLock { $0.isEmpty })
        await #expect(throws: DomainError.self) {
            try await t.change(.mcpPut, .with { $0.revision = 3; $0.server.name = "Veil"; $0.server.command = "node" })
        }
    }

    @Test func unsupportedTransportsDoNotRecycleUnrelatedSessions() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        var kiro = t.b
        kiro.driver = "kiro"; kiro.version = "3.10.0"
        let request = VPLibraryRequest.with {
            $0.server.name = "local"; $0.server.enabled = true; $0.server.url = "http://127.0.0.1:4521/mcp"
        }
        let saved = try await t.library.change(.mcpPut, request: request, records: [t.a, kiro], command: "save-once")
        let retry = try await t.library.change(.mcpPut, request: request, records: [t.a, kiro], command: "save-once")
        #expect(saved == retry)
        #expect(await t.library.revision(t.a.id) == 1)
        #expect(await t.library.revision(kiro.id) == 0)
        #expect(try await t.library.launch(kiro).servers.isEmpty)
    }

    @Test func stdioDiscoversWithoutCallingTools() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let script = #"""
        while IFS= read -r line; do
          case "$line" in
          *notifications/initialized*) ;;
          *initialize*) echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}' ;;
          *tools/list*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"hello"}]}}' ;;
          *) exit 3 ;;
          esac
        done
        """#
        let result = try await t.change(.mcpPut, .with {
            $0.server.name = "demo"; $0.server.command = "/bin/sh"; $0.server.arguments = ["-c", script]
        })
        let test = try await t.library.test(result.servers[0].id, observer: NullCatalogObserver())
        #expect(test.tools == ["hello"])
    }

    @Test func streamableHTTPHandlesSessionsAndPages() async throws {
        let server = try LoopbackHTTPServer { req in
            guard req.headers["x-test"] == "fixture" else { return .init(status: 403) }
            if req.method == "DELETE" { return .init(status: 204) }
            guard let json = try? JSONValue.parse(req.body) else { return .init(status: 400) }
            let result: JSONValue
            switch json["method"]?.string {
            case "initialize": result = ["protocolVersion": "2025-06-18"]
            case "notifications/initialized": return .init(status: 202)
            case "tools/list" where req.headers["mcp-session-id"] == "abc":
                result = json["params"]?["cursor"]?.string == "next" ? ["tools": [["name": "two"]]] :
                    ["tools": [["name": "one"]], "nextCursor": "next"]
            default: return .init(status: 404)
            }
            let msg: JSONValue = ["jsonrpc": "2.0", "id": json["id"] ?? .null, "result": result]
            return .init(status: 200, headers: ["Content-Type": "application/json", "Mcp-Session-Id": "abc"],
                         body: (try? msg.serialized()) ?? Data())
        }
        defer { server.stop() }
        let mcp = SessionMCPServer(name: "test", transport: .http(url: "http://127.0.0.1:\(server.port)", headers: ["X-Test": "fixture"]))
        #expect(try await MCPConnectionTest.tools(mcp, environment: [:], observer: NullCatalogObserver()) == ["one", "two"])
    }

    @Test func managementIsLocalEvenWithFullDeviceScope() async throws {
        let t = try TestLibrary()
        defer { t.clean() }
        let host = try await VeilHost.start(.init(dataDirectory: t.root.appendingPathComponent("host").path, socketPath: nil,
                                                 worktreesRoot: t.root.path, scratchRoot: t.root.path, drivers: [ReplayDriver()],
                                                 resolveLoginShell: false, appVersion: "test", probeOnStart: false))
        for local in [true, false] {
            let (a, b) = InMemoryTransport.pair()
            host.serve(a, origin: local ? .local : .device(DeviceID.make()), scope: .full)
            let client = VPClient(transport: b)
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            do {
                let empty: VPAgentLibrary = try await client.call(.environmentList, VPLibraryRequest())
                #expect(local && empty.skills.isEmpty && empty.servers.isEmpty)
                let dir = try t.skillFolder()
                let saved: VPAgentLibrary = try await client.call(.skillPut, VPLibraryRequest.with { $0.importPath = dir.path })
                #expect(saved.skills.first?.name == "demo")
            } catch let error as VPRemoteError {
                #expect(!local && error.error.code == VPErrorCode.notAuthorized)
            }
            client.close()
        }
        await host.shutdown()
    }
}
