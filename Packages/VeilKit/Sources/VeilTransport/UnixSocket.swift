import Darwin
import Foundation
import os
import VeilProtocol

/// A VP connection over a stream file descriptor (a Unix domain socket).
/// All mutable state is confined to `queue`.
public final class FramedConnection: FrameTransport, @unchecked Sendable {
    public let inbound: AsyncThrowingStream<VPFrame, any Error>
    public let peer: PeerIdentity
    private let continuation: AsyncThrowingStream<VPFrame, any Error>.Continuation
    private let queue: DispatchQueue
    private let io: DispatchIO
    private var decoder: FrameDecoder
    private var pendingBytes = 0
    private var inFlightWrites = 0
    private var closeWorkItem: DispatchWorkItem?
    private var closed = false
    private let maxPendingBytes: Int
    private let maxFrameBytes: Int

    init(fd: Int32, peer: PeerIdentity, maxFrameBytes: Int = FrameCodec.defaultMaxFrameBytes, maxPendingBytes: Int = 64 << 20) {
        self.peer = peer
        self.maxPendingBytes = maxPendingBytes
        self.maxFrameBytes = maxFrameBytes
        decoder = FrameDecoder(maxFrameBytes: maxFrameBytes)
        queue = DispatchQueue(label: "com.veildawn.veil.transport.fd\(fd)")
        (inbound, continuation) = AsyncThrowingStream<VPFrame, any Error>.makeStream()
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
        io.setLimit(lowWater: 1)
        continuation.onTermination = { [weak self] _ in self?.close() }
        queue.async { self.startReading() }
    }

    deinit {
        io.close(flags: .stop)
    }

    private func startReading() {
        io.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.decoder.append(Data(data))
                do {
                    while let frame = try self.decoder.next() { self.continuation.yield(frame) }
                } catch {
                    self.finish(error)
                    return
                }
            }
            if error != 0 {
                self.finish(error == ECANCELED ? nil : TransportError.system("read", error))
            } else if done {
                self.finish(nil)
            }
        }
    }

    public func send(_ frame: VPFrame) {
        let bytes: Data
        do {
            bytes = try FrameCodec.encode(frame, maxFrameBytes: maxFrameBytes)
        } catch {
            queue.async { self.finish(error) }
            return
        }
        queue.async { [self] in
            guard !closed else { return }
            pendingBytes += bytes.count
            guard pendingBytes <= maxPendingBytes else {
                finish(TransportError.sendBufferOverflow)
                return
            }
            inFlightWrites += 1
            let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
            io.write(offset: 0, data: data, queue: queue) { [weak self] done, _, error in
                guard let self else { return }
                if done {
                    self.inFlightWrites -= 1
                }
                if error != 0 {
                    self.finish(error == ECANCELED ? nil : TransportError.system("write", error))
                    if done, self.closed, self.inFlightWrites == 0 {
                        self.closeIO()
                    }
                } else if done {
                    self.pendingBytes -= bytes.count
                    if self.closed, self.inFlightWrites == 0 {
                        self.closeIO()
                    }
                }
            }
        }
    }

    public func close() {
        queue.async { self.finish(nil, stopIO: false) }
    }

    private func closeIO() {
        closeWorkItem?.cancel()
        closeWorkItem = nil
        io.close(flags: .stop)
    }

    private func finish(_ error: (any Error)?, stopIO: Bool = true) {
        guard !closed else { return }
        closed = true
        if stopIO || inFlightWrites == 0 {
            closeIO()
        } else {
            // Strongly retain `self` until writes drain or the 2s timeout fires
            // so dropping the caller's last reference after `close()` does not abort flushing via `deinit`.
            let item = DispatchWorkItem {
                self.closeIO()
            }
            closeWorkItem = item
            queue.asyncAfter(deadline: .now() + .seconds(2), execute: item)
        }
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }
}

enum SocketAddress {
    static func make(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else { throw TransportError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    static func withSockaddr<T>(_ address: inout sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// The host's local endpoint. The socket lives in a directory only the user
/// can access, and every accepted peer must have the same uid (§12.2).
public final class UnixSocketListener: @unchecked Sendable {
    public let path: String
    public let connections: AsyncStream<FramedConnection>
    private let continuation: AsyncStream<FramedConnection>.Continuation
    private let fd: Int32
    private let source: DispatchSourceRead
    private let closed = OSAllocatedUnfairLock(initialState: false)
    private let log = Logger(subsystem: "com.veildawn.veil", category: "transport")

    public init(path: String) throws {
        self.path = path
        let directory = (path as NSString).deletingLastPathComponent
        var dirStat = stat()
        if lstat(directory, &dirStat) != 0 {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard chmod(directory, 0o700) == 0 else {
                throw TransportError.system("chmod", errno)
            }
        } else if dirStat.st_uid == geteuid() {
            guard (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                throw TransportError.system("lstat", EACCES)
            }
            guard (dirStat.st_mode & 0o022) == 0 || (dirStat.st_mode & mode_t(S_ISVTX)) != 0 else {
                throw TransportError.system("lstat", EACCES)
            }
        } else {
            var resolvedStat = stat()
            guard stat(directory, &resolvedStat) == 0,
                  (resolvedStat.st_mode & S_IFMT) == S_IFDIR,
                  resolvedStat.st_uid == 0,
                  (resolvedStat.st_mode & mode_t(S_ISVTX)) != 0 else {
                throw TransportError.system("lstat", EACCES)
            }
        }
        var pathStat = stat()
        if lstat(path, &pathStat) == 0 {
            guard (pathStat.st_mode & S_IFMT) == S_IFSOCK else {
                throw TransportError.addressInUse(path)
            }
            if (try? UnixSocketConnector.connectRaw(path: path)).map({ Darwin.close($0); return true }) == true {
                throw TransportError.addressInUse(path)
            }
            unlink(path)
        }

        var address = try SocketAddress.make(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TransportError.system("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let bound = SocketAddress.withSockaddr(&address) { bind(fd, $0, $1) }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw TransportError.system("bind", code)
        }
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw TransportError.system("chmod", code)
        }
        guard listen(fd, 64) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw TransportError.system("listen", code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.fd = fd
        (connections, continuation) = AsyncStream<FramedConnection>.makeStream()
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "com.veildawn.veil.transport.accept"))
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    private func acceptPending() {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == geteuid() else {
                log.error("rejected local peer with uid \(uid, privacy: .public)")
                Darwin.close(client)
                continue
            }
            var pid: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            let pidKnown = getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            continuation.yield(FramedConnection(fd: client, peer: PeerIdentity(.localUser(uid: uid, pid: pidKnown ? pid : nil))))
        }
    }

    public func close() {
        let shouldClose = closed.withLock { state -> Bool in
            defer { state = true }
            return !state
        }
        guard shouldClose else { return }
        source.cancel()
        continuation.finish()
        unlink(path)
    }

    deinit {
        close()
    }
}

public enum UnixSocketConnector {
    public static func connect(path: String) throws -> FramedConnection {
        let fd = try connectRaw(path: path)
        return FramedConnection(fd: fd, peer: PeerIdentity(.localUser(uid: geteuid(), pid: nil)))
    }

    static func connectRaw(path: String) throws -> Int32 {
        var address = try SocketAddress.make(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TransportError.system("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        while true {
            let result = SocketAddress.withSockaddr(&address) { Darwin.connect(fd, $0, $1) }
            if result == 0 { break }
            let code = errno
            if code == EINTR { continue }
            Darwin.close(fd)
            throw TransportError.system("connect", code)
        }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }
}
