import Foundation
import os
import Testing
import VeilProtocol
import VeilTransport
@testable import VeilClientRuntime

@Suite struct ClientOversizedFrameTests {
    @Test func oversizedCallThrowsFrameTooLargeWithoutClosingConnection() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let seenOps = OSAllocatedUnfairLock(initialState: [String]())
        let server = Task {
            for try await frame in peer.inbound {
                guard case let .request(req)? = frame.kind else { continue }
                seenOps.withLock { $0.append(req.op) }
                peer.send(.with { $0.response = .with { $0.id = req.id; $0.ok = Data() } })
            }
        }
        defer {
            client.close()
            peer.close()
            server.cancel()
        }

        let big = VPBlobPutRequest.with {
            $0.fileName = "huge.bin"
            $0.mediaType = "application/octet-stream"
            $0.data = Data(repeating: 0xAA, count: FrameCodec.defaultMaxFrameBytes + 1024)
        }
        await #expect {
            let _: VPAttachment = try await client.call(.blobPut, big, as: VPAttachment.self)
        } throws: { error in
            if case VPClient.Failure.frameTooLarge = error { return true }
            return false
        }

        let _: VPHostInfo = try await client.call(.hostInfo, VPEmpty(), as: VPHostInfo.self)
        #expect(seenOps.withLock { $0 } == [VPOperation.hostInfo.rawValue])
    }

    @Test func boundedMediaWatchDropsStalePFramesReportsBacklogAndRecoversOnKeyframe() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let state = OSAllocatedUnfairLock<(watchSID: UInt64?, reports: [VPMediaReport])>(initialState: (nil, []))
        let server = Task {
            for try await frame in peer.inbound {
                switch frame.kind {
                case let .streamOpen(open) where open.op == VPOperation.surfaceWatch.rawValue:
                    state.withLock { $0.watchSID = open.sid }
                case let .mediaReport(report):
                    state.withLock { $0.reports.append(report) }
                default:
                    break
                }
            }
        }
        defer {
            client.close()
            peer.close()
            server.cancel()
        }

        let (sid, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with { $0.surfaceID = "page" })
        let deadline = ContinuousClock.now + .seconds(2)
        while state.withLock({ $0.watchSID }) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(state.withLock { $0.watchSID } == sid)

        // Push control/meta, config, keyframe, and a burst of P-frames while consumer has not read yet.
        peer.send(.with { $0.streamItem = .with { $0.sid = sid; $0.seq = 1; $0.payload = Data([1]) } })
        peer.send(.with { $0.mediaMeta = .with { $0.sid = sid; $0.kind = "overlay"; $0.payload = Data([2]) } })
        peer.send(.with { $0.mediaFrame = .with { $0.sid = sid; $0.ptsUs = 0; $0.flags = 2; $0.codec = .h264; $0.payload = Data([0xA1]) } })
        peer.send(.with { $0.mediaFrame = .with { $0.sid = sid; $0.ptsUs = 1000; $0.flags = 1; $0.codec = .h264; $0.payload = Data([0x10]) } })
        for step in 2...6 {
            peer.send(.with { $0.mediaFrame = .with { $0.sid = sid; $0.ptsUs = Int64(step * 1000); $0.flags = 0; $0.codec = .h264; $0.payload = Data([UInt8(step)]) } })
        }

        let reportDeadline = ContinuousClock.now + .seconds(2)
        while state.withLock({ $0.reports.isEmpty }), ContinuousClock.now < reportDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let reports = state.withLock { $0.reports }
        #expect(!reports.isEmpty)
        #expect(reports.contains { $0.sid == sid && $0.backlog > 0 })

        // Additional P-frame while awaiting keyframe must also be dropped; then send fresh config + keyframe.
        peer.send(.with { $0.mediaFrame = .with { $0.sid = sid; $0.ptsUs = 7000; $0.flags = 0; $0.codec = .h264; $0.payload = Data([0x77]) } })
        peer.send(.with { $0.mediaFrame = .with { $0.sid = sid; $0.ptsUs = 0; $0.flags = 2; $0.codec = .h264; $0.payload = Data([0xA2]) } })
        peer.send(.with { $0.mediaFrame = .with { $0.sid = sid; $0.ptsUs = 8000; $0.flags = 1; $0.codec = .h264; $0.payload = Data([0x80]) } })
        peer.send(.with { $0.streamEnd = .with { $0.sid = sid } })

        var received: [VPClient.MediaEvent] = []
        for try await event in events {
            received.append(event)
        }
        #expect(received.count == 4)
        guard case let .item(item) = received[0],
              case let .meta(meta) = received[1],
              case let .frame(cfg) = received[2],
              case let .frame(kf) = received[3] else {
            Issue.record("unexpected media sequence: \(received.count)")
            return
        }
        #expect(item.seq == 1)
        #expect(meta.kind == "overlay")
        #expect(cfg.flags == 2 && cfg.payload == Data([0xA2]))
        #expect(kf.flags == 1 && kf.ptsUs == 8000 && kf.payload == Data([0x80]))
    }
}

extension ClientOversizedFrameTests {
    @Test func schemaMismatchKeepsItsCode() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        defer { client.close(); peer.close() }
        let server = Task {
            var frames = peer.inbound.makeAsyncIterator()
            _ = try await frames.next()
            peer.send(.with { $0.hello = .with { $0.version = VPProtocol.current; $0.schemaFingerprint = "other" } })
        }
        do {
            _ = try await client.handshake(kind: .macApp, appVersion: "test")
            Issue.record("accepted mismatched host")
        } catch {
            #expect(SubscriptionFailure.describe(error, operation: "hello").code == VPErrorCode.protocolUnsupportedVersion)
        }
        try await server.value
    }

    @MainActor @Test func teamFeedTerminationSurfacesAndDetachDoesNot() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let team = TeamStore()
        defer { team.detach(); client.close(); peer.close() }
        let (stream, channel) = AsyncStream<VPVeilError>.makeStream()
        team.attach(client) { channel.yield($0) }
        var frames = peer.inbound.makeAsyncIterator()
        _ = try await frames.next()
        peer.close()
        var failures = stream.makeAsyncIterator()
        let first = await failures.next()
        #expect(first?.code == VPErrorCode.connectionClosed)
        team.attach(client) { _ in Issue.record("cancelled subscription reported an error") }
        team.detach()
        await Task.yield()
        #expect(SubscriptionFailure.describe(nil, operation: "thread.subscribe").code == VPErrorCode.connectionClosed)
    }
}
