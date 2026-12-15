import Foundation
import Testing
import VeilProtocol
@testable import VeilProviders

@Suite struct ProtocolDiagnosticsTests {
    @Test func optInAndOnlyPredefinedMetadataCanBeExported() throws {
        let sink = ProtocolDiagnostics()
        let trace = try #require(ProtocolTrace.open(in: nil, diagnostics: sink, driver: "private", owner: "userID"))
        let sensitive = Data(#"{"method":"turn/start","params":{"api_key":"private","login":"a@b","text":"private","cwd":"/Users/example"}}"#.utf8)
        trace.record(direction: "out", sensitive)
        #expect(sink.report(includeFrames: true).streams.isEmpty)
        sink.configure(enabled: true, clear: false)
        trace.record(direction: "out", sensitive)
        trace.record(direction: "in", Data(#"{"method":"private","type":"private","id":"userID"}"#.utf8))
        trace.record(direction: "in", Data("private".utf8))
        trace.record(direction: "private", sensitive)
        let summary = sink.report(includeFrames: false)
        #expect(summary.streams.first?.total == 3)
        #expect(summary.streams.first?.frames.isEmpty == true)
        sink.configure(enabled: false, clear: false)
        trace.record(direction: "out", sensitive)
        let report = sink.report(includeFrames: true)
        let stream = try #require(report.streams.first)
        #expect(!report.enabled)
        #expect(stream.driver == "other")
        #expect(stream.frames.map(\.category) == ["turn/start", "other", "opaque"])
        let json = try report.jsonString()
        for word in ["api_key", "private", "userID", "a@b", "/Users/", "login"] {
            #expect(!json.contains(word))
        }
        sink.configure(enabled: false, clear: true)
        #expect(sink.report(includeFrames: true).streams.isEmpty)
    }

    @Test func keepsRecentStreamsAndFramesInOrderAndExpires() throws {
        let sink = ProtocolDiagnostics()
        let start = ContinuousClock.now
        sink.configure(enabled: true, clear: false, now: start)
        let sample = Data(#"{"method":"thread/start"}"#.utf8)
        for _ in 0..<8 { sink.record(stream: UUID(), driver: "claude", direction: "in", line: sample, now: start) }
        let last = UUID()
        for n in 1...300 {
            sink.record(stream: last, driver: "codex", direction: "out", line: sample, now: start + .milliseconds(n))
        }
        let expiry = start + .seconds(900)
        sink.record(stream: last, driver: "codex", direction: "out", line: sample, now: expiry)
        let report = sink.report(includeFrames: true, now: expiry)
        #expect(!report.enabled)
        #expect(report.streams.count == 8)
        #expect(report.streams.first?.ordinal == 2)
        let stream = try #require(report.streams.last)
        #expect(stream.ordinal == 9)
        #expect(stream.total == 300)
        #expect(stream.frames.map(\.offsetMs) == Array(UInt32(45)...300))
        #expect(stream.frames.allSatisfy { $0.outbound && $0.category == "thread/start" })
    }
}
