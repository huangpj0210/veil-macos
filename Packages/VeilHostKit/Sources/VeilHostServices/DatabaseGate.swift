import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilTransport

/// Minimal pre-engine VP listener served when an existing `host.sqlite` has an
/// incompatible data format version (doc 06 §6.6, HOST-08).
///
/// The engine never starts and no files on disk are touched until a local
/// client explicitly invokes `host.database.archive`. Every other call and
/// subscription immediately receives `host.database_incompatible` with the
/// found and expected versions and database path.
public final class IncompatibleDatabaseGate: Sendable {
    public let error: DatabaseFormatError
    public let appVersion: String
    private let listener: UnixSocketListener
    private let lease: HostLease
    private let archived = OSAllocatedUnfairLock(initialState: false)
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "dbgate")

    private init(error: DatabaseFormatError, appVersion: String, listener: UnixSocketListener, lease: HostLease) {
        self.error = error
        self.appVersion = appVersion
        self.listener = listener
        self.lease = lease
    }

    /// Starts the gate on `socketPath` and suspends until a client confirms
    /// archiving the old database (returning the backup path) or the task is
    /// cancelled. Releases the listener and lease before returning so the
    /// caller can immediately boot `VeilHost.start(...)` cleanly.
    public static func serveUntilArchived(
        error: DatabaseFormatError,
        dataDirectory: String,
        socketPath: String,
        appVersion: String
    ) async throws -> String {
        let data = DataDirectory(dataDirectory)
        let lease = try HostLease(path: data.path(DataDirectory.lock))
        let listener = try UnixSocketListener(path: socketPath)
        let gate = IncompatibleDatabaseGate(error: error, appVersion: appVersion, listener: listener, lease: lease)
        defer {
            listener.close()
            lease.release()
        }
        return try await gate.run()
    }

    /// Serves one frame transport in-process (for tests).
    public static func handle(
        transport: any FrameTransport,
        error: DatabaseFormatError,
        appVersion: String,
        onArchive: @escaping @Sendable () throws -> String
    ) async {
        var handshaked = false
        let incompatible = VPVeilError(
            code: VPErrorCode.hostDatabaseIncompatible,
            args: [
                "found": String(error.found),
                "expected": String(error.expected),
                "path": error.path,
            ]
        )
        do {
            for try await frame in transport.inbound {
                switch frame.kind {
                case let .hello(hello):
                    var reply = VPHello.with {
                        $0.version = VPProtocol.current
                        $0.kind = .host
                        $0.appVersion = appVersion
                        $0.hostID = "hst_incompatible"
                        $0.schemaFingerprint = VPProtocol.schemaFingerprint
                    }
                    if hello.schemaFingerprint != VPProtocol.schemaFingerprint {
                        reply.error = VPVeilError(
                            code: VPErrorCode.protocolUnsupportedVersion,
                            args: ["client": VPProtocol.shortFingerprint(hello.schemaFingerprint),
                                   "host": VPProtocol.shortFingerprint(VPProtocol.schemaFingerprint)]
                        )
                        transport.send(.with { $0.hello = reply })
                        transport.close()
                        return
                    }
                    handshaked = true
                    transport.send(.with { $0.hello = reply })
                case let .request(req):
                    guard handshaked else {
                        transport.send(.with { $0.response = .with { $0.id = req.id; $0.error = VPVeilError(code: VPErrorCode.protocolHelloRequired) } })
                        continue
                    }
                    if req.op == VPOperation.hostDatabaseArchive.rawValue {
                        do {
                            let backupPath = try onArchive()
                            let resp = VPHostDatabaseArchiveResponse.with { $0.archivedPath = backupPath }
                            let bytes = try resp.serializedData()
                            transport.send(.with { $0.response = .with { $0.id = req.id; $0.ok = bytes } })
                        } catch let err as DomainError {
                            transport.send(.with { $0.response = .with { $0.id = req.id; $0.error = VPMap.error(err) } })
                        } catch {
                            transport.send(.with { $0.response = .with { $0.id = req.id; $0.error = VPVeilError(code: VPErrorCode.hostInternal) } })
                        }
                    } else {
                        transport.send(.with { $0.response = .with { $0.id = req.id; $0.error = incompatible } })
                    }
                case let .streamOpen(open):
                    transport.send(.with {
                        $0.streamEnd = .with {
                            $0.sid = open.sid
                            $0.error = incompatible
                        }
                    })
                case let .ping(ping):
                    transport.send(.with { $0.pong = .with { $0.nonce = ping.nonce } })
                default:
                    break
                }
            }
        } catch {
            // Transport closed.
        }
        transport.close()
    }

    private func run() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Result<String, any Error>) -> Void = { result in
                let shouldResume = resumed.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                self.listener.close()
                continuation.resume(with: result)
            }
            Task.detached { [self] in
                for await connection in listener.connections {
                    if Task.isCancelled {
                        finish(.failure(CancellationError()))
                        break
                    }
                    Task.detached { [self] in
                        await Self.handle(
                            transport: connection,
                            error: error,
                            appVersion: appVersion,
                            onArchive: { [self] in
                                let first = archived.withLock { done -> Bool in
                                    guard !done else { return false }
                                    done = true
                                    return true
                                }
                                guard first else {
                                    throw DomainError(VPErrorCode.hostShuttingDown)
                                }
                                let backup = try EngineStore.archiveIncompatibleDatabase(at: error.path)
                                log.notice("archived incompatible database to \(backup, privacy: .public)")
                                Task.detached {
                                    try? await Task.sleep(for: .milliseconds(100))
                                    finish(.success(backup))
                                }
                                return backup
                            }
                        )
                    }
                }
            }
        }
    }
}
