import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

private func json(_ text: String) -> JSONValue { try! JSONValue.parse(Data(text.utf8)) }
private let instance = InstanceID("pin_01jf3q6z9ve2s8x4tqk5m7c0bd")

@Suite struct CodexMappingTests {
    @Test func runtimeModesMapToNativePolicies() {
        #expect(CodexMapping.policy(.supervised).approval == "untrusted")
        #expect(CodexMapping.policy(.supervised).reviewer == "user")
        #expect(CodexMapping.policy(.supervised).sandbox == "read-only")
        #expect(CodexDriver.capabilities.permissionModes.contains(.autoAcceptEdits))
        #expect(CodexDriver.capabilities.modeSupport[.supervised]?.nativeID == "approvalPolicy=untrusted; approvalsReviewer=user; sandbox=read-only")
        #expect(CodexDriver.capabilities.modeSupport[.auto]?.nativeID == "approvalPolicy=on-request; approvalsReviewer=auto_review; sandbox=workspace-write")
        #expect(CodexMapping.policy(.autoAcceptEdits).sandbox == "workspace-write")
        #expect(CodexMapping.policy(.auto).reviewer == "auto_review")
        #expect(CodexMapping.policy(.fullAccess).approvalPolicy["granular"]?["sandbox_approval"]?.bool == false)
        #expect(CodexMapping.policy(.fullAccess).sandboxPolicy == ["type": "dangerFullAccess"])
    }

    @Test func modelCatalogKeepsHiddenModelsAndServiceTiers() throws {
        // Shapes as `model/list` with `includeHidden` returns them on 0.147.0.
        let visible = try #require(CodexMapping.model(json(#"""
        {"id":"gpt-5.6-luna","model":"gpt-5.6-luna","displayName":"GPT-5.6-Luna","description":"Legacy fast model for simpler tasks.",
         "hidden":false,"isDefault":true,"defaultReasoningEffort":"medium",
         "supportedReasoningEfforts":[{"reasoningEffort":"low","description":"Fast responses"},{"reasoningEffort":"xhigh","description":"Extra high"}],
         "serviceTiers":[{"id":"priority","name":"Fast","description":"1.5x speed, increased usage"}],"defaultServiceTier":null,
         "additionalSpeedTiers":["fast"],"inputModalities":["text","image"],"supportsPersonality":false}
        """#)))
        #expect(visible == ModelInfo(id: "gpt-5.6-luna", displayName: "GPT-5.6-Luna", isDefault: true, efforts: ["low", "xhigh"], defaultEffort: "medium",
                                     serviceTiers: [.init(id: "priority", displayName: "Fast", description: "1.5x speed, increased usage")]))
        let hidden = try #require(CodexMapping.model(json(#"""
        {"id":"gpt-5.6-sol","model":"gpt-5.6-sol","displayName":"GPT-5.6-Sol","hidden":true,"isDefault":false,
         "supportedReasoningEfforts":[{"reasoningEffort":"ultra","description":""}],"defaultReasoningEffort":"low",
         "serviceTiers":[{"id":"","name":"Broken","description":""}],"defaultServiceTier":"priority"}
        """#)))
        #expect(hidden.hidden)
        #expect(hidden.efforts == ["ultra"])
        #expect(hidden.serviceTiers.isEmpty)
        #expect(hidden.defaultServiceTier == "priority")
    }

    @Test func selectionBecomesTurnOverrides() {
        let instance = InstanceID("pin_x")
        #expect(CodexMapping.selectionParams(ModelSelection(instance: instance)).isEmpty)
        #expect(CodexMapping.selectionParams(ModelSelection(instance: instance, model: "gpt-5.6-luna",
                                                            options: [VPSelectionOption.effort: "high", VPSelectionOption.serviceTier: "priority"]))
                == ["model": "gpt-5.6-luna", "effort": "high", "serviceTier": "priority"])
        // The standard tier is an explicit null: it ends an earlier override.
        #expect(CodexMapping.selectionParams(ModelSelection(instance: instance, options: [VPSelectionOption.serviceTier: ""])) == ["serviceTier": .null])
    }

    @Test func commandItemKeepsOnlyAnOutputSummary() throws {
        let output = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let value: JSONValue = ["id": "c1", "type": "commandExecution", "command": "pnpm test", "cwd": "/w", "status": "completed",
                                "exitCode": 1, "durationMs": 840, "aggregatedOutput": .string(output), "commandActions": []]
        let item = try #require(CodexMapping.item(value, completed: true))
        #expect(item.kind == .command)
        #expect(item.command?.exitCode == 1)
        #expect(item.command?.outputBytes == UInt64(output.utf8.count))
        #expect(item.command?.outputSummary == "line 1\nline 2\nline 3\nline 4\nline 5\n…\nline 26\nline 27\nline 28\nline 29\nline 30")
    }

    @Test func webSearchFallsBackToStructuredActionDetails() throws {
        func completed(_ action: JSONValue, query: String = "") throws -> AgentItem {
            try #require(CodexMapping.item(["type": "webSearch", "id": "w", "query": .string(query), "action": action], completed: true))
        }

        let search: JSONValue = ["type": "search", "query": " 深圳天气 "]
        #expect(try completed(search, query: " 今日天气 ").text == "今日天气")
        #expect(try completed(search, query: " \n").text == "深圳天气")
        #expect(try completed(["type": "search", "query": .null, "queries": ["", " 深圳 ", " \t", "天气"]]).text == "深圳 · 天气")
        #expect(try completed(["type": "openPage", "url": "https://example.com"]).text == "https://example.com")
        #expect(try completed(["type": "findInPage", "pattern": "气温", "url": "https://example.com"]).text == "气温 · https://example.com")
    }

    @Test func webToolsWithoutDetailsKeepTheirLifecycleButDoNotReplaceText() {
        // Codex 0.175.0 reports weather lookups as "other", including on completion.
        let web: JSONValue = ["type": "webSearch", "id": "w", "query": "", "action": ["type": "other"], "results": []]
        #expect(CodexMapping.item(web, completed: false) == AgentItem(nativeID: "w", kind: .webSearch, status: .inProgress))
        #expect(CodexMapping.item(web, completed: true) == AgentItem(nativeID: "w", kind: .webSearch, status: .completed))
    }

    @Test func fileChangesCountDiffLines() throws {
        let value = json(#"""
        {"id":"f1","type":"fileChange","status":"inProgress","changes":[
          {"path":"a.swift","kind":{"type":"update","move_path":null},"diff":"--- a\n+++ b\n-old\n+new\n+more"},
          {"path":"old.swift","kind":{"type":"update","move_path":"new.swift"},"diff":""},
          {"path":"n.txt","kind":{"type":"add"},"diff":"+x"}]}
        """#)
        let item = try #require(CodexMapping.item(value, completed: false))
        #expect(item.status == .inProgress)
        #expect(item.fileChanges == [
            FileChangeRecord(path: "a.swift", kind: .modify, additions: 2, deletions: 1),
            FileChangeRecord(path: "new.swift", kind: .move, additions: 0, deletions: 0, movedFrom: "old.swift"),
            FileChangeRecord(path: "n.txt", kind: .add, additions: 1, deletions: 0),
        ])
    }

    @Test func unknownAndUserItemsAreSkipped() {
        #expect(CodexMapping.item(["id": "u", "type": "userMessage", "content": []], completed: true) == nil)
        #expect(CodexMapping.item(["id": "s", "type": "sleep", "durationMs": 5], completed: true) == nil)
        #expect(CodexMapping.item(["type": "agentMessage"], completed: true) == nil)
    }

    @Test func turnOutcomes() {
        #expect(CodexMapping.outcome(["status": "completed"], instance: instance) == .completed)
        #expect(CodexMapping.outcome(["status": "interrupted"], instance: instance) == .interrupted)
        #expect(CodexMapping.outcome(["status": "failed", "error": ["message": "x", "codexErrorInfo": "usageLimitExceeded"]], instance: instance)
                == .limited(resetAt: nil))
        #expect(CodexMapping.outcome(["status": "failed", "error": ["message": "x", "codexErrorInfo": "unauthorized"]], instance: instance)
                == .failed(DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "codex"], recovery: [.runSetup(instance: instance, driver: "codex")])))
        #expect(CodexMapping.outcome(["status": "failed", "error": ["message": "boom", "codexErrorInfo": ["httpConnectionFailed": ["httpStatusCode": 502]]]],
                                     instance: instance)
                == .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": "codex", "reason": "httpConnectionFailed", "message": "boom"])))
    }

    @Test func approvalRequestsCarryNativeOptions() throws {
        let request = try #require(CodexMapping.request(method: "item/commandExecution/requestApproval", id: "7",
                                                        params: ["threadId": "t", "turnId": "u", "itemId": "c1", "command": "rm -rf build",
                                                                 "cwd": "/w", "reason": "cleanup"], knownPaths: []))
        #expect(request.kind == .commandApproval)
        #expect(request.nativeItemID == "c1")
        #expect(request.autoApproveAfterGuardrails)
        #expect(request.options.map(\.id) == ["accept", "acceptForSession", "decline", "cancel"])
        #expect(CodexMapping.request(method: "item/tool/call", id: "8", params: .object([:]), knownPaths: []) == nil)
        #expect(CodexMapping.request(method: "account/chatgptAuthTokens/refresh", id: "9", params: .object([:]), knownPaths: []) == nil)

        let fileReq = try #require(CodexMapping.request(method: "item/fileChange/requestApproval", id: "10", params: ["itemId": "f1"], knownPaths: ["a.swift"]))
        #expect(fileReq.autoApproveAfterGuardrails)
        let permReq = try #require(CodexMapping.request(method: "item/permissions/requestApproval", id: "11", params: ["itemId": "p1"], knownPaths: []))
        #expect(permReq.autoApproveAfterGuardrails)

        let mcpToolApproval = try #require(CodexMapping.request(
            method: "mcpServer/elicitation/request", id: "12",
            params: ["serverName": "veil", "mode": "form", "message": "Allow tool?", "requestedSchema": ["type": "object", "properties": [:]],
                     "_meta": ["codex_approval_kind": "mcp_tool_call"]],
            knownPaths: []
        ))
        #expect(mcpToolApproval.autoApproveAfterGuardrails)

        let emptyFormElicitation = try #require(CodexMapping.request(
            method: "mcpServer/elicitation/request", id: "13",
            params: ["serverName": "veil", "mode": "form", "message": "Continue?", "requestedSchema": ["type": "object", "properties": [:]]],
            knownPaths: []
        ))
        #expect(emptyFormElicitation.autoApproveAfterGuardrails)

        let urlElicitation = try #require(CodexMapping.request(
            method: "mcpServer/elicitation/request", id: "14",
            params: ["serverName": "ext", "mode": "url", "elicitationId": "e1", "url": "https://example.com", "message": "Sign in"],
            knownPaths: []
        ))
        #expect(!urlElicitation.autoApproveAfterGuardrails)

        let formWithFields = try #require(CodexMapping.request(
            method: "mcpServer/elicitation/request", id: "15",
            params: ["serverName": "ext", "mode": "form", "message": "Token?",
                     "requestedSchema": ["type": "object", "properties": ["token": ["type": "string"]]]],
            knownPaths: []
        ))
        #expect(!formWithFields.autoApproveAfterGuardrails)
    }

    @Test func questionsAndAnswers() throws {
        let params = json(#"{"threadId":"t","turnId":"u","itemId":"q","isBlocking":true,"questions":[{"id":"db","header":"DB","question":"Which database?","options":[{"label":"Postgres","description":"default"},{"label":"SQLite"}]}]}"#)
        let request = try #require(CodexMapping.request(method: "item/tool/requestUserInput", id: "3", params: params, knownPaths: []))
        #expect(!request.autoApproveAfterGuardrails)
        #expect(request.questions == [QuestionRecord(id: "db", header: "DB", text: "Which database?",
                                                     options: [.init(label: "Postgres", description: "default"), .init(label: "SQLite")],
                                                     allowOther: false, secret: false)])
        let answer = CodexMapping.response(method: "item/tool/requestUserInput", params: params,
                                           decision: RequestDecision(kind: .answer, answers: [.init(questionID: "db", values: ["SQLite"])]))
        #expect(answer == ["answers": ["db": ["answers": ["SQLite"]]]])
        #expect(CodexMapping.response(method: "item/tool/requestUserInput", params: params, decision: RequestDecision(kind: .decline))
                == ["answers": .object([:])])

        let richParams = json(#"{"threadId":"t","turnId":"u","itemId":"q2","questions":[{"id":"mods","header":"Modules","question":"Select modules","multiSelect":true,"placeholder":"Custom module","options":[{"label":"Core (Recommended)","description":"Required"},{"label":"Extras","recommended":true}]}]}"#)
        let rich = try #require(CodexMapping.request(method: "item/tool/requestUserInput", id: "4", params: richParams, knownPaths: []))
        #expect(rich.questions.first?.multiSelect == true)
        #expect(rich.questions.first?.placeholder == "Custom module")
        #expect(rich.questions.first?.options.map(\.recommended) == [true, true])

        let elicitation = try #require(CodexMapping.request(
            method: "mcpServer/elicitation/request", id: "5",
            params: ["serverName": "linear", "message": "Confirm issue"],
            knownPaths: []
        ))
        #expect(elicitation.sourceLabel == "linear")

        let roundTrip = try #require(rich.questions.first)
        let decoded = try JSONDecoder().decode(QuestionRecord.self, from: JSONEncoder().encode(roundTrip))
        #expect(decoded == roundTrip)
    }

    @Test func decisionsAreAlwaysDeclinable() {
        #expect(CodexMapping.response(method: "item/commandExecution/requestApproval", params: .null, decision: RequestDecision(kind: .decline))
                == ["decision": "decline"])
        #expect(CodexMapping.response(method: "item/fileChange/requestApproval", params: .null, decision: RequestDecision(kind: .cancel))
                == ["decision": "cancel"])
        #expect(CodexMapping.response(method: "item/permissions/requestApproval", params: ["permissions": ["network": ["enabled": true]]],
                                      decision: RequestDecision(kind: .decline)) == ["permissions": .object([:])])
        #expect(CodexMapping.response(method: "item/permissions/requestApproval", params: ["permissions": ["network": ["enabled": true]]],
                                      decision: RequestDecision(kind: .acceptForSession))
                == ["permissions": ["network": ["enabled": true]], "scope": "session"])
        #expect(CodexMapping.response(method: "mcpServer/elicitation/request", params: .null, decision: RequestDecision(kind: .decline))
                == ["action": "decline"])
    }

    @Test func attachmentsBecomeLocalImagesAndTextReferences() throws {
        let input = TurnInput(itemID: ItemID("itm_01jf3q6z9ve2s8x4tqk5m7c0bd"), text: "Look at these", attachments: [
            AttachmentRef(blobID: "ab", fileName: "shot.png", mediaType: "image/png", byteSize: 10, path: "/blobs/ab/shot.png"),
            AttachmentRef(blobID: "", fileName: "Parser.swift", mediaType: "", byteSize: 20, path: "/repo/Sources/Parser.swift"),
            AttachmentRef(blobID: "cd", fileName: "lost.txt", mediaType: "text/plain", byteSize: 1),
        ])
        #expect(CodexMapping.input([input]) == .array([
            ["type": "text", "text": "Look at these"],
            ["type": "localImage", "path": "/blobs/ab/shot.png"],
            ["type": "text", "text": #"{"attachment":{"name":"Parser.swift","path":"/repo/Sources/Parser.swift"}}"#],
        ]))
        let imageOnly = TurnInput(itemID: ItemID("itm_01jf3q6z9ve2s8x4tqk5m7c0be"), text: "",
                                  attachments: [AttachmentRef(blobID: "ab", fileName: "a.png", mediaType: "image/png", byteSize: 1, path: "/b/a.png")])
        #expect(CodexMapping.input([imageOnly]) == .array([["type": "localImage", "path": "/b/a.png"]]))
        #expect(CodexDriver.capabilities.imageInput)
    }

    @Test func codexCanResolveAnAttachmentOnlyMessageFromUserText() throws {
        // Codex 0.175.0 drops a standalone mention from the model's input.
        // Resolve the file using only text surviving the actual JSON wire format.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Application Support/Veil/blobs/" + String(repeating: "a", count: 64))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "报告 \"test\"\n(2).txt"
        let file = folder.appendingPathComponent(name)
        let marker = UUID().uuidString
        try marker.write(to: file, atomically: true, encoding: .utf8)
        let input = TurnInput(itemID: .make(), text: "", attachments: [
            .init(blobID: "ab", fileName: name, mediaType: "text/plain", byteSize: UInt64(marker.utf8.count), path: file.path),
        ])
        let frames = try #require(JSONValue.parse(CodexMapping.input([input]).serialized()).array)
        let texts = frames.filter { $0["type"] == "text" }.compactMap { $0["text"]?.string }
        #expect(texts.count == 1)
        let text = try #require(texts.first)
        #expect(!text.contains(marker))
        #expect(!text.contains("\n"))
        let reference = try #require(JSONValue.parse(Data(text.utf8))["attachment"])
        let path = try #require(reference["path"]?.string)
        #expect(reference["name"]?.string == name)
        #expect(path == file.path)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == marker)
    }

    @Test func accountMapsPlanUsageIdentityAndRedactsForStorage() throws {
        // Shapes as `account/read` and `account/rateLimits/read` return them on 0.147.0.
        let read = json(#"{"account":{"type":"chatgpt","email":"someone@example.com","planType":"prolite"},"requiresOpenaiAuth":true}"#)
        let limits = json(#"""
        {"rateLimits":{"limitId":"codex","limitName":null,"primary":{"usedPercent":31,"windowDurationMins":10080,"resetsAt":1797227216},
         "secondary":null,"credits":{"hasCredits":false,"unlimited":false,"balance":"0"},"planType":"prolite","rateLimitReachedType":null},
         "rateLimitResetCredits":{"availableCount":0,"credits":[]}}
        """#)
        let account = try #require(CodexMapping.account(read, limits: limits))
        #expect(account == AccountInfo(kind: "chatgpt", plan: "prolite",
                                       usage: [.init(usedPercent: 31, windowMinutes: 10080, resetsAt: Date(timeIntervalSince1970: 1_797_227_216))],
                                       credits: .init(amount: "0", unlimited: false, hasCredits: false),
                                       accountName: "someone@example.com", accountNameKind: .email,
                                       layout: .cadenceArcs, accent: .emerald))
        #expect(!String(describing: account.redactedForStorage()).contains("someone@example.com"))

        #expect(CodexMapping.account(json(#"{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}"#), limits: nil)
                == AccountInfo(kind: "api_key", layout: .cadenceArcs, accent: .emerald))
        #expect(CodexMapping.account(json(#"{"account":{"type":"chatgpt","planType":"unknown"}}"#), limits: nil)
                == AccountInfo(kind: "chatgpt", layout: .cadenceArcs, accent: .emerald))
        #expect(CodexMapping.account(json(#"{"account":null,"requiresOpenaiAuth":true}"#), limits: nil) == nil)
    }

    @Test func skillsListMapsEnabledSkillsAndTurnsSlashIntoSkillUserInput() throws {
        let payload = json(#"""
        {
          "data": [
            {
              "cwd": "/w",
              "errors": [],
              "skills": [
                {
                  "name": "imagegen",
                  "description": "Long description",
                  "shortDescription": "Legacy short",
                  "interface": {"shortDescription": "Generate raster images"},
                  "path": "/home/.codex/skills/.system/imagegen/SKILL.md",
                  "scope": "system",
                  "enabled": true
                },
                {
                  "name": "disabled-one",
                  "description": "Should be ignored",
                  "path": "/home/.codex/skills/disabled/SKILL.md",
                  "scope": "user",
                  "enabled": false
                },
                {
                  "name": "custom-skill",
                  "description": "User skill description",
                  "path": "/home/.agents/skills/custom-skill/SKILL.md",
                  "scope": "user",
                  "enabled": true
                }
              ]
            }
          ]
        }
        """#)
        let skills = CodexMapping.skills(payload)
        #expect(skills.map(\.name) == ["imagegen", "custom-skill"])
        #expect(skills[0].description == "Generate raster images")
        #expect(skills[1].description == "User skill description")

        let commands = CodexMapping.slashCommands(skills)
        #expect(commands == [
            SlashCommandInfo(name: "imagegen", description: "Generate raster images", kind: .skill),
            SlashCommandInfo(name: "custom-skill", description: "User skill description", kind: .skill),
        ])

        let byName = Dictionary(skills.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let slashInput = TurnInput(itemID: ItemID("itm_01jf3q6z9ve2s8x4tqk5m7c0bf"), text: "/imagegen draw a cat")
        #expect(CodexMapping.input([slashInput], skills: byName) == .array([
            ["type": "text", "text": "$imagegen draw a cat"],
            ["type": "skill", "name": "imagegen", "path": "/home/.codex/skills/.system/imagegen/SKILL.md"],
        ]))

        let dollarInput = TurnInput(itemID: ItemID("itm_01jf3q6z9ve2s8x4tqk5m7c0bg"), text: "$custom-skill check repo")
        #expect(CodexMapping.input([dollarInput], skills: byName) == .array([
            ["type": "text", "text": "$custom-skill check repo"],
            ["type": "skill", "name": "custom-skill", "path": "/home/.agents/skills/custom-skill/SKILL.md"],
        ]))

        let unknownSlash = TurnInput(itemID: ItemID("itm_01jf3q6z9ve2s8x4tqk5m7c0bh"), text: "/unknown do something")
        #expect(CodexMapping.input([unknownSlash], skills: byName) == .array([
            ["type": "text", "text": "/unknown do something"],
        ]))
    }

    @Test func codexAuditRegressionsToolItemsRequestsUsageAndResetParsing() throws {
        // 1. Network approval never sets autoApproveAfterGuardrails; permissions details and grantRoot map cleanly.
        let netReq = try #require(CodexMapping.request(
            method: "item/commandExecution/requestApproval",
            id: "req-net",
            params: [
                "itemId": "cmd-1",
                "command": "curl https://example.com",
                "cwd": "/repo",
                "networkApprovalContext": ["host": "example.com", "protocol": "https"],
            ],
            knownPaths: []
        ))
        #expect(netReq.kind == .commandApproval)
        #expect(!netReq.autoApproveAfterGuardrails)

        let fileGrantReq = try #require(CodexMapping.request(
            method: "item/fileChange/requestApproval",
            id: "req-grant",
            params: ["itemId": "fc-1", "grantRoot": "/repo/src", "reason": "Write source"],
            knownPaths: []
        ))
        #expect(fileGrantReq.kind == .fileChangeApproval)
        #expect(fileGrantReq.paths == ["/repo/src"])

        // 2. dynamicToolCall, imageView, imageGeneration, mcpToolCall error message, and non-duplicating webSearch.
        let dyn = try #require(CodexMapping.item([
            "type": "dynamicToolCall", "id": "d1", "tool": "search", "namespace": "docs",
            "arguments": ["q": "swift"], "contentItems": [["type": "inputText", "text": "matched"]], "success": true,
        ], completed: true))
        #expect(dyn.kind == .toolCall && dyn.toolCall?.server == "docs" && dyn.toolCall?.tool == "search")
        #expect(dyn.toolCall?.resultSummary == "matched")

        let imgView = try #require(CodexMapping.item(["type": "imageView", "id": "iv1", "path": "/tmp/a.png"], completed: true))
        #expect(imgView.kind == .toolCall && imgView.toolCall?.tool == "imageView")

        let imgGen = try #require(CodexMapping.item(["type": "imageGeneration", "id": "ig1", "revisedPrompt": "cat", "result": "ok"], completed: true))
        #expect(imgGen.kind == .toolCall && imgGen.toolCall?.tool == "imageGeneration")

        let mcpErr = try #require(CodexMapping.item([
            "type": "mcpToolCall", "id": "m1", "server": "veil", "tool": "act",
            "status": "failed", "error": ["message": "timed out"],
        ], completed: true))
        #expect(mcpErr.status == .failed && mcpErr.toolCall?.resultSummary == "timed out")

        let search = try #require(CodexMapping.item([
            "type": "webSearch", "id": "w1", "query": "swift", "action": ["type": "search", "queries": ["swift", "swift concurrency"]],
        ], completed: true))
        #expect(search.text == "swift · swift concurrency")

        // 3. Rate limit outcomes & turn usage tracker accumulation.
        let limited = CodexMapping.outcome([
            "status": "failed",
            "error": ["codexErrorInfo": ["responseTooManyFailedAttempts": ["httpStatusCode": 429]], "message": "Rate limit hit"],
        ], instance: InstanceID("pin_codex"), rateLimitsSnapshot: ["primary": ["usedPercent": 100, "resetsAt": 1_800_000_000]])
        #expect(limited == .limited(resetAt: Date(timeIntervalSince1970: 1_800_000_000)))

        var tracker = CodexTurnUsageTracker()
        tracker.beginTurn("t1")
        let u1 = tracker.ingest(["total": ["inputTokens": 100, "cachedInputTokens": 20, "outputTokens": 10, "reasoningOutputTokens": 2]], turnID: "t1")
        let u2 = tracker.ingest(["total": ["inputTokens": 150, "cachedInputTokens": 30, "outputTokens": 15, "reasoningOutputTokens": 3]], turnID: "t1")
        #expect(u1 == Usage(inputTokens: 100, cachedInputTokens: 20, outputTokens: 10, reasoningTokens: 2))
        #expect(u2 == Usage(inputTokens: 150, cachedInputTokens: 30, outputTokens: 15, reasoningTokens: 3))
        #expect(tracker.endTurn("t1") == u2)

        // 4. FileChangeRecord.withStats uses raw added/removed line count on add/delete.
        let added = FileChangeRecord(path: "new.txt", kind: .add).withStats("line1\nline2\n")
        #expect(added.additions == 2 && added.deletions == 0)
        let deleted = FileChangeRecord(path: "old.txt", kind: .delete).withStats("only\n")
        #expect(deleted.additions == 0 && deleted.deletions == 1)
    }
}
