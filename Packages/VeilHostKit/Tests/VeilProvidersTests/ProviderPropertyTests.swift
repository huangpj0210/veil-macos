import CryptoKit
import Darwin
import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol
@testable import VeilProviders

private struct ProvPropRNG: Sendable {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(nextUInt64() % (span &+ 1))
    }
    mutating func nextBool() -> Bool { nextInt(in: 0...1) == 1 }
    mutating func pick<C: RandomAccessCollection>(_ items: C) -> C.Element {
        items[items.index(items.startIndex, offsetBy: nextInt(in: 0...(items.count - 1)))]
    }
    mutating func nextASCII(length: ClosedRange<Int>) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return String((0..<nextInt(in: length)).map { _ in pick(chars) })
    }
}

private enum ProvPropCheck {
    static let baseSeed: UInt64 = 0x5EED_0002_2026_1212
    static func forAll<T>(
        _ label: String,
        iterations: Int = 80,
        generate: (inout ProvPropRNG) -> T,
        check: (T) throws -> String?
    ) rethrows {
        let seed: UInt64
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_SEED"], let p = UInt64(raw) {
            seed = p ^ fnv(label)
        } else {
            seed = baseSeed ^ fnv(label)
        }
        let count = ProcessInfo.processInfo.environment["VEIL_PROP_ITERS"].flatMap(Int.init) ?? iterations
        var rng = ProvPropRNG(seed: seed)
        for i in 0..<count {
            let sample = generate(&rng)
            if let reason = try check(sample) {
                Issue.record("[\(label)] seed=\(seed) iteration=\(i) sample=\(sample) failure=\(reason)")
                return
            }
        }
    }
    private static func fnv(_ s: String) -> UInt64 {
        s.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
    }
}

@Suite("ProviderPropertyTests")
struct ProviderPropertyTests {
    // MARK: - BUG-16 & BUG-17: ACP tool classification & in-progress raw input filtering

    @Test("BUG-16 & BUG-17: MCP tools under any ACP kind map to toolCall and in-progress raw JSON does not leak into resultSummary")
    func acpMCPClassificationAndInProgressIsolation() {
        let titles = [
            "MCP Tool veil_browser_open?",
            "Calling search from rea",
            "@veil/veil_browser_snapshot",
            "mcp__github__list_pull_requests",
        ]
        ProvPropCheck.forAll("BUG-16_17.acpToolCall", iterations: 100) { rng in
            (
                kind: rng.pick(["execute", "other", "read", "search"]),
                title: rng.pick(titles),
                driver: rng.pick(["antigravity", "kimi", "kiro", "grok", "devin"]),
                secretArg: "arg_\(rng.nextASCII(length: 4...12))"
            )
        } check: { sample in
            let rawInput: JSONValue = ["query": .string(sample.secretArg)]
            let rawInputData = try! JSONEncoder().encode(rawInput)
            let rawInputText = String(decoding: rawInputData, as: UTF8.self)
            let call: JSONValue = [
                "toolCallId": "tc-1",
                "kind": .string(sample.kind),
                "title": .string(sample.title),
                "status": "in_progress",
                "rawInput": rawInput,
                "content": [["type": "text", "text": .string(rawInputText)]],
            ]
            guard let item = ACPMapping.item(call, workspace: "/tmp/ws", driver: sample.driver) else {
                return "ACPMapping.item returned nil"
            }
            if item.kind != .toolCall {
                return "MCP tool under kind=\(sample.kind) misclassified as \(item.kind)"
            }
            if item.toolCall?.resultSummary != nil {
                return "in_progress tool call leaked resultSummary: \(String(describing: item.toolCall?.resultSummary))"
            }

            // Also verify execute shell command under kimi ignores in_progress content echo
            let cmdCall: JSONValue = [
                "toolCallId": "cmd-1",
                "kind": "execute",
                "status": "in_progress",
                "rawInput": ["command": "ls -la"],
                "content": [["type": "text", "text": "{\"command\":\"ls -la\"}"]],
            ]
            if let cmdItem = ACPMapping.item(cmdCall, workspace: "/tmp/ws", driver: "kimi"),
               cmdItem.command?.outputSummary != nil {
                return "kimi in_progress command leaked outputSummary"
            }
            return nil
        }
    }

    // MARK: - BUG-19: Image MIME sniffing across arbitrary lengths & typed elicitation encoding

    @Test("BUG-19: PiMapping.sniffImageMIMEType identifies magic bytes across arbitrary lengths")
    func imageMimeSniffingArbitraryLengths() {
        enum Magic: CaseIterable { case png, jpeg, gif, webp, unknown }
        ProvPropCheck.forAll("BUG-19.sniffMime", iterations: 120) { rng in
            (
                magic: rng.pick(Magic.allCases),
                tailLength: rng.nextInt(in: 0...4096),
                fallback: rng.pick(["", "image/tiff", "application/octet-stream"])
            )
        } check: { sample in
            var bytes: [UInt8] = switch sample.magic {
            case .png: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            case .jpeg: [0xFF, 0xD8, 0xFF, 0xE0]
            case .gif: [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]
            case .webp: [0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50]
            case .unknown: [0x01, 0x02]
            }
            if sample.tailLength > 0 {
                bytes.append(contentsOf: repeatElement(UInt8(0x41), count: sample.tailLength))
            }
            let mime = PiMapping.sniffImageMIMEType(Data(bytes), fallback: sample.fallback)
            let expected: String = switch sample.magic {
            case .png: "image/png"
            case .jpeg: "image/jpeg"
            case .gif: "image/gif"
            case .webp: "image/webp"
            case .unknown: sample.fallback.isEmpty ? "image/png" : sample.fallback
            }
            return mime == expected ? nil : "Expected \(expected), got \(mime) for \(sample.magic)"
        }
    }

    @Test("BUG-19: ClaudeMapping.encodedElicitationValue preserves boolean, integer, number, and array JSON types")
    func typedElicitationPreservation() {
        ProvPropCheck.forAll("BUG-19.elicitation", iterations: 80) { rng in
            (
                flag: rng.nextBool(),
                intVal: rng.nextInt(in: -10_000...10_000),
                doubleFrac: rng.nextInt(in: 1...99),
                arrInts: [rng.nextInt(in: 1...50), rng.nextInt(in: 51...100)]
            )
        } check: { sample in
            let b = ClaudeMapping.encodedElicitationValue([sample.flag ? "true" : "false"], schema: ["type": "boolean"])
            guard b == .bool(sample.flag) else { return "Boolean mismatch: \(String(describing: b))" }

            let i = ClaudeMapping.encodedElicitationValue(["\(sample.intVal)"], schema: ["type": "integer"])
            guard i == .int(Int64(sample.intVal)) else { return "Integer mismatch: \(String(describing: i))" }

            let dText = "\(sample.intVal).\(sample.doubleFrac)"
            let d = ClaudeMapping.encodedElicitationValue([dText], schema: ["type": "number"])
            guard d == .double(Double(dText)!) else { return "Number mismatch: \(String(describing: d))" }

            let arr = ClaudeMapping.encodedElicitationValue(sample.arrInts.map(String.init), schema: ["type": "array", "items": ["type": "integer"]])
            guard arr == .array(sample.arrInts.map { .int(Int64($0)) }) else { return "Array mismatch: \(String(describing: arr))" }
            return nil
        }
    }

    // MARK: - BUG-20 / INV-22: IsolatedStorage & Kimi OAuth host fail-closed

    @Test("BUG-20 / INV-22: IsolatedStorage rejects traversal, symlinks, hardlinks, and non-0600 files; Kimi OAuth host is strictly allowlisted")
    func isolationAndOAuthAllowlist() throws {
        let badHosts = ["http://auth.kimi.com", "https://evil.example", "https://auth.kimi.com.evil.test", "file:///etc/passwd", "not-a-url"]
        let escapes = ["../outside.json", "sub/../../outside.json", "/etc/passwd"]

        try ProvPropCheck.forAll("BUG-20.isolation", iterations: 30) { rng in
            (
                badHost: rng.pick(badHosts),
                escapePath: rng.pick(escapes),
                payload: "secret-\(rng.nextASCII(length: 4...12))"
            )
        } check: { sample in
            let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .resolvingSymlinksInPath()
                .appendingPathComponent("veil-iso-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let env = ["HOME": root.path]
            let verifiedHome = try IsolatedStorage.verifiedHome(in: env)
            guard verifiedHome.path == root.path else { return "verifiedHome changed canonical root" }

            // Symlink HOME must be rejected
            let symHome = root.appendingPathComponent("symhome")
            try FileManager.default.createSymbolicLink(at: symHome, withDestinationURL: root)
            if (try? IsolatedStorage.verifiedHome(in: ["HOME": symHome.path])) != nil {
                return "verifiedHome accepted symlink HOME"
            }

            // .. escape must fail
            if (try? IsolatedStorage.resolvePath(sample.escapePath, inside: verifiedHome, isolated: true)) != nil {
                return "resolvePath allowed escape '\(sample.escapePath)'"
            }

            // writePrivateFile creates 0600 readable with requirePrivateMode: true
            let secretFile = verifiedHome.appendingPathComponent("cred.json")
            try IsolatedStorage.writePrivateFile(Data(sample.payload.utf8), to: secretFile)
            let readBack = try IsolatedStorage.readRegularFile(secretFile, requirePrivateMode: true)
            guard String(data: readBack ?? Data(), encoding: .utf8) == sample.payload else {
                return "0600 private readBack mismatch"
            }

            // Non-0600 must fail closed when requirePrivateMode: true
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secretFile.path)
            if (try? IsolatedStorage.readRegularFile(secretFile, requirePrivateMode: true)) != nil {
                return "readRegularFile accepted 0644 file with requirePrivateMode=true"
            }

            // Hardlink (st_nlink > 1) must fail closed even if 0600
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretFile.path)
            let hardLink = verifiedHome.appendingPathComponent("cred-hardlink.json")
            try FileManager.default.linkItem(at: secretFile, to: hardLink)
            if (try? IsolatedStorage.readRegularFile(secretFile, requirePrivateMode: true)) != nil {
                return "readRegularFile accepted hardlinked file (st_nlink > 1)"
            }

            // Untrusted OAuth host must fail
            if (try? KimiAccountUsage.resolveOAuthHost(environment: ["KIMI_CODE_OAUTH_HOST": sample.badHost], config: .init())) != nil {
                return "resolveOAuthHost accepted untrusted host \(sample.badHost)"
            }
            let okHost = try KimiAccountUsage.resolveOAuthHost(environment: ["KIMI_CODE_OAUTH_HOST": "https://auth.kimi.com/"], config: .init())
            if okHost.absoluteString != "https://auth.kimi.com" {
                return "Unexpected normalized Kimi OAuth host: \(okHost)"
            }
            return nil
        }
    }

    // MARK: - BUG-21: CodexChildren early notification vs collaboration ordering

    @Test("BUG-21: CodexChildren preserves final child result regardless of notification vs collaboration arrival order")
    func codexChildOrderingCommutativity() {
        ProvPropCheck.forAll("BUG-21.codexChildren", iterations: 60) { rng in
            (
                earlyNotification: rng.nextBool(),
                finalMessage: "msg-\(rng.nextASCII(length: 4...12))",
                deltaChunk: "delta-\(rng.nextASCII(length: 3...8))",
                terminalStatus: rng.pick(["completed", "failed"])
            )
        } check: { sample in
            var children = CodexChildren()
            let receiver = "thr-child-1"
            let call: JSONValue = [
                "id": "call-1",
                "tool": "spawnAgent",
                "prompt": "Check tests",
                "model": "gpt-5.6-luna",
                "receiverThreadIds": [.string(receiver)],
            ]
            let msgItem: JSONValue = [
                "item": ["type": "agentMessage", "text": .string(sample.finalMessage)],
            ]
            let doneTurn: JSONValue = [
                "turn": [
                    "status": .string(sample.terminalStatus),
                    "error": sample.terminalStatus == "failed" ? ["message": .string("boom")] : .null,
                ],
            ]

            if sample.earlyNotification {
                _ = children.notification("item/agentMessage/delta", params: ["delta": .string(sample.deltaChunk)], receiver: receiver)
                _ = children.notification("item/completed", params: msgItem, receiver: receiver)
                _ = children.collaboration(call, turn: "turn-parent", completed: false)
                let finalEntry = children.notification("turn/completed", params: doneTurn, receiver: receiver)
                let expectedStatus: ItemStatus = sample.terminalStatus == "completed" ? .completed : .failed
                if finalEntry?.child.status != expectedStatus {
                    return "Early notification order gave status \(String(describing: finalEntry?.child.status))"
                }
                if sample.terminalStatus == "completed" && finalEntry?.child.result != sample.finalMessage {
                    return "Early notification lost finalMessage"
                }
            } else {
                _ = children.collaboration(call, turn: "turn-parent", completed: false)
                _ = children.notification("item/completed", params: msgItem, receiver: receiver)
                let completedCall: JSONValue = [
                    "id": "call-1",
                    "tool": "spawnAgent",
                    "receiverThreadIds": [.string(receiver)],
                    "agentsStates": [
                        receiver: [
                            "status": sample.terminalStatus == "completed" ? "completed" : "errored",
                            "message": .string(sample.finalMessage),
                        ],
                    ],
                ]
                let entries = children.collaboration(completedCall, turn: "turn-parent", completed: true)
                let expectedStatus: ItemStatus = sample.terminalStatus == "completed" ? .completed : .failed
                if entries.first?.child.status != expectedStatus || entries.first?.child.result != sample.finalMessage {
                    return "Late collaboration state mismatch"
                }
            }
            return nil
        }
    }

    // MARK: - BUG-22, BUG-23, BUG-24, BUG-25, BUG-27: LoginCheck, Catalog default, LF-only JSONL, AccountIdentity & ContextUsage

    @Test("BUG-22, BUG-23, BUG-25, BUG-27: Auth markers, Claude default model preservation, AccountIdentity priority, and zero-usage guards")
    func mappingCatalogAuthAndContextProperties() {
        #expect(ACPProfile.grok.loginCheck?.unauthenticatedOutput == "not authenticated")
        #expect(ACPProfile.devin.loginCheck?.unauthenticatedOutput == "Not logged in.")
        #expect(ACPProfile.devin.loginCheck?.bypassWithAPIKey == true)

        ProvPropCheck.forAll("BUG-23_25.catalogIdentityContext", iterations: 100) { rng in
            (
                defaultIdx: rng.nextInt(in: 0...3),
                email: rng.nextBool() ? "  \(rng.nextASCII(length: 3...8))@veil.dev " : (rng.nextBool() ? "   " : nil),
                username: rng.nextBool() ? " user_\(rng.nextASCII(length: 3...6)) " : nil,
                uid: rng.nextBool() ? " id_\(rng.nextASCII(length: 3...6)) " : nil,
                openCodeUsed: rng.nextInt(in: 0...200),
                openCodeWindow: rng.pick([0, 128_000, 200_000])
            )
        } check: { sample in
            // BUG-23: ClaudeMapping keeps `default` entry with isDefault == true
            var list: [JSONValue] = []
            for idx in 0..<4 {
                if idx == sample.defaultIdx {
                    list.append(["value": "default", "displayName": "Default"])
                } else {
                    list.append(["value": .string("claude-m-\(idx)"), "displayName": .string("Model \(idx)")])
                }
            }
            let models = ClaudeMapping.models(.array(list))
            guard let def = models.first(where: { $0.id == "default" }), def.isDefault else {
                return "ClaudeMapping.models dropped default or failed to set isDefault=true"
            }

            // BUG-25: AccountIdentity strict email > username > id
            let resolved = AccountIdentity.resolve(email: sample.email, username: sample.username, id: sample.uid)
            let trimmedEmail = sample.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedUser = sample.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedID = sample.uid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedEmail.isEmpty {
                guard resolved?.kind == .email && resolved?.name == trimmedEmail else { return "Expected email priority" }
            } else if !trimmedUser.isEmpty {
                guard resolved?.kind == .username && resolved?.name == trimmedUser else { return "Expected username priority" }
            } else if !trimmedID.isEmpty {
                guard resolved?.kind == .id && resolved?.name == trimmedID else { return "Expected id priority" }
            } else if resolved != nil {
                return "Expected nil AccountIdentity for all blank inputs"
            }

            // BUG-25: Claude synthetic context ignored & OpenCode zero-used / zero-window guards
            let synthetic: JSONValue = ["isSynthetic": true, "message": ["model": "<synthetic>", "usage": ["input_tokens": 0]]]
            if ClaudeMapping.context(synthetic) != nil {
                return "ClaudeMapping.context accepted synthetic frame"
            }
            let ocPart: JSONValue = ["tokens": ["input": .int(Int64(sample.openCodeUsed)), "output": 0]]
            let ocCtx = OpenCodeMapping.contextUsage(from: ocPart, window: UInt64(sample.openCodeWindow))
            if sample.openCodeUsed == 0 {
                if ocCtx != nil { return "OpenCodeMapping returned non-nil ContextUsage for zero used tokens" }
            } else if sample.openCodeWindow == 0 {
                if ocCtx?.windowTokens != nil { return "OpenCodeMapping failed to normalize window==0 to nil" }
            }
            return nil
        }
    }

    @Test("BUG-24: NDJSONChannel splits strictly on LF (0x0A) and preserves U+2028/U+2029 inside JSON payloads")
    func lfOnlyNDJSONPreservesUnicodeLineSeparators() async throws {
        let count = 25
        var rng = ProvPropRNG(seed: 0x2028_2029)
        var expected: [String] = []
        var rawStreamBytes = Data()
        for i in 0..<count {
            let text = "line-\(i)\u{2028}para\u{2029}end"
            expected.append(text)
            let obj: JSONValue = ["id": .int(Int64(i)), "text": .string(text)]
            rawStreamBytes.append(try JSONEncoder().encode(obj))
            if rng.nextBool() { rawStreamBytes.append(0x0D) }
            rawStreamBytes.append(0x0A)
        }

        // Split into random chunk boundaries (even slicing multi-byte UTF-8 U+2028/U+2029 across chunks!)
        var chunks: [Data] = []
        var pos = 0
        while pos < rawStreamBytes.count {
            let step = min(rawStreamBytes.count - pos, rng.nextInt(in: 1...19))
            chunks.append(rawStreamBytes[pos..<(pos + step)])
            pos += step
        }

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        for c in chunks { continuation.yield(c) }
        continuation.finish()

        let received = LockedBox<[String]>([])
        await withCheckedContinuation { (eofDone: CheckedContinuation<Void, Never>) in
            let channel = NDJSONChannel(writer: { _ in true })
            channel.start(
                input: stream,
                stripCR: true,
                flushTrailingOnEOF: true,
                onLine: { line in
                    if let parsed = try? JSONValue.parse(line), let t = parsed["text"]?.string {
                        received.withLock { $0.append(t) }
                    }
                },
                onEOF: { eofDone.resume() }
            )
        }
        #expect(received.withLock { $0 } == expected)
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
