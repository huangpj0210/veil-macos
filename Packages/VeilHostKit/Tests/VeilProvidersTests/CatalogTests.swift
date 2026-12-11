import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

/// Model lists come from the agents themselves (Codex `model/list`, ACP
/// `session/new`), never from Veil.
@Suite struct CatalogTests {
    @Test func acpAgentsPublishTheModelsOfTheirSession() throws {
        // `session/new` as Antigravity 1.5.3 answered it in the recorded session:
        // a legacy variant list plus the configuration options that supersede it.
        let url = try #require(Bundle.module.url(forResource: "Fixtures/antigravity-1.5.3-edit-and-verify", withExtension: "ndjson"))
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let reply = try #require(lines.lazy.compactMap { try? JSONValue.parse(Data($0.utf8)) }.first { $0["msg"]?["result"]?["models"] != nil })
        let result = reply["msg"]?["result"]
        var options: [String: JSONValue] = [:]
        ACPMapping.absorb(result?["configOptions"], into: &options)
        let catalog = ACPMapping.catalog(models: result?["models"], configOptions: options)
        #expect(catalog.map(\.id) == ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "claude-opus-5-5", "claude-sonnet-5-5"])
        #expect(catalog.first == ModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", isDefault: true,
                                          efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high"))
        #expect(catalog.filter(\.isDefault).count == 1)
        // The legacy list alone still names every variant, exactly as recorded.
        let legacy = ACPMapping.models(result?["models"])
        #expect(legacy.count == 17)
        #expect(legacy.contains { $0.id == "claude-sonnet-5-5-medium" && $0.displayName == "Claude Sonnet 5.5 (Medium)" })
        #expect(ACPMapping.models(nil).isEmpty)
    }

    @Test func codexSessionsPublishTheCatalogTheConnectionRead() async throws {
        let fake = FakeCodexServer(catalog: [["id": "gpt-5.6-luna", "model": "gpt-5.6-luna", "displayName": "GPT-5.6-Luna", "hidden": false, "isDefault": true,
                                              "supportedReasoningEfforts": [["reasoningEffort": "low", "description": ""]], "defaultReasoningEffort": "low"]])
        let server = CodexAppServer(rpc: JSONRPCConnection(input: fake.toClient, writer: { fake.receive($0) }), process: nil,
                                    instanceID: InstanceID("pin_x"), observer: nil)
        try await server.initialize()
        let session = try await server.openThread(SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: InstanceID("pin_x"),
                                                                workspacePath: "/w", selection: ModelSelection(instance: InstanceID("pin_x")),
                                                                runtimeMode: .supervised, environment: [:]))
        var events = session.events.makeAsyncIterator()
        #expect(await events.next() == SessionEvent(.sessionReady(nativeSessionID: "th-1")))
        #expect(await events.next() == SessionEvent(.modelsPublished([ModelInfo(id: "gpt-5.6-luna", displayName: "GPT-5.6-Luna", isDefault: true,
                                                                               efforts: ["low"], defaultEffort: "low")])))
        await session.close()
        fake.finish()
    }

    @Test func claudeKeepsTheDefaultEntryAsTheDefaultModel() throws {
        // Shapes matched against the `initialize` reply of the installed
        // 2.1.340 CLI: `default` is a real selectable value meaning "use the
        // configured default", so it stays in the catalog as the default model.
        let payload = try JSONValue.parse(Data(#"""
        [
          {"value": "default", "resolvedModel": "minimax-cn/MiniMax-M3[1m]", "displayName": "Default (recommended)",
           "description": "Use the default model", "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
          {"value": "sonnet", "resolvedModel": "minimax-cn/MiniMax-M3[1m]", "displayName": "minimax-cn/MiniMax-M3[1m]",
           "description": "Custom Sonnet model (1M context)", "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
          {"value": "claude-fable-5-1[1m]", "resolvedModel": "claude-fable-5-1", "displayName": "Fable",
           "description": "Fable 5.1", "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high"]}
        ]
        """#.utf8))
        let catalog = ClaudeMapping.models(payload)
        #expect(catalog.map(\.id) == ["default", "sonnet", "claude-fable-5-1[1m]"])
        #expect(catalog.first?.isDefault == true)
        #expect(catalog.filter(\.isDefault).count == 1)
        #expect(catalog.first?.defaultEffort == "default")
        #expect(ClaudeMapping.models(nil).isEmpty)
    }

    @Test func claudeEffortRequiresNativeSupportAndUsesTheCappedList() {
        let catalog = ClaudeMapping.models([
            ["value": "limited", "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "medium", "", "default"]],
            ["value": "disabled", "supportsEffort": false, "supportedEffortLevels": ["high"]],
            ["value": "missing", "supportedEffortLevels": ["max"]],
            ["value": "empty", "supportsEffort": true, "supportedEffortLevels": []],
        ])
        #expect(catalog.map(\.efforts) == [["default", "low", "medium"], [], [], []])
        #expect(catalog.map(\.defaultEffort) == ["default", nil, nil, nil])
    }

    @Test func kiroUsesExactListedIDsAndHonorsTheNativeDefaultAndLiveMetadata() {
        let catalog = KiroCatalog.models(["default_model": "claude-opus-5", "models": [
            ["model_id": "claude-opus-5"], ["model_id": "claude-opus-4.7"], ["model_id": "claude-sonnet-4.6"],
            ["model_id": "kimi-k3"], ["model_id": "claude-opus-5-unlisted"], ["model_id": "auto"],
        ]])
        #expect(catalog.map(\.defaultEffort) == [nil, "xhigh", "high", "max", nil, nil])
        #expect(catalog[0].isDefault && catalog[0].efforts.isEmpty)
        #expect(catalog[2].efforts == ["low", "medium", "high", "max"])
        #expect(catalog[3].efforts == ["low", "high", "max"])
        #expect(catalog[4].efforts.isEmpty)
        let live = ACPMapping.catalog(models: nil, configOptions: [
            "model": ["id": "model", "type": "select", "currentValue": "custom", "options": [
                ["value": "custom", "_meta": ["kiro": ["hasEffort": true, "effortLevels": ["low", "max"], "defaultEffortLevel": "low"]]],
                ["value": "claude-opus-4.7", "_meta": ["kiro": ["hasEffort": false, "effortLevels": ["max"]]]],
            ]],
        ], profile: .kiro)
        #expect(live.map(\.efforts) == [["low", "max"], []])
        #expect(live.map(\.defaultEffort) == ["low", nil])
        #expect(live.allSatisfy { $0.effortOptionsKnown })
    }
}
