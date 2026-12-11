import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

struct ZCodePlanTests {
    private let instance = InstanceID.make()
    private let model = "account:one/family/a"

    /// Public bundled data only. No login, session, or billable prompt.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZCODE_CATALOG_LIVE"] == "1"))
    func installedPlanLevelsMatchTheVerifiedCLIRelease() throws {
        let installation = try #require(ZCodeDriver.locate(override: nil))
        let catalog = try #require(installation.standaloneCatalog)
        for family in ["bigmodel", "zai"] {
            for name in ["GLM-5.3", "GLM-5.3-Flash", "GLM-5.4"] {
                let row = try #require(catalog.models.first { $0.promptLoginTarget == family && $0.id.hasSuffix("/" + name) })
                #expect(row.efforts == ["low", "high", "max"])
                #expect(row.defaultEffort == "max")
                for level in row.efforts {
                    let config = try JSONValue.parse(catalog.configuration(for: row.id, effort: level))
                    #expect(config["config"]?["defaultModelSelection"] == ZCodeMapping.modelRef(row.id, effort: level))
                }
            }
        }
    }

    private var manifest: JSONValue {
        let access: JSONValue = ["type": "zhipu-account", "mode": "individual-coding-plan", "accountType": "bigmodel"]
        let rules: [JSONValue] = [
            ["providerId": "account:one", "providerName": "BigModel Individual Coding Plan",
             "config": ["access": access, "builtinModelIds": ["family/a", "family/a", "disabled", ""]]],
            ["providerId": "account:two", "providerName": "Z.AI", "config": ["builtinModelIds": ["family/a"],
                "access": ["type": "zhipu-account", "mode": "individual-coding-plan", "accountType": "zai"]]],
            ["providerId": "team", "config": ["access": ["type": "zhipu-account", "mode": "team"], "builtinModelIds": ["team"]]],
            ["providerId": "hidden", "config": ["access": access, "visibility": "hidden", "builtinModelIds": ["hidden"]]],
            ["providerId": "internal", "config": ["access": access, "executionOnly": true, "builtinModelIds": ["internal"]]],
            ["providerId": "other", "config": ["access": ["type": "api-key"], "builtinModelIds": ["other"]]],
        ]
        return ["config": [
            "providerConfigRules": ["providerRules": .array(rules)],
            "modelConfigRules": ["builtinProviderModelRules": [
                ["providerId": "account:one", "modelId": "disabled", "config": ["enabled": false]],
            ]],
        ]]
    }

    @Test func manifestIsOnlyACandidateListAndOverridesExcludeFallbacks() throws {
        let catalog = ZCodePlanCatalog(manifest)
        #expect(catalog.targets == ["bigmodel": "BigModel", "zai": "Z.AI"])
        #expect(catalog.models.map(\.id) == [model, "account:two/family/a"])
        #expect(catalog.activated(in: [:]) == nil)
        #expect(catalog.merging([]).filter(\.isDefault).map(\.id) == [model])
        let native = ModelInfo(id: model, isDefault: true)
        let merged = catalog.merging([native])
        #expect(merged.count == 2)
        #expect(merged.filter(\.isDefault) == [native])
        let config = try #require(JSONValue.parse(catalog.configuration(for: model))["config"])
        #expect(config["defaultModelSelection"] == ["providerId": "account:one", "modelId": "family/a"])
        let other = try #require(config["modelConfigRules"]?["providerModelRules"]?.array)
        #expect(other.count == 6)
        #expect(other.allSatisfy { $0["config"] == ["enabled": false] })
        #expect(!other.contains { $0["providerId"] == "account:one" && $0["modelId"] == "family/a" })
        #expect(throws: ProviderFailure.self) { try catalog.configuration(for: "other/other") }
        #expect(throws: ProviderFailure.self) { try catalog.configuration(for: "account:one/disabled") }
        #expect(throws: ProviderFailure.self) { try catalog.configuration(for: model, effort: "high") }
        let first = try #require(catalog.models.first)
        #expect(first.sessionBinding == .perModelAndEffort)
        #expect(!first.supportsExternalMCP)
        #expect(!first.supportsInteractiveApproval)
        #expect(try JSONDecoder().decode([ModelInfo].self, from: JSONEncoder().encode(catalog.models)) == catalog.models)
    }

    @Test func planEffortsFollowManifestLayersAndArePassedOnlyInTheSelection() throws {
        let providers: [JSONValue] = ["bigmodel", "zai"].map { family in
            ["providerId": .string("account:" + family),
             "config": ["builtinModelIds": ["GLM-5.4", "GLM-5.3", "GLM-5.3-Flash", "other"],
                        "api": ["type": "messages", "baseUrl": .string("https://" + family + ".example:443/api/")],
                        "access": ["type": "zhipu-account", "mode": "individual-coding-plan", "accountType": .string(family)]]]
        }
        func values(_ levels: JSONValue) -> JSONValue { ["optionSpecs": ["reasoningLevel": ["values": levels]]] }
        let rules: JSONValue = [
            "modelRules": [
                ["modelMatch": "glm-.*", "config": values(["low", "high", "max"])],
                ["modelMatch": "GLM-5\\.3", "config": values(["one", "two"])],
            ],
            "modelApiRules": [
                ["modelMatch": "glm-5\\.3", "apiTypeMatch": "messages", "config": values(["slow", "fast"])],
                ["modelMatch": "glm-.*", "apiTypeMatch": "other", "config": values(["wrong"])],
                ["modelMatch": "glm-.*", "apiTypeMatch": "messages", "config": ["optionSpecs": ["reasoningLevel": ["map": "opaque"]]]],
            ],
            "providerSiteRules": [
                ["modelMatch": "glm-5\\.3", "baseUrlMatch": "https://zai\\.example/api", "config": values(["on", "off"])],
            ],
            "builtinProviderModelRules": [
                ["providerId": "account:bigmodel", "modelId": "GLM-5.3", "config": values(["a", "b"])],
            ],
        ]
        let catalog = ZCodePlanCatalog(["config": ["providerConfigRules": ["providerRules": .array(providers)],
                                                   "modelConfigRules": rules]])
        #expect(catalog.models.count == 8)
        for row in catalog.models {
            let expected: [String]
            if row.id.hasSuffix("/other") { expected = [] }
            else if row.id.hasSuffix("/GLM-5.3") { expected = row.promptLoginTarget == "zai" ? ["on", "off"] : ["a", "b"] }
            else { expected = ["low", "high", "max"] }
            #expect(row.efforts == expected)
            #expect(row.defaultEffort == expected.last)
            #expect(row.sessionBinding == .perModelAndEffort)
            for choice in [nil, ""] + expected.map(Optional.some) {
                let data = try catalog.configuration(for: row.id, effort: choice)
                let ref = try #require(JSONValue.parse(data)["config"]?["defaultModelSelection"])
                #expect(ref["options"]?["reasoningLevel"]?.string == (choice.flatMap { $0.isEmpty ? nil : $0 } ?? expected.last))
            }
            #expect(throws: ProviderFailure.self) { try catalog.configuration(for: row.id, effort: "unsupported") }
        }
    }

    @Test func promptSetsNativeModeAndCannotRunASetupCommand() throws {
        var turn = TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: " /logout")],
                             selection: ModelSelection(instance: instance, model: model), runtimeMode: .supervised)
        let args = try ZCodePromptSession.arguments(turn, resume: "sess_123", instructions: "first turn only")
        #expect(args.prefix(6) == ["--output-format", "stream-json", "--mode", "build", "--resume", "sess_123"])
        #expect(args.suffix(2) == ["--prompt", "<user_message>\n /logout\n</user_message>"])
        #expect(throws: ProviderFailure.self) { try ZCodePromptSession.arguments(turn, resume: "../other", instructions: nil) }
        turn.selection.options[VPSelectionOption.effort] = "max"
        #expect(try ZCodePromptSession.arguments(turn, resume: "sess_123", instructions: "first turn only") == args)
    }

    private func frame(_ type: String, _ payload: JSONValue = [:], sid: String = "sess_123") throws -> Data {
        try JSONValue.object(["type": .string(type), "payload": payload, "sessionId": .string(sid), "turnId": "turn_1"]).serialized()
    }

    @Test func promptChecksSessionAndBothPartsOfTheModelReference() throws {
        var stream = ZCodePromptStream(instance: instance, model: model, resume: "sess_123", effort: nil)
        for ref: JSONValue in [["providerId": "account:two", "modelId": "family/a"], ["providerId": "account:one", "modelId": "b"]] {
            let line = try frame("turn.started", ["intent": ["modelSelection": ref]])
            #expect(throws: ProviderFailure.self) { try stream.consume(line) }
        }
        let wrong = try frame("turn.started", sid: "sess_456")
        #expect(throws: ProviderFailure.self) { try stream.consume(wrong) }
        #expect(stream.nativeSessionID == nil)
    }

    @Test func promptRequiresTheSelectedEffortBeforeAcceptingEvents() throws {
        for resume in [nil, "sess_123"] {
            var stream = ZCodePromptStream(instance: instance, model: model, resume: resume, effort: "high")
            for actual in [nil, "low"] {
                let ref = ZCodeMapping.modelRef(model, effort: actual)
                let line = try frame("turn.started", ["intent": ["modelSelection": ref]])
                do {
                    _ = try stream.consume(line)
                    Issue.record("Unexpected effort accepted")
                } catch let failure as ProviderFailure {
                    #expect(failure.error.code == VPErrorCode.providerInvalidEffort)
                }
                #expect(stream.nativeSessionID == nil)
            }
            let ref = ZCodeMapping.modelRef(model, effort: "high")
            #expect(try stream.consume(frame("turn.started", ["intent": ["modelSelection": ref]])).count == 2)
        }
    }

    @Test func streamedTextAndCompletionAreReportedOnce() throws {
        var stream = ZCodePromptStream(instance: instance, model: model, resume: nil, effort: nil)
        let intent: JSONValue = ["modelSelection": ZCodeMapping.modelRef(model, effort: nil)]
        #expect(try stream.consume(frame("session.updated")).isEmpty)
        #expect(try stream.consume(frame("turn.started", ["intent": intent])).count == 2)
        let delta = try stream.consume(frame("model.streaming", ["kind": "text_delta", "delta": "hello", "assistantMessageId": "m"]))
        guard case .textDelta(_, .assistantMessage, "hello") = delta.first?.event else { Issue.record("missing text"); return }
        let part = try stream.consume(frame("part.upserted", ["part": ["type": "text", "messageId": "m", "text": "hello"]]))
        guard case .itemCompleted(let item) = part.first?.event else { Issue.record("missing item"); return }
        #expect(item.text == nil)
        #expect(try stream.consume(frame("turn.completed", ["resultType": "success"])).isEmpty)
        #expect(stream.finish(code: 0, needsLogin: false, interrupted: false) != .completed)
        #expect(try stream.consume(frame("result")).isEmpty)
        #expect(stream.finish(code: 0, needsLogin: false, interrupted: false) == .completed)
        #expect(stream.finish(code: 1, needsLogin: false, interrupted: false) != .completed)
        #expect(stream.finish(code: 1, needsLogin: false, interrupted: true) == .interrupted)
        let outcome = stream.finish(code: 1, needsLogin: true, interrupted: false)
        guard case let .failed(error) = outcome else { Issue.record("missing login error"); return }
        #expect(error.code == VPErrorCode.providerNotLoggedIn)
    }
}
