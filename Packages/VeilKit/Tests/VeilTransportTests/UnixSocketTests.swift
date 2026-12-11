import Foundation
import Testing
import VeilProtocol
@testable import VeilTransport

private func socketPath() -> String {
    // sun_path is 104 bytes: keep test sockets short.
    "/tmp/veil-test-\(UUID().uuidString.prefix(8)).sock"
}

private func ping(_ nonce: UInt64) -> VPFrame { .with { $0.ping = .with { $0.nonce = nonce } } }

@Suite struct UnixSocketTests {
    @Test func framesFlowBothWaysAndPeerIsVerified() async throws {
        let path = socketPath()
        let listener = try UnixSocketListener(path: path)
        defer { listener.close() }
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let client = try UnixSocketConnector.connect(path: path)
        var accepted = listener.connections.makeAsyncIterator()
        let server = try #require(await accepted.next())
        guard case let .localUser(uid, pid) = server.peer.kind else { Issue.record("unexpected peer"); return }
        #expect(uid == geteuid())
        #expect(pid == getpid())

        for nonce in 1...500 { client.send(ping(UInt64(nonce))) }
        var received: [UInt64] = []
        for try await frame in server.inbound {
            received.append(frame.ping.nonce)
            if received.count == 500 { break }
        }
        #expect(received == Array(1...500))

        let big = VPFrame.with { $0.response = .with { $0.id = 7; $0.ok = Data(repeating: 0xAB, count: 3 << 20) } }
        server.send(big)
        var clientFrames = client.inbound.makeAsyncIterator()
        let echoed = try #require(try await clientFrames.next())
        #expect(echoed == big)

        server.close()
        #expect(try await clientFrames.next() == nil)
    }

    @Test func secondListenerOnALiveSocketIsRefused() throws {
        let path = socketPath()
        let listener = try UnixSocketListener(path: path)
        defer { listener.close() }
        #expect(throws: TransportError.addressInUse(path)) { try UnixSocketListener(path: path) }
    }

    @Test func staleSocketFileIsReplaced() throws {
        let path = socketPath()
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        try #require(bytes.count <= cap)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dest in
                for (i, b) in bytes.enumerated() { dest[i] = b }
            }
        }
        let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        Darwin.close(fd)
        try #require(rc == 0)

        let second = try UnixSocketListener(path: path)
        second.close()
    }

    @Test func regularFileAtSocketPathIsNotUnlinked() throws {
        let path = socketPath()
        let marker = Data("keep".utf8)
        FileManager.default.createFile(atPath: path, contents: marker)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(throws: TransportError.addressInUse(path)) { try UnixSocketListener(path: path) }
        #expect(FileManager.default.contents(atPath: path) == marker)
    }

    @Test func listenerPreservesExistingDirectoryPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.sock").path
        let listener = try UnixSocketListener(path: path)
        listener.close()
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o755)
    }

    @Test func closeFlushesQueuedWritesBeforeStopping() async throws {
        let path = socketPath()
        let listener = try UnixSocketListener(path: path)
        defer { listener.close() }
        let connecting = Task { try await UnixSocketConnector.connect(path: path) }
        var accepted = listener.connections.makeAsyncIterator()
        guard let server = try await accepted.next() else { Issue.record("missing server connection"); return }
        let client = try await connecting.value

        let count = 50
        for nonce in 1...count {
            client.send(ping(UInt64(nonce)))
        }
        client.close()

        var received: [UInt64] = []
        for try await frame in server.inbound {
            if case let .ping(p)? = frame.kind { received.append(p.nonce) }
            if received.count == count { break }
        }
        #expect(received == Array(1...UInt64(count)))
        server.close()
    }

    @Test func closeFlushesQueuedWritesEvenWhenReferenceIsDropped() async throws {
        let path = socketPath()
        let listener = try UnixSocketListener(path: path)
        defer { listener.close() }
        let connecting = Task { try await UnixSocketConnector.connect(path: path) }
        var accepted = listener.connections.makeAsyncIterator()
        guard let server = try await accepted.next() else { Issue.record("missing server connection"); return }
        do {
            let client = try await connecting.value
            for nonce in 1...25 {
                client.send(ping(UInt64(nonce)))
            }
            client.close()
        }

        var received: [UInt64] = []
        for try await frame in server.inbound {
            if case let .ping(p)? = frame.kind { received.append(p.nonce) }
            if received.count == 25 { break }
        }
        #expect(received == Array(1...25))
        server.close()
    }

    @Test func overlongPathIsRejected() {
        let path = "/tmp/" + String(repeating: "x", count: 120)
        #expect(throws: TransportError.pathTooLong(path)) { try UnixSocketListener(path: path) }
    }

    @Test func malformedInputClosesTheConnection() async throws {
        let path = socketPath()
        let listener = try UnixSocketListener(path: path)
        defer { listener.close() }
        let fd = try UnixSocketConnector.connectRaw(path: path)
        var accepted = listener.connections.makeAsyncIterator()
        let server = try #require(await accepted.next())
        let garbage: [UInt8] = [0x7F, 0xFF, 0xFF, 0xFF]
        _ = garbage.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        await #expect(throws: FrameCodec.Failure.frameTooLarge(0x7FFF_FFFF)) {
            for try await _ in server.inbound {}
        }
        close(fd)
    }
}

@Suite struct InMemoryTransportTests {
    @Test func pairDeliversAndClosesBothEnds() async throws {
        let (a, b) = InMemoryTransport.pair()
        a.send(ping(1))
        var iterator = b.inbound.makeAsyncIterator()
        #expect(try await iterator.next()?.ping.nonce == 1)
        a.close()
        #expect(try await iterator.next() == nil)
    }
}
