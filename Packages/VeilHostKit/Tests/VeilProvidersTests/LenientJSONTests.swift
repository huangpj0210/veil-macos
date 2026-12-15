import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite("Lenient protocol line parsing")
struct LenientJSONTests {
    private func parse(_ text: String) -> (value: JSONValue, repaired: Bool)? {
        LenientJSON.parse(Data(text.utf8))
    }

    @Test func wellFormedLinesAreUntouched() {
        let lines = [
            #"{"type":"result","text":"plain"}"#,
            #"{"text":"\ud83d\ude00 paired"}"#,
            #"{"text":"\uD83D\uDE00 upper-case escapes"}"#,
            #"{"text":"😀 literal emoji"}"#,
            #"{"path":"C:\\ud83d is text after an escaped backslash"}"#,
            #"{"text":"quote \" then \\ then \/ and \n"}"#,
            #"{"n":1.5,"b":true,"a":[1,2],"z":null}"#,
        ]
        for line in lines {
            let data = Data(line.utf8)
            #expect(LenientJSON.repair(data) == nil, "\(line)")
            let parsed = LenientJSON.parse(data)
            #expect(parsed?.repaired == false, "\(line)")
            #expect(parsed?.value == (try? JSONValue.parse(data)), "\(line)")
        }
    }

    /// What Node writes when it truncates a string in the middle of an emoji.
    @Test func aLoneSurrogateEscapeBecomesTheReplacementCharacter() throws {
        #expect((try? JSONValue.parse(Data(#"{"text":"ab\ud83d"}"#.utf8))) == nil)

        let high = try #require(parse(#"{"type":"result","text":"ab\ud83d"}"#))
        #expect(high.repaired)
        #expect(high.value["type"]?.string == "result")
        #expect(high.value["text"]?.string == "ab\u{FFFD}")

        let low = try #require(parse(#"{"text":"ab\ude00cd"}"#))
        #expect(low.repaired && low.value["text"]?.string == "ab\u{FFFD}cd")

        let twoHighs = try #require(parse(#"{"text":"\ud83d\ud83d\ude00"}"#))
        #expect(twoHighs.repaired && twoHighs.value["text"]?.string == "\u{FFFD}😀")

        let highThenOther = try #require(parse(#"{"text":"\ud83d\u0041"}"#))
        #expect(highThenOther.repaired && highThenOther.value["text"]?.string == "\u{FFFD}A")

        let key = try #require(parse(#"{"k\ud83d":1,"other":"kept"}"#))
        #expect(key.repaired && key.value["other"]?.string == "kept")
    }

    @Test func invalidUTF8BytesBecomeTheReplacementCharacter() throws {
        var line = Data(#"{"type":"result","text":"ab"#.utf8)
        line.append(contentsOf: [0xFF, 0xFE])
        line.append(Data(#"cd"}"#.utf8))
        #expect((try? JSONValue.parse(line)) == nil)
        let parsed = try #require(LenientJSON.parse(line))
        #expect(parsed.repaired)
        #expect(parsed.value["type"]?.string == "result")
        #expect(parsed.value["text"]?.string?.hasPrefix("ab") == true)
        #expect(parsed.value["text"]?.string?.hasSuffix("cd") == true)
    }

    /// Repair fixes characters, not structure: a line that is not JSON stays unreadable.
    @Test func linesThatAreNotJSONAreStillRejected() {
        #expect(parse("npm warn deprecated something") == nil)
        #expect(parse(#"{"text":"unterminated"#) == nil)
        #expect(parse(#"{"text":"ab\ud83d""#) == nil)
        #expect(parse("") == nil)
    }

    @Test func frameHealthCountsRepairsAndDrops() {
        let health = FrameHealth(driver: "test")
        #expect(health.parse(Data(#"{"ok":true}"#.utf8)) != nil)
        #expect(health.snapshot == FrameHealth.Counts(repaired: 0, dropped: 0))
        #expect(health.parse(Data(#"{"text":"ab\ud83d"}"#.utf8))?["text"]?.string == "ab\u{FFFD}")
        #expect(health.parse(Data("not json".utf8)) == nil)
        #expect(health.parse(Data("still not json".utf8)) == nil)
        #expect(health.snapshot == FrameHealth.Counts(repaired: 1, dropped: 2))
    }

    /// Random strings with surrogate escapes inserted anywhere: the repaired
    /// line always parses, and never changes a line that already parsed.
    @Test func repairIsTotalOverGeneratedStrings() {
        var generator = SystemRandomNumberGenerator()
        let pieces = ["a", "é", "中", "😀", #"\n"#, #"\\"#, #"\""#, #"\u0041"#, #"\ud83d"#, #"\ude00"#, #"\ud83d\ude00"#, " ", "u", "d83d"]
        for _ in 0..<2000 {
            let body = (0..<Int.random(in: 0...12, using: &generator)).map { _ in pieces.randomElement(using: &generator)! }.joined()
            let line = Data("{\"t\":\"\(body)\"}".utf8)
            let strict = try? JSONValue.parse(line)
            let lenient = LenientJSON.parse(line)
            #expect(lenient != nil, "\(body)")
            if let strict {
                #expect(lenient?.value == strict && lenient?.repaired == false, "\(body)")
            } else {
                #expect(lenient?.repaired == true, "\(body)")
            }
        }
    }
}

/// End to end through the real connections: a frame cut in the middle of an
/// emoji used to be dropped, and when it was the one that ends the turn the
/// turn never finished.
@Suite("Malformed frames reach the session")
struct MalformedFrameSessionTests {
    /// Writes raw lines to the client and answers requests by method.
    private final class RawPeer: Sendable {
        let toClient: AsyncStream<Data>
        private let output: AsyncStream<Data>.Continuation
        private let answers: @Sendable (String, JSONValue) -> [String]

        init(answers: @escaping @Sendable (String, JSONValue) -> [String]) {
            (toClient, output) = AsyncStream<Data>.makeStream()
            self.answers = answers
        }

        func receive(_ data: Data) -> Bool {
            guard let message = try? JSONValue.parse(Data(data.dropLast())),
                  let method = message["method"]?.string, let id = message["id"], !id.isNull else { return true }
            for line in answers(method, id) { send(line) }
            return true
        }

        func send(_ line: String) { output.yield(Data((line + "\n").utf8)) }
        func finish() { output.finish() }
    }

    private static func id(_ value: JSONValue) -> String {
        value.int.map(String.init) ?? "\"\(value.string ?? "")\""
    }

    @Test func acpTurnEndsWhenItsFinalFramesCarryALoneSurrogate() async throws {
        let peer = RawPeer { method, id in
            let rpcID = Self.id(id)
            switch method {
            case "initialize":
                return [#"{"jsonrpc":"2.0","id":\#(rpcID),"result":{"protocolVersion":1,"agentCapabilities":{}}}"#]
            case "session/new":
                return [#"{"jsonrpc":"2.0","id":\#(rpcID),"result":{"sessionId":"s-cut"}}"#]
            case "session/prompt":
                return [
                    // The reply text, truncated by the agent mid-emoji.
                    #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-cut","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done \ud83d"}}}}"#,
                    // The answer that ends the turn carries the same damage.
                    #"{"jsonrpc":"2.0","id":\#(rpcID),"result":{"stopReason":"end_turn","_meta":{"note":"tail \ud83d"}}}"#,
                ]
            default:
                return []
            }
        }
        let rpc = JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }, includeVersion: true)
        let instance = InstanceID("pin_cut")
        let selection = ModelSelection(instance: instance)
        let session = try await ACPSession.open(
            rpc: rpc, process: nil, profile: .kimi,
            request: SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/w",
                                    selection: selection, runtimeMode: .supervised, environment: [:]))
        // One reader for the whole stream; the test waits on what it saw.
        let seen = OSAllocatedUnfairLock(initialState: [AgentEvent]())
        let events = session.events
        let reader = Task {
            for await event in events {
                seen.withLock { $0.append(event.event) }
                if case .turnCompleted = event.event { return }
            }
        }
        try await session.startTurn(TurnStart(turnID: TurnID("trn_cut"), input: [TurnInput(itemID: .make(), text: "go")],
                                              selection: selection, runtimeMode: .supervised))
        // Without the repair the answer is dropped and this never completes.
        for _ in 0..<500 {
            if seen.withLock({ $0.contains(.turnCompleted(.completed)) }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        reader.cancel()
        let observed = seen.withLock { $0 }
        #expect(observed.first == .sessionReady(nativeSessionID: "s-cut"))
        #expect(observed.contains(.turnCompleted(.completed)), "the turn must complete instead of waiting for a dropped frame")
        let text = observed.compactMap { event -> String? in
            if case let .textDelta(_, kind, text) = event, kind == .assistantMessage { return text }
            return nil
        }.joined()
        #expect(text == "done \u{FFFD}")
        #expect(rpc.frameHealth.snapshot == FrameHealth.Counts(repaired: 2, dropped: 0))
        await session.close()
        peer.finish()
    }

    @Test func claudeConnectionDeliversARepairedResultFrame() async {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let connection = ClaudeConnection(input: stream, writer: { _ in true })
        continuation.yield(Data((#"{"type":"result","subtype":"success","result":"ok \ud83d"}"# + "\n").utf8))
        continuation.yield(Data("not a frame at all\n".utf8))
        continuation.finish()
        var frames: [JSONValue] = []
        for await frame in connection.frames { frames.append(frame) }
        #expect(frames.count == 1)
        #expect(frames.first?["type"]?.string == "result")
        #expect(frames.first?["result"]?.string == "ok \u{FFFD}")
        #expect(connection.frameHealth.snapshot == FrameHealth.Counts(repaired: 1, dropped: 1))
    }

    @Test func piConnectionDeliversARepairedFrame() async {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let connection = PiConnection(input: stream, writer: { _ in true })
        continuation.yield(Data((#"{"type":"agent_settled","note":"\ude00 tail"}"# + "\r\n").utf8))
        continuation.finish()
        var frames: [JSONValue] = []
        for await frame in connection.frames { frames.append(frame) }
        #expect(frames.map { $0["type"]?.string } == ["agent_settled"])
        #expect(connection.frameHealth.snapshot == FrameHealth.Counts(repaired: 1, dropped: 0))
    }
}
