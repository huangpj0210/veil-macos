import Foundation
import os
import VeilProtocol

/// OPS-02. No payload, native ID or path crosses the sample boundary. Separate
/// this from developer NDJSON tracing so sharing diagnostics never reads a log.
public final class ProtocolDiagnostics: Sendable {
    private static let streamLimit = 8
    private static let frameLimit = 256
    private static let duration = Duration.seconds(900)

    private struct Stream {
        let ordinal: UInt32
        let driver: String
        var count: UInt64 = 0
        var samples: [VPTraceSample] = []

        mutating func append(_ sample: VPTraceSample) {
            if samples.count < frameLimit { samples.append(sample) }
            else { samples[Int(count % UInt64(frameLimit))] = sample }
            count &+= 1
        }

        func report(includeFrames: Bool) -> VPTraceStream {
            VPTraceStream.with {
                $0.ordinal = ordinal
                $0.driver = driver
                $0.total = count
                if includeFrames {
                    let start = count > frameLimit ? Int(count % UInt64(frameLimit)) : 0
                    $0.frames = Array(samples[start...] + samples[..<start])
                }
            }
        }
    }

    private struct State {
        var start: ContinuousClock.Instant?
        var next: UInt32 = 1
        var streams = [UUID: Stream]()
        var recent = [UUID]()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func configure(enabled: Bool, clear: Bool, now: ContinuousClock.Instant = .now) {
        state.withLock { current in
            // Starting a new capture always starts a fresh set of aliases.
            if clear || enabled { current = State() }
            current.start = enabled ? now : nil
        }
    }

    public func report(includeFrames: Bool, now: ContinuousClock.Instant = .now) -> VPTraceReport {
        state.withLock { current in
            VPTraceReport.with { report in
                if let start = current.start, now < start + Self.duration {
                    report.enabled = true
                    report.secondsRemaining = UInt32(clamping: ((start + Self.duration) - now).components.seconds + 1)
                    report.secondsRemaining = min(report.secondsRemaining, 900)
                }
                report.streams = current.streams.values.sorted { $0.ordinal < $1.ordinal }.map {
                    $0.report(includeFrames: includeFrames)
                }
            }
        }
    }

    func record(stream: UUID, driver: String, direction: String, line: Data, now: ContinuousClock.Instant = .now) {
        guard let start = state.withLock({ $0.start }), now >= start, now < start + Self.duration,
              direction == "in" || direction == "out" else { return }
        let elapsed = (now - start).components
        let sample = VPTraceSample.with {
            $0.offsetMs = UInt32(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
            $0.outbound = direction == "out"
            $0.byteCount = UInt32(clamping: line.count)
            $0.category = Self.category(line)
        }
        state.withLock { current in
            guard current.start == start else { return } // cleared during parsing
            if current.streams[stream] == nil {
                if current.recent.count >= Self.streamLimit { current.streams[current.recent.removeFirst()] = nil }
                let known = ["codex", "claude", "kiro", "agy", "antigravity", "grok", "kimi", "zcode", "devin", "pi", "opencode"]
                current.streams[stream] = Stream(ordinal: current.next, driver: known.contains(driver) ? driver : "other")
                current.next &+= 1
            }
            if current.recent.last != stream {
                current.recent.removeAll { $0 == stream }
                current.recent.append(stream)
            }
            current.streams[stream]?.append(sample)
        }
    }

    private static func category(_ line: Data) -> String {
        guard line.count <= 32_768, let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return "opaque"
        }
        if let label = (root["method"] ?? root["type"]) as? String, Self.names.contains(label) { return label }
        if root["error"] != nil { return "error" }
        if root["result"] != nil { return "result" }
        return "other"
    }

    private static let names: Set<String> = [
            "initialize", "initialized", "thread/start", "thread/resume", "turn/start", "turn/interrupt",
            "turn/started", "turn/completed", "item/started", "item/completed", "item/agentMessage/delta",
            "session/create", "session/new", "session/load", "session/resume", "session/set_config_option",
            "session/prompt", "session/update", "session/send", "session/stop", "session/cancel", "session/close",
            "session/request_permission", "control_request", "control_response", "assistant", "result",
            "stream_event", "user", "system", "agent_start", "agent_end", "message_update", "tool_execution_start",
            "tool_execution_end", "GET", "POST", "PUT", "PATCH", "DELETE",
    ]
}
