import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

@Suite struct DevinTests {
    @Test func devinHarvestReadsCatalogSkillsAndDeletesScratchSession() async throws {
        let menu: JSONValue = [
            ["value": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6"],
            ["value": "gpt-5.4", "name": "GPT 5.4"],
        ]
        @Sendable func options(_ model: String, mode: String = "accept-edits") -> JSONValue {
            [
                ["id": "mode", "name": "Session Mode", "category": "mode", "type": "select", "currentValue": .string(mode),
                 "options": [["value": "accept-edits", "name": "Code"], ["value": "smart", "name": "Smart"], ["value": "bypass", "name": "Bypass Permissions"]]],
                ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": .string(model), "options": menu],
            ]
        }
        let server = ScriptedACPServer(
            answers: [
                "initialize": [
                    "protocolVersion": 1,
                    "agentCapabilities": [
                        "loadSession": true,
                        "promptCapabilities": ["image": true, "embeddedContext": true],
                        "mcpCapabilities": ["http": true, "sse": true],
                        "sessionCapabilities": ["list": [:], "delete": [:], "close": [:]],
                    ],
                ],
                "session/new": ["sessionId": "devin-harvest", "configOptions": options("claude-sonnet-4-6")],
                "session/delete": [:],
            ],
            lateNotifications: [
                ("session/update", ["sessionId": "devin-harvest", "update": [
                    "sessionUpdate": "available_commands_update",
                    "availableCommands": [
                        ["name": "compact", "description": "Force conversation compaction", "_meta": ["cognition.ai/category": "Session"]],
                        ["name": "declarative-repo-setup", "description": "Generate environment.yaml", "_meta": ["cognition.ai/category": "Skills"]],
                    ],
                ]]),
            ]
        ) { change in
            let selected = change["value"]?.string ?? ""
            return ["configOptions": options(selected)]
        }

        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let harvested = try await ACPDriver.harvestResult(rpc: rpc, profile: .devin, workspace: "/tmp/harvest", instance: InstanceID("ins_devin"))
        #expect(harvested.models.map(\.id) == ["claude-sonnet-4-6", "gpt-5.4"])
        #expect(harvested.models.first(where: \.isDefault)?.id == "claude-sonnet-4-6")
        #expect(harvested.slashCommands.count == 2)
        #expect(harvested.slashCommands.first { $0.name == "compact" }?.kind == .command)
        #expect(harvested.slashCommands.first { $0.name == "declarative-repo-setup" }?.kind == .skill)

        let sent = await server.waitForRequests(5)
        #expect(sent.compactMap { $0["method"]?.string } == ["initialize", "session/new", "session/set_config_option", "session/set_config_option", "session/delete"])
        #expect(!sent.contains { $0["method"]?.string == "session/prompt" })
    }

    @Test func devinSessionMapsModesAndResumesViaSessionLoad() async throws {
        let modeOptions: JSONValue = [
            ["value": "accept-edits", "name": "Code"],
            ["value": "smart", "name": "Smart"],
            ["value": "ask", "name": "Ask"],
            ["value": "plan", "name": "Plan"],
            ["value": "bypass", "name": "Bypass Permissions"],
        ]
        @Sendable func config(mode: String) -> JSONValue {
            [
                ["id": "mode", "name": "Session Mode", "category": "mode", "type": "select", "currentValue": .string(mode), "options": modeOptions],
                ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "gpt-5.4",
                 "options": [["value": "gpt-5.4", "name": "GPT 5.4"]]],
            ]
        }

        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true, "sessionCapabilities": ["close": [:]]]],
            "session/new": ["sessionId": "devin-s1", "configOptions": config(mode: "smart")],
            "session/prompt": ["stopReason": "end_turn"],
            "session/close": [:],
        ]) { change in
            let mode = change["value"]?.string ?? "accept-edits"
            return ["configOptions": config(mode: mode)]
        }

        let instance = InstanceID("ins_devin")
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let session = try await ACPSession.open(
            rpc: rpc, process: nil, profile: .devin,
            request: SessionRequest(threadID: ThreadID("thr_1"), sessionID: SessionID("ses_1"), instanceID: instance,
                                    workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                    runtimeMode: .supervised, environment: [:])
        )
        var iter = session.events.makeAsyncIterator()
        #expect(await iter.next()?.event == .sessionReady(nativeSessionID: "devin-s1"))
        _ = await iter.next()

        // `.supervised` falls back to `.autoAcceptEdits` -> `"accept-edits"`.
        try await session.startTurn(TurnStart(turnID: TurnID("trn_1"), input: [TurnInput(itemID: ItemID("itm_1"), text: "one")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .supervised))
        while let ev = await iter.next() { if case .turnCompleted = ev.event { break } }

        try await session.startTurn(TurnStart(turnID: TurnID("trn_2"), input: [TurnInput(itemID: ItemID("itm_2"), text: "two")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .auto))
        while let ev = await iter.next() { if case .turnCompleted = ev.event { break } }

        try await session.startTurn(TurnStart(turnID: TurnID("trn_3"), input: [TurnInput(itemID: ItemID("itm_3"), text: "three")],
                                              selection: ModelSelection(instance: instance), runtimeMode: .fullAccess))
        while let ev = await iter.next() { if case .turnCompleted = ev.event { break } }

        let modeWrites = server.requests.withLock { $0 }
            .filter { $0["method"]?.string == "session/set_config_option" && $0["params"]?["configId"]?.string == "mode" }
            .compactMap { $0["params"]?["value"]?.string }
        #expect(modeWrites == ["accept-edits", "smart", "bypass"])
        await session.close()

        // Cross-process resume falls back to `session/load` because Devin advertises `loadSession: true`.
        let resumeServer = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]],
            "session/load": ["configOptions": config(mode: "accept-edits")],
        ])
        let resumeRPC = JSONRPCConnection(input: resumeServer.toClient, writer: { resumeServer.receive($0) }, includeVersion: true)
        let resumed = try await ACPSession.open(
            rpc: resumeRPC, process: nil, profile: .devin,
            request: SessionRequest(threadID: ThreadID("thr_1"), sessionID: SessionID("ses_2"), instanceID: instance,
                                    workspacePath: "/work/demo", selection: ModelSelection(instance: instance),
                                    runtimeMode: .autoAcceptEdits, resumeNativeSessionID: "devin-s1", environment: [:])
        )
        var resumeIter = resumed.events.makeAsyncIterator()
        #expect(await resumeIter.next()?.event == .sessionReady(nativeSessionID: "devin-s1"))
        let resumeMethods = resumeServer.requests.withLock { $0 }.compactMap { $0["method"]?.string }
        #expect(resumeMethods == ["initialize", "session/load"])
        await resumed.close()
    }

    @Test func loginCheckDetectsAuthStatusAndBypassWithAPIKey() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-devin-login-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let check = try #require(ACPProfile.devin.loginCheck)
        let apiKeySupport = ACPProfile.devin.apiKeySupport

        let loggedOutScript = "\(dir)/devin-out"
        try "#!/bin/sh\necho 'Not logged in.'\n".write(toFile: loggedOutScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: loggedOutScript)

        #expect(await ACPDriver.passesLoginCheck(check, executable: loggedOutScript, environment: [:], apiKeySupport: apiKeySupport) == false)
        #expect(await ACPDriver.passesLoginCheck(check, executable: loggedOutScript,
                                                 environment: ["WINDSURF_API_KEY": "sk-ws-test"],
                                                 apiKeySupport: apiKeySupport) == true)

        let loggedInScript = "\(dir)/devin-in"
        try "#!/bin/sh\necho 'Logged in as user@example.com'\n".write(toFile: loggedInScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: loggedInScript)

        #expect(await ACPDriver.passesLoginCheck(check, executable: loggedInScript, environment: [:], apiKeySupport: apiKeySupport) == true)
    }

    @Test func localDevinProbeAndIsolationInTempDir() async throws {
        let inheritedPath = ProcessInfo.processInfo.environment["PATH"]
        guard let executable = ExecutableLocator.find("devin", path: inheritedPath, extraDirectories: ACPProfile.devin.defaultDirectories),
              let versionOut = try? await CommandRunner.run(executable, ["--version"],
                                                            environment: ["PATH": inheritedPath ?? "/usr/bin:/bin"], timeout: .seconds(15)),
              versionOut.succeeded,
              let version = SemanticVersion(versionOut.stdout),
              version >= ACPProfile.devin.minimumVersion else {
            return
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("veil-devin-live-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let config = root.appendingPathComponent("config")
        let data = root.appendingPathComponent("data")
        let state = root.appendingPathComponent("state")
        let cache = root.appendingPathComponent("cache")
        let runtime = root.appendingPathComponent("runtime")
        for dir in [home, config, data, state, cache, runtime] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let instance = InstanceID("ins_devin_live_test")
        let env: [String: String] = [
            "PATH": inheritedPath ?? "/usr/bin:/bin",
            "HOME": home.path,
            "XDG_CONFIG_HOME": config.path,
            "XDG_DATA_HOME": data.path,
            "XDG_STATE_HOME": state.path,
            "XDG_CACHE_HOME": cache.path,
            "XDG_RUNTIME_DIR": runtime.path,
            "TMPDIR": runtime.path + "/",
            "VEIL_AGENT_INSTANCE": instance.rawValue,
        ]

        let driver = ACPDriver(.devin)
        let context = ProbeContext(instanceID: instance, environment: env, executablePath: executable)
        let probed = await driver.probe(context)
        #expect(probed.state == .notLoggedIn)
        #expect(probed.version == version.description)

        let isolation = try #require(ACPProfile.devin.isolation)
        try await driver.verifyInstallation(ProbeContext(instanceID: instance, environment: env, executablePath: probed.executablePath),
                                            isolation: isolation)
    }

    @Test func devinHarvestPublishesPreliminaryCatalogBeforeProbingOptions() async throws {
        let menu: JSONValue = [
            ["value": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6"],
            ["value": "gpt-5.4", "name": "GPT 5.4"],
        ]
        @Sendable func options(_ model: String) -> JSONValue {
            let levels: [JSONValue] = model == "gpt-5.4"
                ? [["value": "medium"], ["value": "xhigh"]]
                : [["value": "low"], ["value": "high"]]
            let currentLevel = model == "gpt-5.4" ? "xhigh" : "low"
            return [
                ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": .string(model), "options": menu],
                ["id": "thought_level", "name": "Thought Level", "category": "thought_level", "type": "select",
                 "currentValue": .string(currentLevel), "options": .array(levels)],
            ]
        }
        let server = ScriptedACPServer(answers: [
            "initialize": [
                "protocolVersion": 1,
                "agentCapabilities": ["loadSession": true, "sessionCapabilities": ["delete": [:]]],
            ],
            "session/new": ["sessionId": "devin-prelim", "configOptions": options("claude-sonnet-4-6")],
            "session/delete": [:],
        ]) { change in
            let selected = change["value"]?.string ?? ""
            return ["configOptions": options(selected)]
        }

        let captured = OSAllocatedUnfairLock(initialState: [(result: HarvestResult, methodsAtPublish: [String])]())
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let harvested = try await ACPDriver.harvestResult(
            rpc: rpc,
            profile: .devin,
            workspace: "/tmp/harvest",
            instance: InstanceID("ins_devin"),
            commandGrace: .zero,
            onPreliminary: { result in
                let methods = server.requests.withLock { $0.compactMap { $0["method"]?.string } }
                captured.withLock { $0.append((result, methods)) }
            }
        )

        let emissions = captured.withLock { $0 }
        #expect(emissions.count == 1)
        let first = try #require(emissions.first)
        #expect(first.methodsAtPublish == ["initialize", "session/new"])
        #expect(first.result.partialModelOptions == true)
        #expect(first.result.models.map(\.id) == ["claude-sonnet-4-6", "gpt-5.4"])
        #expect(first.result.models[0].effortOptionsKnown == true)
        #expect(first.result.models[0].efforts == ["low", "high"])
        #expect(first.result.models[1].effortOptionsKnown == false)
        #expect(first.result.models[1].efforts.isEmpty)

        #expect(harvested.models.map(\.id) == ["claude-sonnet-4-6", "gpt-5.4"])
        #expect(harvested.models.allSatisfy { $0.effortOptionsKnown })
        #expect(harvested.models[1].efforts == ["medium", "xhigh"])
        #expect(harvested.models[1].defaultEffort == "xhigh")
    }
}
