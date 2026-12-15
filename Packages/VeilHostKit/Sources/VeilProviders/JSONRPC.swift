import Foundation
import os
import VeilEngine
import VeilSystem

private final class OnceAction: Sendable {
    private let action: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(_ action: @escaping @Sendable () -> Void) {
        self.action = OSAllocatedUnfairLock(initialState: action)
    }

    func run() {
        action.withLock { box -> (@Sendable () -> Void)? in
            defer { box = nil }
            return box
        }?()
    }

    deinit {
        run()
    }
}

/// JSON-RPC over newline-delimited JSON on a child process's stdio, as used by
/// `codex app-server` and ACP agents. The `jsonrpc` member is omitted unless
/// `includeVersion` is set (ACP requires it).
public final class JSONRPCConnection: Sendable {
    public enum Incoming: Sendable {
        case notification(method: String, params: JSONValue)
        case request(id: JSONValue, method: String, params: JSONValue)
        /// Prompt replies must not overtake preceding child results or text.
        case orderedReply(@Sendable () -> Void)
    }

    public struct RemoteError: Error, Sendable, Equatable {
        public var code: Int64
        public var message: String
        public var data: JSONValue?
    }

    public enum Failure: Error, Sendable, Equatable {
        case closed
        case timedOut(String)
    }

    public let incoming: AsyncStream<Incoming>
    private let incomingContinuation: AsyncStream<Incoming>.Continuation
    private let requests = PendingRequestTable<Int64>(makeID: { $0 }, closedError: { Failure.closed })
    private let pendingOrdered = OSAllocatedUnfairLock(initialState: [UUID: OnceAction]())
    private let channel: NDJSONChannel
    private let includeVersion: Bool
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "jsonrpc")
    /// Lines repaired or dropped on this connection.
    let frameHealth = FrameHealth(driver: "json-rpc")

    /// - Parameters:
    ///   - lines: inbound byte chunks (stdout); the connection splits them into lines.
    ///   - writer: writes one encoded line; returns false when the pipe is gone.
    public init(input: AsyncStream<Data>, writer: @escaping @Sendable (Data) -> Bool, includeVersion: Bool = false,
                trace: ProtocolTrace? = nil, onMaxLineExceeded: (@Sendable () -> Void)? = nil) {
        self.channel = NDJSONChannel(writer: writer, trace: trace)
        self.includeVersion = includeVersion
        (incoming, incomingContinuation) = AsyncStream<Incoming>.makeStream()
        incomingContinuation.onTermination = { [pendingOrdered] termination in
            guard case .cancelled = termination else { return }
            let remaining = pendingOrdered.withLock { box -> [OnceAction] in
                defer { box.removeAll() }
                return Array(box.values)
            }
            for action in remaining { action.run() }
        }
        channel.start(
            input: input,
            onLine: { [self] line in handle(line) },
            onMaxLineExceeded: { [log, onMaxLineExceeded] in
                log.error("json-rpc inbound line exceeded max size")
                onMaxLineExceeded?()
            },
            onEOF: { [self] in shutdown() }
        )
    }

    public convenience init(process: ChildProcess, includeVersion: Bool = false, trace: ProtocolTrace? = nil) {
        self.init(input: process.stdout, writer: { process.write($0) }, includeVersion: includeVersion, trace: trace,
                  onMaxLineExceeded: { Task.detached { await process.terminate(grace: .milliseconds(200)) } })
    }

    public var isClosed: Bool { requests.isClosed }

    private func handle(_ line: Data) {
        // A CLI can print a banner or a warning on stdout; that is not a frame.
        guard let message = frameHealth.parse(line), case let .object(object) = message else { return }
        if let method = object["method"]?.string {
            let params = object["params"] ?? .null
            if let id = object["id"], !id.isNull {
                incomingContinuation.yield(.request(id: id, method: method, params: params))
            } else {
                incomingContinuation.yield(.notification(method: method, params: params))
            }
            return
        }
        guard let id = object["id"]?.int else { return }
        guard let (pending, ordered) = requests.take(id) else { return }
        let resolve: @Sendable () -> Void = {
            if let error = object["error"], !error.isNull {
                pending.resume(throwing: RemoteError(code: error["code"]?.int ?? 0, message: error["message"]?.string ?? "", data: error["data"]))
            } else {
                pending.resume(returning: object["result"] ?? .null)
            }
        }
        guard ordered else { return resolve() }
        let key = UUID()
        let once = OnceAction { [pendingOrdered] in
            _ = pendingOrdered.withLock { $0.removeValue(forKey: key) }
            resolve()
        }
        pendingOrdered.withLock { $0[key] = once }
        if case .terminated = incomingContinuation.yield(.orderedReply({ once.run() })) {
            once.run()
        }
    }

    private func shutdown() {
        let (immediate, ordered) = requests.closePartitioned()
        for continuation in immediate {
            continuation.resume(throwing: Failure.closed)
        }
        if !ordered.isEmpty {
            let key = UUID()
            let once = OnceAction { [pendingOrdered] in
                _ = pendingOrdered.withLock { $0.removeValue(forKey: key) }
                for continuation in ordered {
                    continuation.resume(throwing: Failure.closed)
                }
            }
            pendingOrdered.withLock { $0[key] = once }
            if case .terminated = incomingContinuation.yield(.orderedReply({ once.run() })) {
                once.run()
            }
        }
        incomingContinuation.finish()
    }

    @discardableResult
    private func write(_ message: [String: JSONValue]) -> Bool {
        var message = message
        if includeVersion { message["jsonrpc"] = "2.0" }
        guard let encoded = try? JSONValue.object(message).serialized() else { return false }
        return channel.writeLine(encoded)
    }

    public func request(_ method: String, _ params: JSONValue = .object([:]), timeout: Duration = .seconds(60),
                        preservingNulls: Bool = false, orderedReply: Bool = false,
                        onQueued: (@Sendable () -> Void)? = nil) async throws -> JSONValue {
        let encodedParams = preservingNulls ? params : params.compacted
        return try await requests.send(timeout: timeout, ordered: orderedReply, timedOutError: { Failure.timedOut(method) }) { [self] id in
            let written = write(["id": .int(id), "method": .string(method), "params": encodedParams])
            onQueued?()
            return written
        }
    }

    public func notify(_ method: String, _ params: JSONValue? = nil, preservingNulls: Bool = false) {
        var message: [String: JSONValue] = ["method": .string(method)]
        if let params { message["params"] = preservingNulls ? params : params.compacted }
        write(message)
    }

    public func respond(id: JSONValue, result: JSONValue, preservingNulls: Bool = false) {
        _ = writeResponse(id: id, result: result, preservingNulls: preservingNulls)
    }

    func writeResponse(id: JSONValue, result: JSONValue, preservingNulls: Bool = false) -> Bool {
        write(["id": id, "result": preservingNulls ? result : result.compacted])
    }

    public func respond(id: JSONValue, errorCode: Int64, message: String) {
        write(["id": id, "error": ["code": .int(errorCode), "message": .string(message)]])
    }
}
