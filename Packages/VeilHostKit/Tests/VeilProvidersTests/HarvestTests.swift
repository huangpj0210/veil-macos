import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

/// The catalog-harvest wire dances (PRV-06, ONB-04): one scratch session just
/// to read the catalog the agent publishes there, no prompt ever sent.
@Suite struct HarvestTests {
    @Test func acpHarvestReadsTheCatalogOfTheScratchSession() async throws {
        // Shapes as kimi 2.9.1 publishes them (recorded in the edit-and-verify fixture).
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]],
            "session/new": ["sessionId": "session_harvest", "configOptions": [
                ["type": "select", "id": "model", "name": "Model", "category": "model", "currentValue": "kimi-code/k3", "options": [
                    ["value": "kimi-code/kimi-for-coding", "name": "K2.8 Preview"],
                    ["value": "kimi-code/k3", "name": "K3"],
                    ["value": "kimi-code/k3.1-pro", "name": "K3.1 Pro"],
                ]],
                ["type": "select", "id": "thinking", "name": "Thinking", "category": "thought_level", "currentValue": "on", "options": [
                    ["value": "off"], ["value": "on"],
                ]],
            ]],
        ]) { change in
            let value = change["value"] ?? .null
            let model: JSONValue = ["type": "select", "id": "model", "currentValue": value]
            if value == "kimi-code/k3.1-pro" { return ["configOptions": [model]] }
            return ["configOptions": [model, ["type": "select", "id": "thinking", "currentValue": "high",
                                                "options": [["group": "effort", "options": [["value": "low"], ["value": "high"], ["value": "max"]]]]]]]
        }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let models = try await ACPDriver.harvest(rpc: rpc, profile: .kimi, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        #expect(models.map(\.id) == ["kimi-code/kimi-for-coding", "kimi-code/k3", "kimi-code/k3.1-pro"])
        #expect(models.first { $0.isDefault }?.id == "kimi-code/k3")
        #expect(models.first { $0.isDefault }?.efforts == ["off", "on"])
        #expect(models.first?.displayName == "K2.8 Preview")

        #expect(models.map(\.efforts) == [["low", "high", "max"], ["off", "on"], []])
        #expect(models.map(\.defaultEffort) == ["high", "on", nil])
        // Only model switches, ending with a forced restore. No prompt.
        let sent = await server.waitForRequests(5)
        #expect(sent.compactMap { $0["method"]?.string } == ["initialize", "session/new", "session/set_config_option",
                                                               "session/set_config_option", "session/set_config_option"])
        #expect(sent.compactMap { $0["params"]?["value"]?.string } == ["kimi-code/kimi-for-coding", "kimi-code/k3.1-pro", "kimi-code/k3"])
        // The scratch workspace is the session's cwd and Veil's MCP is never attached.
        #expect(sent[1]["params"]?["cwd"]?.string == "/tmp/harvest")
        #expect(sent[1]["params"]?["mcpServers"]?.array == [])
    }

    @Test func acpHarvestAbsorbsTheLateConfigOptions() async throws {
        // The answer carries no catalog at all; the config options arrive in a
        // `config_option_update` notification right after it, as slow ACP agents do.
        let server = ScriptedACPServer(
            answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]],
                "session/new": ["sessionId": "session_harvest"],
                "session/set_config_option": ["configOptions": []],
            ],
            lateNotifications: [
                ("session/update", ["sessionId": "session_harvest", "update": [
                    "sessionUpdate": "config_option_update",
                    "configOptions": .array([
                        ["type": "select", "id": "model", "name": "Model", "category": "model", "currentValue": "kimi-code/k3", "options": [
                            ["value": "kimi-code/kimi-for-coding", "name": "K2.8 Preview"],
                            ["value": "kimi-code/k3", "name": "K3"],
                        ]],
                    ]),
                ]]),
            ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let models = try await ACPDriver.harvest(rpc: rpc, profile: .kimi, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        #expect(models.map(\.id) == ["kimi-code/kimi-for-coding", "kimi-code/k3"])
        #expect(models.first { $0.isDefault }?.id == "kimi-code/k3")
        #expect(!models[0].effortOptionsKnown && models[1].effortOptionsKnown)
    }

    @Test func antigravityDiscoversGroupedModelsAndRestoresBothSelections() async throws {
        let menu: JSONValue = [
            ["group": "Gemini", "options": [["value": "neon"], ["value": "carbon"], ["value": "neon"]]],
            ["value": "stale"], ["value": "orchestrator"], ["value": "sonnet"],
        ]
        @Sendable func options(_ model: String, level: String?) -> JSONValue {
            var list: [JSONValue] = [["id": "family", "category": "model", "type": "select",
                                      "currentValue": .string(model), "options": menu]]
            if let level {
                let choices = model == "neon" ? ["low", "medium", "high", "xhigh"] : ["low", "medium", "high"]
                list.append(["id": "depth", "type": "select", "category": "thought_level",
                             "currentValue": .string(level), "options": .array(choices.map { ["value": .string($0)] })])
            }
            return .array(list)
        }
        let server = ScriptedACPServer(answers: [
            "initialize": ["agentCapabilities": ["sessionCapabilities": ["delete": [:]]]],
            "session/new": ["sessionId": "s", "configOptions": options("carbon", level: "high")],
            "session/delete": [:],
        ]) { change in
            let selected = change["value"]?.string ?? ""
            if selected == "stale" { return ["configOptions": options("neon", level: "xhigh")] }
            return ["configOptions": options(selected, level: selected == "orchestrator" ? nil : "medium")]
        }
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let models = try await ACPDriver.harvest(rpc: rpc, profile: .antigravity, workspace: "/tmp/harvest", instance: .make())
        #expect(models.map(\.id) == ["neon", "carbon", "stale", "orchestrator", "sonnet"])
        #expect(models[0].efforts == ["low", "medium", "high", "xhigh"])
        #expect(models[1].isDefault)
        #expect(models[2].efforts.isEmpty && !models[2].effortOptionsKnown)
        #expect(models[3].efforts.isEmpty && models[3].effortOptionsKnown)
        #expect(models.map(\.defaultEffort) == ["medium", "high", nil, nil, "medium"])
        let sent = server.requests.withLock { $0 }
        #expect(sent.compactMap { $0["params"]?["value"]?.string } == ["neon", "stale", "orchestrator", "sonnet", "carbon", "high"])
        #expect(sent.compactMap { $0["params"]?["configId"]?.string } == ["family", "family", "family", "family", "family", "depth"])
        #expect(sent.last?["method"] == "session/delete")
        #expect(!sent.contains { $0["method"] == "session/prompt" })
    }

    @Test func acpHarvestAbsorbsGroksModelsUpdate() async throws {
        // grok 1.0.92, measured 2026-12-12: `_x.ai/models/update` lands ~1.5s after
        // the answer, its payload the legacy models shape outright.
        let server = ScriptedACPServer(
            answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]],
                "session/new": ["sessionId": "session_harvest", "models": ["currentModelId": "grok-4.6", "availableModels": .array([])]],
            ],
            lateNotifications: [
                ("_x.ai/models/update", ["currentModelId": "grok-4.7", "availableModels": .array([
                    ["modelId": "grok-4.7", "name": "Grok 4.7", "_meta": [
                        "supportsReasoningEffort": true, "reasoningEffort": "low",
                        "reasoningEfforts": [["value": "high", "default": true], ["value": "low"]],
                    ]],
                    ["modelId": "grok-4.6", "name": "Grok 4.6"],
                ])]),
            ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let models = try await ACPDriver.harvest(rpc: rpc, profile: .grok, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        #expect(models.map(\.id) == ["grok-4.7", "grok-4.6"])
        #expect(models.first { $0.isDefault }?.id == "grok-4.7")
        #expect(models.first?.efforts == ["high", "low"])
        #expect(models.first?.defaultEffort == "high")
        #expect(models.last?.efforts.isEmpty == true)
    }

    @Test func acpHarvestDeletesTheScratchSessionWhenAdvertised() async throws {
        // kimi 2.9.1 advertises `sessionCapabilities.delete` (measured 2026-12-12);
        // agents that persist sessions would otherwise keep one empty session per harvest.
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true, "sessionCapabilities": ["delete": [:]]]],
            "session/new": ["sessionId": "session_harvest", "configOptions": [
                ["type": "select", "id": "model", "name": "Model", "category": "model", "currentValue": "kimi-code/k3", "options": [
                    ["value": "kimi-code/k3", "name": "K3"],
                ]],
            ]],
            "session/delete": ["deleted": true],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let models = try await ACPDriver.harvest(rpc: rpc, profile: .kimi, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        #expect(models.map(\.id) == ["kimi-code/k3"])
        let sent = await server.waitForRequests(3)
        #expect(sent.compactMap { $0["method"]?.string } == ["initialize", "session/new", "session/delete"])
        #expect(sent[2]["params"]?["sessionId"]?.string == "session_harvest")
    }

    @Test func acpHarvestKeepsTheSessionWhenDeleteIsNotAdvertised() async throws {
        // agy 1.5.27 and grok 1.0.92 advertise no `delete` (measured 2026-12-12):
        // nothing is sent past `session/new` and the process end closes the session.
        let server = ScriptedACPServer(answers: [
            "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true, "sessionCapabilities": ["close": [:], "list": [:]]]],
            "session/new": ["sessionId": "session_harvest", "models": ["currentModelId": "grok-4.6", "availableModels": .array([
                ["modelId": "grok-4.6", "name": "Grok 4.6"],
            ])]],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        _ = try await ACPDriver.harvest(rpc: rpc, profile: .grok, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        _ = await server.waitForRequests(2)
        try await Task.sleep(for: .milliseconds(100))
        let all = server.requests.withLock { $0 }
        #expect(all.compactMap { $0["method"]?.string } == ["initialize", "session/new"])
    }

    @Test func zcodeHarvestReadsTheCatalogAndClosesTheSession() async throws {
        // Shapes as zcode 0.18.4 publishes them (recorded in the write-with-permission fixture).
        let provider = "7039641d-4a91-44d9-b22c-7f5565cbf8c5"
        let server = ScriptedZCodeServer(answers: [
            "session/create": [
                "session": ["sessionId": "sess_harvest"],
                "settings": ["model": [
                    "current": ["providerId": .string(provider), "modelId": "glm-5.3", "options": ["reasoningLevel": "max"]],
                    "available": .array([
                        ["ref": ["providerId": .string(provider), "modelId": "gemini-3.8-flash"], "label": "gemini-3.8-flash", "providerLabel": "APS",
                         "reasoning": ["levels": .array([["value": "disabled"], ["value": "enabled"]]), "defaultLevel": "enabled"]],
                        ["ref": ["providerId": .string(provider), "modelId": "glm-5.3"], "label": "glm-5.3", "providerLabel": "APS",
                         "reasoning": ["levels": .array([["value": "low"], ["value": "high"], ["value": "max"]]), "defaultLevel": "max"]],
                    ]),
                ]],
            ],
            "session/close": ["closed": true],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) })
        let models = try await ZCodeDriver.harvest(rpc: rpc, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        #expect(models.map(\.id) == ["\(provider)/gemini-3.8-flash", "\(provider)/glm-5.3"])
        #expect(models.first { $0.isDefault }?.id == "\(provider)/glm-5.3")
        #expect(models.first { $0.isDefault }?.efforts == ["low", "high", "max"])
        #expect(models.first { $0.isDefault }?.defaultEffort == "max")
        #expect(models.first?.displayName?.contains("gemini-3.8-flash") == true)
        #expect(models.first?.providerID == provider)
        #expect(models.first?.providerName == "APS")

        // The session is closed again and nothing else is ever sent: no subscribe, no send.
        let sent = await server.waitForRequests(2)
        #expect(sent.compactMap { $0["method"]?.string } == ["session/create", "session/close"])
        #expect(sent[0]["params"]?["workspace"]?["workspacePath"]?.string == "/tmp/harvest")
    }

    @Test func kiroHarvestReadsThePassiveCatalogCommand() async throws {
        // A fake kiro-cli (builtins only: the test environment carries no PATH):
        // `whoami` signs in, `chat --list-models` prints the catalog shape 3.10.0
        // printed 2026-12-12. The harvest never starts the `acp` server.
        let fake = try writeFakeKiro_cli(signedIn: true)
        let context = HarvestContext(instanceID: InstanceID("kiro_x"), environment: ["PATH": "/usr/bin:/bin"], executablePath: fake, workspacePath: "/tmp")
        let result = await ACPDriver(.kiro).harvestCatalog(context)
        #expect(result.error == nil)
        #expect(result.models.map(\.id) == ["auto", "claude-opus-5.5", "gpt-5.6-sol"])
        #expect(result.models.first?.isDefault == true)
        #expect(result.models.first?.displayName == "auto")
        #expect(result.models[1].displayName == "Claude Opus 5.5")
        #expect(result.models.map(\.defaultEffort) == [nil, "medium", "high"])
        #expect(result.models[0].efforts.isEmpty)
        #expect(result.models[1].efforts == ["low", "medium", "high", "xhigh", "max"])
        #expect(result.models[2].efforts == ["none", "low", "medium", "high", "xhigh", "max"])
    }

    @Test func kiroHarvestReportsSignedOutBeforeTheCatalogCommand() async throws {
        // Signed out, `--list-models` would open a browser sign-in instead of
        // answering: the login check gates it and the catalog command never runs.
        let fake = try writeFakeKiro_cli(signedIn: false)
        let marker = fake + ".catalog-ran"
        let context = HarvestContext(instanceID: InstanceID("kiro_x"), environment: ["PATH": "/usr/bin:/bin"], executablePath: fake, workspacePath: "/tmp")
        let result = await ACPDriver(.kiro).harvestCatalog(context)
        #expect(result.models.isEmpty)
        #expect(result.error?.code == VPErrorCode.providerNotLoggedIn)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    /// A bash script standing in for kiro-cli: answers `whoami` by `signedIn`,
    /// prints a fixed catalog for `chat --list-models` and records the invocation;
    /// everything else (notably `acp`) exits nonzero.
    private func writeFakeKiro_cli(signedIn: Bool) throws -> String {
        let path = "/tmp/fake-kiro-cli-\(UUID().uuidString)"
        let script = """
            #!/bin/bash
            if [ "$1" = "whoami" ]; then
              \(signedIn ? "echo '{}'; exit 0" : "exit 1")
            fi
            if [ "$1" = "chat" ]; then
              touch "\(path).catalog-ran"
              echo '{"models":[{"model_name":"auto","model_id":"auto"},{"model_name":"Claude Opus 5.5","model_id":"claude-opus-5.5"},{"model_name":"GPT 5.6 Sol","model_id":"gpt-5.6-sol"}],"default_model":"auto"}'
              exit 0
            fi
            exit 1

            """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    @Test func zcodeHarvestReadsTheEmptyCatalogAsSignedOut() async throws {
        let server = ScriptedZCodeServer(answers: [
            "session/create": [
                "session": ["sessionId": "sess_harvest"],
                "settings": ["model": ["current": .null, "available": .array([])]],
            ],
            "session/close": ["closed": true],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) })
        do {
            _ = try await ZCodeDriver.harvest(rpc: rpc, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
            Issue.record("expected the empty catalog to read as signed out")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == VPErrorCode.providerNotLoggedIn)
        }
    }

    @Test func claudeHarvestReadsTheCatalogOfTheInitializeHandshake() async throws {
        // Shapes as claude 2.1.340 answers `initialize` (probed on the installed
        // CLI 2026-12-09): `default` is a real selectable value and carries the flag.
        let server = ScriptedClaudeServer(models: [
            ["value": "default", "resolvedModel": "minimax-cn/MiniMax-M3[1m]", "displayName": "Default (recommended)",
             "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]],
            ["value": "sonnet", "resolvedModel": "minimax-cn/MiniMax-M3[1m]", "displayName": "minimax-cn/MiniMax-M3[1m]",
             "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]],
            ["value": "claude-fable-5-1[1m]", "resolvedModel": "claude-fable-5-1", "displayName": "Fable",
             "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high"]],
        ])
        let connection = ClaudeConnection(input: server.toClient, writer: { server.receive($0) })
        let harvested = try await ClaudeDriver.harvestResult(connection: connection)
        let models = harvested.models
        #expect(models.map(\.id) == ["default", "sonnet", "claude-fable-5-1[1m]"])
        #expect(models.first { $0.isDefault }?.id == "default")
        #expect(models.first { $0.isDefault }?.efforts == ["default", "low", "medium", "high", "xhigh", "max"])
        #expect(models.last?.defaultEffort == "default")
        #expect(harvested.slashCommands == [
            SlashCommandInfo(name: "verify", description: "Verify a change", inputHint: nil, kind: .command),
        ])

        // The dance is exactly one initialize control request: no user frame ever.
        let sent = await server.waitForFrames(1)
        #expect(sent.count == 1)
        #expect(sent[0]["type"]?.string == "control_request")
        #expect(sent[0]["request"]?["subtype"]?.string == "initialize")
    }

    @Test func acpHarvestCapturesAvailableCommandsDuringAndAfterSessionNew() async throws {
        let server = ScriptedACPServer(
            answers: [
                "initialize": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]],
                "session/new": [
                    "sessionId": "session_cmd",
                    "configOptions": [
                        ["type": "select", "id": "model", "category": "model", "currentValue": "m1",
                         "options": [["value": "m1", "name": "M1"]]],
                    ],
                ],
            ],
            lateNotifications: [
                ("session/update", ["sessionId": "session_cmd", "update": [
                    "sessionUpdate": "available_commands_update",
                    "availableCommands": [
                        ["name": "goal", "description": "Run until done"],
                        ["name": "my-skill", "description": "Skill item", "_meta": ["scope": "bundled", "path": "/x/SKILL.md"]],
                    ],
                ]]),
            ]
        )
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) }, includeVersion: true)
        let harvested = try await ACPDriver.harvestResult(rpc: rpc, profile: .antigravity, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        #expect(harvested.models.map(\.id) == ["m1"])
        #expect(harvested.slashCommands == [
            SlashCommandInfo(name: "goal", description: "Run until done", kind: .command),
            SlashCommandInfo(name: "my-skill", description: "Skill item", kind: .skill),
        ])
    }

    @Test func zcodeHarvestCapturesSlashCommands() async throws {
        let provider = "7039641d-4a91-44d9-b22c-7f5565cbf8c5"
        let server = ScriptedZCodeServer(answers: [
            "session/create": [
                "session": ["sessionId": "sess_harvest"],
                "settings": ["model": ["current": ["providerId": .string(provider), "modelId": "glm-5.3"],
                                       "available": [["ref": ["providerId": .string(provider), "modelId": "glm-5.3"], "label": "glm-5.3"]]]],
                "slashCommands": [
                    ["name": "compact", "description": "Compact conversation", "inputHint": "/compact [notes]", "source": "builtin"],
                    ["name": "site-deploy", "description": "Deploy site", "inputHint": "/site-deploy", "source": "custom"],
                ],
            ],
            "session/close": ["closed": true],
        ])
        let rpc = JSONRPCConnection(input: server.toClient, writer: { server.receive($0) })
        let harvested = try await ZCodeDriver.harvestResult(rpc: rpc, workspace: "/tmp/harvest", instance: InstanceID("pin_x"))
        #expect(harvested.models.map(\.id) == ["\(provider)/glm-5.3"])
        #expect(harvested.slashCommands == [
            SlashCommandInfo(name: "compact", description: "Compact conversation", inputHint: "/compact [notes]", kind: .command),
            SlashCommandInfo(name: "site-deploy", description: "Deploy site", inputHint: "/site-deploy", kind: .skill),
        ])
    }
}

/// A synchronous scripted peer for the claude stream-json control shape:
/// answers control requests by subtype with a success control response.
final class ScriptedClaudeServer: Sendable {
    let toClient: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let answers: [String: JSONValue]
    let frames = OSAllocatedUnfairLock(initialState: [JSONValue]())

    init(models: [JSONValue]) {
        (toClient, output) = AsyncStream<Data>.makeStream()
        answers = ["initialize": [
            "models": .array(models),
            "commands": [["name": "verify", "description": "Verify a change", "argumentHint": "", "builtin": true]],
            "session_state": "idle",
        ]]
    }

    func receive(_ data: Data) -> Bool {
        guard let message = try? JSONValue.parse(Data(data.dropLast())) else { return false }
        frames.withLock { $0.append(message) }
        guard message["type"]?.string == "control_request", let id = message["request_id"]?.string,
              let subtype = message["request"]?["subtype"]?.string, let result = answers[subtype]
        else { return true }
        var line = try! JSONValue.object(["type": "control_response",
                                          "response": ["subtype": "success", "request_id": .string(id), "response": result]]).serialized()
        line.append(0x0A)
        output.yield(line)
        return true
    }

    func waitForFrames(_ count: Int) async -> [JSONValue] {
        for _ in 0..<200 {
            let all = frames.withLock { $0 }
            if all.count >= count { return all }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return frames.withLock { $0 }
    }
}

/// A synchronous scripted peer for the zcode wire shape: same contract as
/// ScriptedACPServer minus the JSON-RPC version member zcode omits.
final class ScriptedZCodeServer: Sendable {
    let toClient: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let answers: [String: JSONValue]
    let requests = OSAllocatedUnfairLock(initialState: [JSONValue]())

    init(answers: [String: JSONValue]) {
        (toClient, output) = AsyncStream<Data>.makeStream()
        self.answers = answers
    }

    func receive(_ data: Data) -> Bool {
        guard let message = try? JSONValue.parse(Data(data.dropLast())) else { return false }
        requests.withLock { $0.append(message) }
        if let method = message["method"]?.string, let id = message["id"], !id.isNull {
            // 0.18.4 echoes the chosen ref in settings.model.current. Tests
            // can override it to simulate a rejected or misrouted selection.
            let echo: JSONValue? = method == "session/setModel"
                ? ["settings": ["model": ["current": message["params"]?["model"] ?? .null]]] : nil
            guard let result = answers[method] ?? echo else { return true }
            var line = try! JSONValue.object(["id": id, "result": result]).serialized()
            line.append(0x0A)
            output.yield(line)
        }
        return true
    }

    func waitForRequests(_ count: Int) async -> [JSONValue] {
        for _ in 0..<200 {
            let all = requests.withLock { $0 }
            if all.count >= count { return all }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return requests.withLock { $0 }
    }
}
