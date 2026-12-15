import Foundation
import os

public struct CDPEvent: Sendable {
    public var method: String
    public var params: JSON
    /// The child session (an out-of-process iframe) the event came from; nil for the page itself.
    public var session: String?
}

public enum CDPError: Error, Sendable, Equatable {
    case closed
    case timeout(String)
    case remote(code: Int, message: String)
    /// A JavaScript dialog blocks the page: calls that need its renderer fail at once (§7.2.9).
    case dialogOpen
}

/// One page's DevTools channel through the kernel. Requests and replies are
/// matched by id; child sessions are addressed by `sessionId` (flattened mode).
/// The control layer never exposes this channel to agents (§7.2.11).
public final class DevToolsChannel: Sendable {
    public let page: Int
    private let transmit: @Sendable (Data) -> Void

    private struct Pending {
        var continuation: CheckedContinuation<JSON, any Error>
        var method: String
        var timer: Task<Void, Never>?
    }

    private struct State {
        var nextID = 1
        var pending: [Int: Pending] = [:]
        var listeners: [UUID: AsyncStream<CDPEvent>.Continuation] = [:]
        var closed = false
        var blocked = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(page: Int, transmit: @escaping @Sendable (Data) -> Void) {
        self.page = page
        self.transmit = transmit
    }

    /// Methods answered by the browser process itself, so a dialog does not block them.
    static func worksWhileBlocked(_ method: String) -> Bool {
        method.hasPrefix("Target.") || method.hasPrefix("Browser.") || method == "Page.getNavigationHistory"
    }

    public func call(_ method: String, _ params: JSON = [:], session: String? = nil, timeout: Duration = .seconds(15)) async throws -> JSON {
        try await call(method, params, session: session, timeout: timeout, admit: { send in send(); return true })
    }

    /// The admission check and transmission of a side effect must be one
    /// synchronous operation with respect to control revocation.
    func call(_ method: String, _ params: JSON, session: String? = nil, timeout: Duration,
              admit: @Sendable (_ send: @Sendable () -> Void) -> Bool) async throws -> JSON {
        let id: Int = try state.withLock { state in
            if state.closed { throw CDPError.closed }
            if state.blocked, !Self.worksWhileBlocked(method) { throw CDPError.dialogOpen }
            defer { state.nextID += 1 }
            return state.nextID
        }
        var message: [String: JSON] = ["id": JSON(id), "method": JSON(method), "params": params]
        if let session { message["sessionId"] = JSON(session) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum CallGate { case accepted, closed, blocked }
                let gate = state.withLock { state -> CallGate in
                    guard !state.closed, !Task.isCancelled else { return .closed }
                    guard !state.blocked || Self.worksWhileBlocked(method) else { return .blocked }
                    let timer = Task.detached { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled else { return }
                        self?.fail(id, CDPError.timeout(method))
                    }
                    state.pending[id] = Pending(continuation: continuation, method: method, timer: timer)
                    return .accepted
                }
                switch gate {
                case .accepted: break
                case .closed: return continuation.resume(throwing: CDPError.closed)
                case .blocked: return continuation.resume(throwing: CDPError.dialogOpen)
                }
                let data = JSON.object(message).data()
                if !admit({ transmit(data) }) { fail(id, .closed) }
            }
        } onCancel: {
            self.fail(id, CDPError.closed)
        }
    }

    private func fail(_ id: Int, _ error: CDPError) {
        guard let pending = state.withLock({ $0.pending.removeValue(forKey: id) }) else { return }
        pending.timer?.cancel()
        pending.continuation.resume(throwing: error)
    }

    /// A message from the kernel for this page.
    public func receive(_ data: Data) {
        guard let message = try? JSON.parse(data) else { return }
        if let id = message["id"]?.int {
            guard let pending = state.withLock({ $0.pending.removeValue(forKey: id) }) else { return }
            pending.timer?.cancel()
            if let error = message["error"] {
                pending.continuation.resume(throwing: CDPError.remote(code: error["code"]?.int ?? 0, message: error["message"]?.string ?? ""))
            } else {
                pending.continuation.resume(returning: message["result"] ?? [:])
            }
        } else if let method = message["method"]?.string {
            let event = CDPEvent(method: method, params: message["params"] ?? [:], session: message["sessionId"]?.string)
            for listener in state.withLock({ Array($0.listeners.values) }) { listener.yield(event) }
        }
    }

    /// Every event from now on, until the stream is dropped or the channel closes.
    public func events() -> AsyncStream<CDPEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<CDPEvent>.makeStream(bufferingPolicy: .bufferingNewest(10_000))
        continuation.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.listeners.removeValue(forKey: id) } }
        let closed = state.withLock { state -> Bool in
            if state.closed { return true }
            state.listeners[id] = continuation
            return false
        }
        if closed { continuation.finish() }
        return stream
    }

    /// While a dialog is open, in-flight and new renderer-bound calls fail with `dialogOpen`.
    public func setBlocked(_ blocked: Bool) {
        let failed = state.withLock { state -> [Pending] in
            state.blocked = blocked
            guard blocked else { return [] }
            let ids = state.pending.filter { !Self.worksWhileBlocked($0.value.method) }.map(\.key)
            return ids.compactMap { state.pending.removeValue(forKey: $0) }
        }
        for pending in failed {
            pending.timer?.cancel()
            pending.continuation.resume(throwing: CDPError.dialogOpen)
        }
    }

    public var isBlocked: Bool { state.withLock { $0.blocked } }

    public func failPending(_ error: CDPError = .closed) {
        let pending = state.withLock { state -> [Pending] in
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        for entry in pending {
            entry.timer?.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    public func close() {
        let (pending, listeners) = state.withLock { state -> ([Pending], [AsyncStream<CDPEvent>.Continuation]) in
            state.closed = true
            defer {
                state.pending = [:]
                state.listeners = [:]
            }
            return (Array(state.pending.values), Array(state.listeners.values))
        }
        for entry in pending {
            entry.timer?.cancel()
            entry.continuation.resume(throwing: CDPError.closed)
        }
        listeners.forEach { $0.finish() }
    }
}
