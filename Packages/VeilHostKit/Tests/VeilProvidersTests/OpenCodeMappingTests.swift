import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct OpenCodeMappingTests {
    @Test func permissionRulesRespectModesAndEnvProtection() {
        let supervised = OpenCodeMapping.permissionRules(for: .supervised)
        #expect(supervised.first == ["permission": "*", "pattern": "*", "action": "deny"])
        #expect(supervised.contains(["permission": "read", "pattern": "*.env", "action": "ask"]))
        #expect(supervised.contains(["permission": "read", "pattern": "*.env.*", "action": "ask"]))
        #expect(supervised.contains(["permission": "read", "pattern": "*.env.example", "action": "allow"]))
        #expect(!supervised.contains(["permission": "edit", "pattern": "*", "action": "allow"]))

        let autoEdits = OpenCodeMapping.permissionRules(for: .autoAcceptEdits)
        #expect(autoEdits.last == ["permission": "edit", "pattern": "*", "action": "allow"])

        let fullAccess = OpenCodeMapping.permissionRules(for: .fullAccess)
        #expect(fullAccess == [
            ["permission": "*", "pattern": "*", "action": "allow"],
            ["permission": "external_directory", "pattern": "*", "action": "allow"],
        ])
    }

    @Test func permissionRequestAndReplySupportDeclineFeedback() throws {
        let bashAsked: JSONValue = [
            "id": "per_123",
            "sessionID": "ses_1",
            "permission": "bash",
            "patterns": ["ls -la"],
            "metadata": ["command": "ls -la"],
            "tool": ["messageID": "msg_1", "callID": "call_1"],
        ]
        let req = try #require(OpenCodeMapping.permissionRequest(from: bashAsked, toolName: "bash"))
        #expect(req.kind == .commandApproval)
        #expect(req.command == "ls -la")
        #expect(req.nativeItemID == "call_1")
        #expect(req.options.map(\.id) == ["once", "always", "reject"])

        let editAsked: JSONValue = [
            "id": "per_124",
            "sessionID": "ses_1",
            "permission": "edit",
            "patterns": ["Sources/App.swift"],
            "metadata": ["filepath": "Sources/App.swift"],
        ]
        let editReq = try #require(OpenCodeMapping.permissionRequest(from: editAsked, toolName: "edit"))
        #expect(editReq.kind == .fileChangeApproval)
        #expect(editReq.paths == ["Sources/App.swift"])

        let replyAccept = OpenCodeMapping.permissionReply(decision: RequestDecision(kind: .accept))
        #expect(replyAccept == ["reply": "once"])

        let replySession = OpenCodeMapping.permissionReply(decision: RequestDecision(kind: .acceptForSession))
        #expect(replySession == ["reply": "always"])

        let replyDecline = OpenCodeMapping.permissionReply(
            decision: RequestDecision(kind: .decline, feedback: "Use git status instead")
        )
        #expect(replyDecline == ["reply": "reject", "message": "Use git status instead"])
    }

    @Test func modelCatalogMarksLegacyAndInfersDefaults() throws {
        let providerJSON: JSONValue = [
            "connected": ["opencode", "anthropic"],
            "default": ["opencode": "new-coder", "anthropic": "claude-sonnet-4-6"],
            "all": [
                [
                    "id": "opencode",
                    "name": "OpenCode",
                    "models": [
                        "old-coder": [
                            "id": "old-coder",
                            "name": "Coder 1.0",
                            "family": "coder",
                            "release_date": "2026-01-01",
                            "cost": ["input": 1, "output": 2],
                            "limit": ["context": 128_000, "input": 100_000],
                            "variants": ["high": [:], "low": [:], "medium": [:]],
                        ],
                        "new-coder": [
                            "id": "new-coder",
                            "name": "Coder 2.0",
                            "family": "coder",
                            "release_date": "2026-06-01",
                            "cost": ["input": 1, "output": 2],
                            "limit": ["context": 200_000],
                            "variants": ["high": [:], "low": [:], "medium": [:]],
                        ],
                        "deprecated-x": [
                            "id": "deprecated-x",
                            "name": "Deprecated X",
                            "status": "deprecated",
                            "release_date": "2026-07-01",
                            "variants": [:],
                        ],
                    ],
                ],
                [
                    "id": "unconnected",
                    "name": "Unconnected",
                    "models": [
                        "hidden-model": ["id": "hidden-model", "name": "Hidden", "variants": [:]]
                    ],
                ],
            ],
        ]

        let mapped = OpenCodeMapping.models(from: providerJSON)
        #expect(mapped.models.count == 3)
        let newCoder = try #require(mapped.models.first { $0.id == "opencode/new-coder" })
        #expect(newCoder.isDefault)
        #expect(!newCoder.hidden)
        #expect(newCoder.efforts == ["low", "medium", "high"])
        #expect(newCoder.defaultEffort == "medium")
        #expect(mapped.contextWindows["opencode/new-coder"] == 200_000)
        #expect(mapped.contextWindows["opencode/old-coder"] == 100_000)

        let oldCoder = try #require(mapped.models.first { $0.id == "opencode/old-coder" })
        #expect(oldCoder.hidden)

        let deprecated = try #require(mapped.models.first { $0.id == "opencode/deprecated-x" })
        #expect(deprecated.hidden)
    }

    @Test func toolProjectionHandlesBashExitCodeReadEnvelopeAndApplyPatch() throws {
        let bashFailed: JSONValue = [
            "callID": "call_b1",
            "tool": "bash",
            "state": [
                "status": "completed",
                "input": ["command": "false"],
                "output": "failed\n",
                "metadata": ["exit": 1],
                "time": ["start": 100, "end": 250],
            ],
        ]
        let bashItem = try #require(OpenCodeMapping.toolItem(part: bashFailed, cwd: "/tmp/w"))
        #expect(bashItem.kind == .command)
        #expect(bashItem.status == .failed)
        #expect(bashItem.command?.exitCode == 1)
        #expect(bashItem.command?.durationMillis == 150)

        let readPart: JSONValue = [
            "callID": "call_r1",
            "tool": "read",
            "state": [
                "status": "completed",
                "input": ["filePath": "a.swift"],
                "output": "<path>a.swift</path>\n<type>file</type>\n<content>\n1: hello\n</content>",
            ],
        ]
        let readItem = try #require(OpenCodeMapping.toolItem(part: readPart, cwd: "/tmp/w"))
        #expect(readItem.kind == .toolCall)
        #expect(readItem.toolCall?.resultSummary == "1: hello")

        let patchPart: JSONValue = [
            "callID": "call_p1",
            "tool": "apply_patch",
            "state": [
                "status": "completed",
                "input": ["patchText": "..."],
                "metadata": [
                    "files": [
                        ["type": "add", "filePath": "new.txt"],
                        ["type": "move", "filePath": "old.txt", "movePath": "moved.txt"],
                    ],
                ],
            ],
        ]
        let patchItem = try #require(OpenCodeMapping.toolItem(part: patchPart, cwd: "/tmp/w"))
        #expect(patchItem.kind == .fileChange)
        #expect(patchItem.fileChanges?.count == 2)
        #expect(patchItem.fileChanges?[0].kind == .add)
        #expect(patchItem.fileChanges?[1].kind == .move)
        #expect(patchItem.fileChanges?[1].path == "moved.txt")
        #expect(patchItem.fileChanges?[1].movedFrom == "old.txt")

        let mcpPart: JSONValue = [
            "callID": "call_m1",
            "tool": "veil_browser_open",
            "state": ["status": "completed", "input": ["url": "https://example.com"], "output": "ok"],
        ]
        let mcpItem = try #require(OpenCodeMapping.toolItem(part: mcpPart, cwd: "/tmp/w"))
        #expect(mcpItem.toolCall?.server == "veil")

        let parsedDouble = OpenCodeMapping.parseMCPToolName("veil_veil_browser_act")
        #expect(parsedDouble.server == "veil")
        #expect(parsedDouble.tool == "veil_browser_act")
    }

    @Test func sseParserPreservesBlankLineDelimitersAndMultiLineData() {
        var parser = OpenCodeSSEParser()
        let chunk1 = Data(": keepalive\r\ndata: {\"a\":1,\r\n".utf8)
        let chunk2 = Data("data: \"b\":2}\r\n\r\ndata: {\"c\":3}\n\n".utf8)
        let events1 = parser.feed(chunk1)
        #expect(events1.isEmpty)
        let events2 = parser.feed(chunk2)
        #expect(events2 == ["{\"a\":1,\n\"b\":2}", "{\"c\":3}"])
        #expect(parser.finish().isEmpty)
    }

    @Test func questionMappingAndUsageCalculation() throws {
        let qPayload: JSONValue = [
            "id": "que_1",
            "sessionID": "ses_1",
            "questions": [
                [
                    "header": "Target",
                    "question": "Which platform?",
                    "options": [["label": "macOS (Recommended)", "description": "Desktop"], ["label": "Linux"]],
                    "multiple": false,
                    "custom": true,
                ],
            ],
        ]
        let mapped = try #require(OpenCodeMapping.questionRequest(from: qPayload))
        #expect(mapped.questionIDs == ["question-0-target"])
        #expect(mapped.request.questions[0].options[0].recommended)
        let answers = OpenCodeMapping.questionAnswers(
            questionIDs: mapped.questionIDs,
            decision: RequestDecision(kind: .answer, answers: [.init(questionID: "question-0-target", values: ["macOS (Recommended)"])])
        )
        #expect(answers == [["macOS (Recommended)"]])

        let step: JSONValue = [
            "id": "prt_step",
            "type": "step-finish",
            "tokens": [
                "input": 100,
                "output": 40,
                "reasoning": 10,
                "cache": ["read": 500, "write": 25],
            ],
        ]
        let usage = try #require(OpenCodeMapping.stepUsage(from: step))
        #expect(usage.inputTokens == 625)
        #expect(usage.cachedInputTokens == 500)
        #expect(usage.outputTokens == 50)
        #expect(usage.reasoningTokens == 10)

        let ctx = try #require(OpenCodeMapping.contextUsage(from: step, window: 200_000))
        #expect(ctx.usedTokens == 665)
        #expect(ctx.windowTokens == 200_000)
    }

    @Test func openCodeGoUsageReadsIsolatedAuthAndMapsWindows() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("veil-oc-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let data = root.appendingPathComponent("data")
        let authDir = data.appendingPathComponent("opencode")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: authDir, withIntermediateDirectories: true)
        try #"{"opencode-go":{"type":"api","key":"go-secret-key"}}"#
            .write(to: authDir.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)

        let context = ProbeContext(
            instanceID: InstanceID("ins_oc_test"),
            environment: [
                "HOME": home.path,
                "XDG_DATA_HOME": data.path,
                "VEIL_AGENT_INSTANCE": "ins_oc_test",
            ]
        )

        let info = try await OpenCodeAccountUsage.fetch(context) { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer go-secret-key")
            let body = """
            {"usage":{"rolling":{"percent":12,"resetsAt":"2026-12-12T00:00:00Z"},"weekly":{"percent":45,"resetsAt":"2026-12-18T00:00:00Z"},"monthly":{"percent":8,"resetsAt":"2027-01-01T00:00:00Z"}}}
            """
            return (200, Data(body.utf8))
        }
        let account = try #require(info)
        #expect(account.kind == "opencode_go")
        #expect(account.plan == "go")
        #expect(account.usage.count == 3)
        #expect(account.usage[0].usedPercent == 12)
        #expect(account.usage[1].usedPercent == 45)
        #expect(account.usage[2].kind == .monthly)

        // 403 means valid Zen key without Go plan -> nil.
        let zenOnly = try await OpenCodeAccountUsage.fetch(context) { _ in (403, Data()) }
        #expect(zenOnly == nil)

        // 401 throws providerNotLoggedIn.
        await #expect(throws: ProviderFailure.self) {
            _ = try await OpenCodeAccountUsage.fetch(context) { _ in (401, Data()) }
        }
    }

    @Test func readableErrorMessageStripsBunVerboseFetchHint() {
        let raw = "Cannot connect to API: ECONNRESET: The socket connection was closed unexpectedly. For more information, pass `verbose: true` in the second argument to fetch()"
        let cleaned = OpenCodeMapping.readableErrorMessage(message: raw, status: nil, body: nil)
        #expect(cleaned == "Cannot connect to API: ECONNRESET: The socket connection was closed unexpectedly.")

        let outcome = OpenCodeMapping.turnOutcome(
            error: ["name": "APIError", "data": ["message": .string(raw)]],
            aborted: false,
            instance: InstanceID("ins_oc"),
            model: "opencode/deepseek-v4.1-flash-free"
        )
        #expect(outcome == .failed(DomainError(VPErrorCode.providerTurnFailed, [
            "driver": "opencode",
            "reason": "Cannot connect to API: ECONNRESET: The socket connection was closed unexpectedly.",
        ])))
    }
}

@Test func sseEventAccumulationIsBounded() {
    var parser = OpenCodeSSEParser()
    // Each data line is small but the stream never terminates the event:
    // accumulation must cap out instead of growing without bound.
    let line = "data: " + String(repeating: "x", count: 1024) + "\n"
    var events: [String] = []
    for _ in 0 ..< 20_000 {
        events.append(contentsOf: parser.feed(Data(line.utf8)))
    }
    events.append(contentsOf: parser.feed(Data("\n".utf8)))
    // The oversized event is dropped wholesale; nothing accumulates.
    #expect(events.isEmpty)
    // The parser recovers: a well-formed small event afterwards parses fine.
    var recovered: [String] = []
    recovered.append(contentsOf: parser.feed(Data("data: ok\n\n".utf8)))
    #expect(recovered == ["ok"])
}

@Test func sseSmallMultiLineEventStillJoins() {
    var parser = OpenCodeSSEParser()
    let events = parser.feed(Data("data: first\ndata: second\n\n".utf8))
    #expect(events == ["first\nsecond"])
}

@Test func oversizedSingleLineDropsAllPartsOfTheEventAndResumesAtBlankLine() {
    var parser = OpenCodeSSEParser()
    #expect(parser.feed(Data("data: earlier\ndata: ".utf8)).isEmpty)
    #expect(parser.feed(Data(repeating: 97, count: (16 << 20) + 1)).isEmpty)
    #expect(parser.feed(Data("\r\ndata: later\r\n\r\ndata: ok\n\n".utf8)) == ["ok"])
    #expect(parser.finish().isEmpty)
}
