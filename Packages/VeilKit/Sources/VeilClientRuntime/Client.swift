import Foundation
import os
import SwiftProtobuf
import VeilProtocol
import VeilTransport

/// A VP client over any transport (§11). Calls are one-shot; subscriptions
/// are streams of (seq, payload). The connection never retries anything on
/// its own: idempotency lives in each operation's `command_id` (§13.3).
public final class VPClient: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case closed
        case handshakeRejected(VPVeilError)
        case unexpectedFrame
        case frameTooLarge(Int)
    }

    public struct StreamItem: Sendable {
        public var seq: UInt64
        public var payload: Data
    }

    /// What a media stream delivers (§11.1): stream items, encoded frames and timed metadata.
    public enum MediaEvent: Sendable {
        case item(StreamItem)
        case frame(VPMediaFrame)
        case meta(VPMediaMeta)
    }

    private struct WeakMediaInbox: Sendable {
        weak var value: MediaInbox?
    }

    private final class MediaInbox: Sendable {
        private struct InboxState {
            weak var client: VPClient?
            var queue: [MediaEvent] = []
            var head = 0
            var bufferedVideoFrames = 0
            var latestConfig: VPMediaFrame?
            var configDelivered = false
            var awaitingKeyframe = false
            var droppedCount: UInt32 = 0
            var lastDeliveredPtsUs: Int64 = 0
            var lastReportAt: ContinuousClock.Instant?
            var waiter: CheckedContinuation<MediaEvent?, any Error>?
            var finished = false
            var error: (any Error)?
        }

        private static let maxBufferedVideoFrames = 2
        private static let reportThrottle: Duration = .milliseconds(60)

        let sid: UInt64
        private let state: OSAllocatedUnfairLock<InboxState>
        private var client: VPClient? { state.withLock(\.client) }

        init(sid: UInt64, client: VPClient) {
            self.sid = sid
            self.state = OSAllocatedUnfairLock(initialState: InboxState(client: client))
        }

        deinit {
            finish(throwing: nil)
            client?.cancel(stream: sid)
        }

        func push(_ event: MediaEvent) {
            enum Effect {
                case none
                case resume(CheckedContinuation<MediaEvent?, any Error>, MediaEvent)
                case report(pts: Int64, backlog: UInt32)
            }

            let effect: Effect = state.withLock { state in
                guard !state.finished else { return .none }

                switch event {
                case .item, .meta:
                    if let waiter = state.waiter {
                        state.waiter = nil
                        return .resume(waiter, event)
                    }
                    state.queue.append(event)
                    return .none

                case let .frame(frame):
                    let isConfig = (frame.flags & 2) != 0
                    let isKeyframe = (frame.flags & 1) != 0

                    if isConfig {
                        state.latestConfig = frame
                        if state.awaitingKeyframe {
                            state.configDelivered = false
                            return .none
                        }
                        if let waiter = state.waiter {
                            state.waiter = nil
                            state.configDelivered = true
                            return .resume(waiter, .frame(frame))
                        }
                        state.queue.append(.frame(frame))
                        state.configDelivered = true
                        return .none
                    }

                    if isKeyframe {
                        if let waiter = state.waiter {
                            state.waiter = nil
                            state.awaitingKeyframe = false
                            state.droppedCount = 0
                            if !state.configDelivered, let config = state.latestConfig {
                                state.configDelivered = true
                                state.queue.append(.frame(frame))
                                state.bufferedVideoFrames += 1
                                return .resume(waiter, .frame(config))
                            }
                            state.lastDeliveredPtsUs = frame.ptsUs
                            return .resume(waiter, .frame(frame))
                        }

                        if state.bufferedVideoFrames > 0 || state.awaitingKeyframe {
                            _ = Self.purgeFrames(&state)
                        }
                        state.awaitingKeyframe = false
                        state.droppedCount = 0
                        if !state.configDelivered, let config = state.latestConfig {
                            state.queue.append(.frame(config))
                            state.configDelivered = true
                        }
                        state.queue.append(.frame(frame))
                        state.bufferedVideoFrames = 1
                        return .none
                    }

                    // Non-keyframe video frame (P-frame).
                    if state.awaitingKeyframe {
                        state.droppedCount &+= 1
                        let now = ContinuousClock.now
                        if let last = state.lastReportAt, now - last < Self.reportThrottle {
                            return .none
                        }
                        state.lastReportAt = now
                        return .report(pts: state.lastDeliveredPtsUs, backlog: state.droppedCount)
                    }

                    if let waiter = state.waiter {
                        state.waiter = nil
                        state.lastDeliveredPtsUs = frame.ptsUs
                        return .resume(waiter, .frame(frame))
                    }

                    if state.bufferedVideoFrames < Self.maxBufferedVideoFrames {
                        state.queue.append(.frame(frame))
                        state.bufferedVideoFrames += 1
                        return .none
                    }

                    // Consumer fell behind: drop queued stale video frames (keep item/meta) and request a keyframe.
                    let purged = Self.purgeFrames(&state)
                    state.configDelivered = false
                    state.awaitingKeyframe = true
                    state.droppedCount &+= UInt32(purged + 1)
                    state.lastReportAt = ContinuousClock.now
                    return .report(pts: state.lastDeliveredPtsUs, backlog: state.droppedCount)
                }
            }

            switch effect {
            case .none:
                break
            case let .resume(waiter, delivered):
                waiter.resume(returning: delivered)
            case let .report(pts, backlog):
                client?.reportMedia(stream: sid, lastRenderedPtsUs: pts, backlog: backlog)
            }
        }

        func next() async throws -> MediaEvent? {
            if Task.isCancelled {
                finish(throwing: CancellationError())
                client?.cancel(stream: sid)
                throw CancellationError()
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MediaEvent?, any Error>) in
                    enum Action {
                        case resume(MediaEvent?)
                        case fail(any Error)
                        case wait(report: (pts: Int64, backlog: UInt32)?)
                    }
                    let action: Action = state.withLock { state in
                        if state.head < state.queue.count {
                            let event = state.queue[state.head]
                            state.head += 1
                            if state.head == state.queue.count {
                                state.queue.removeAll(keepingCapacity: true)
                                state.head = 0
                            } else if state.head >= 32, state.head * 2 >= state.queue.count {
                                state.queue.removeFirst(state.head)
                                state.head = 0
                            }
                            if case let .frame(frame) = event, (frame.flags & 2) == 0 {
                                state.bufferedVideoFrames = max(0, state.bufferedVideoFrames - 1)
                                state.lastDeliveredPtsUs = frame.ptsUs
                            }
                            return .resume(event)
                        }
                        if state.finished {
                            if let error = state.error {
                                state.error = nil
                                return .fail(error)
                            }
                            return .resume(nil)
                        }
                        state.waiter = continuation
                        var report: (pts: Int64, backlog: UInt32)?
                        if state.awaitingKeyframe {
                            let now = ContinuousClock.now
                            if state.lastReportAt.map({ now - $0 >= .milliseconds(25) }) ?? true {
                                state.lastReportAt = now
                                report = (state.lastDeliveredPtsUs, max(1, state.droppedCount))
                            }
                        }
                        return .wait(report: report)
                    }
                    switch action {
                    case let .resume(event): continuation.resume(returning: event)
                    case let .fail(error): continuation.resume(throwing: error)
                    case let .wait(report):
                        if let report {
                            client?.reportMedia(stream: sid, lastRenderedPtsUs: report.pts, backlog: report.backlog)
                        }
                    }
                }
            } onCancel: {
                self.finish(throwing: CancellationError())
                self.client?.cancel(stream: self.sid)
            }
        }

        func finish(throwing error: (any Error)?) {
            let waiter = state.withLock { state -> CheckedContinuation<MediaEvent?, any Error>? in
                guard !state.finished else { return nil }
                state.finished = true
                state.error = error
                let pending = state.waiter
                state.waiter = nil
                return pending
            }
            if let waiter {
                if let error {
                    waiter.resume(throwing: error)
                } else {
                    waiter.resume(returning: nil)
                }
            }
        }

        private static func purgeFrames(_ state: inout InboxState) -> Int {
            var kept: [MediaEvent] = []
            kept.reserveCapacity(state.queue.count - state.head)
            var purgedVideo = 0
            for event in state.queue[state.head...] {
                if case let .frame(frame) = event {
                    if (frame.flags & 2) != 0 {
                        state.configDelivered = false
                    } else {
                        purgedVideo += 1
                    }
                    continue
                }
                kept.append(event)
            }
            state.queue = kept
            state.head = 0
            state.bufferedVideoFrames = 0
            return purgedVideo
        }
    }

    private struct State {
        var nextID: UInt64 = 1
        var calls: [UInt64: CheckedContinuation<VPResponse, any Error>] = [:]
        var streams: [UInt64: AsyncThrowingStream<StreamItem, any Error>.Continuation] = [:]
        var media: [UInt64: WeakMediaInbox] = [:]
        var inputs: Set<UInt64> = []
        var hello: CheckedContinuation<VPHello, any Error>?
        var readerTask: Task<Void, Never>?
        var closed = false
    }

    public let transport: any FrameTransport
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(transport: any FrameTransport) {
        self.transport = transport
        let readerTask = Task.detached { [weak self, transport] in
            do {
                for try await frame in transport.inbound {
                    guard let self else { break }
                    self.dispatch(frame)
                }
                self?.finish(Failure.closed)
            } catch {
                self?.finish(error)
            }
        }
        state.withLock { $0.readerTask = readerTask }
    }

    deinit {
        state.withLock { $0.readerTask }?.cancel()
        transport.close()
        finish(Failure.closed)
    }

    public var isClosed: Bool { state.withLock { $0.closed } }

    /// Sends Hello and waits for the host's reply.
    public func handshake(kind: VPPeerKind, appVersion: String, clientInstanceID: String = "") async throws -> VPHello {
        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VPHello, any Error>) in
                let rejection: (any Error)? = state.withLock { state in
                    if state.closed { return Failure.closed }
                    if state.hello != nil { return Failure.unexpectedFrame }
                    if Task.isCancelled { return CancellationError() }
                    state.hello = continuation
                    return nil
                }
                if let rejection { return continuation.resume(throwing: rejection) }
                transport.send(.with {
                    $0.hello = .with {
                        $0.version = VPProtocol.current
                        $0.schemaFingerprint = VPProtocol.schemaFingerprint
                        $0.kind = kind
                        $0.appVersion = appVersion
                        $0.clientInstanceID = clientInstanceID
                    }
                })
            }
        } onCancel: {
            let continuation = state.withLock { state -> CheckedContinuation<VPHello, any Error>? in
                defer { state.hello = nil }
                return state.hello
            }
            continuation?.resume(throwing: CancellationError())
        }
        if reply.hasError { throw Failure.handshakeRejected(reply.error) }
        guard reply.schemaFingerprint == VPProtocol.schemaFingerprint else {
            close()
            throw Failure.handshakeRejected(VPVeilError(code: VPErrorCode.protocolUnsupportedVersion,
                args: ["client": VPProtocol.shortFingerprint(VPProtocol.schemaFingerprint),
                       "host": VPProtocol.shortFingerprint(reply.schemaFingerprint)]))
        }
        return reply
    }

    /// One call with an empty request.
    public func call<Response>(_ op: VPOp<VPEmpty, Response>, commandID: String? = nil,
                               as _: Response.Type = Response.self) async throws -> Response {
        try await call(op, VPEmpty(), commandID: commandID)
    }

    /// One call. The operation fixes the request and response types (§11.3).
    /// Mutating ops get a fresh command id unless the caller passes one (pass
    /// the same id again to retry safely).
    public func call<Request, Response>(_ op: VPOp<Request, Response>, _ request: Request, commandID: String? = nil,
                                        as _: Response.Type = Response.self) async throws -> Response {
        let payload: Data = try request.serializedData()
        let command = op.operation.requiresCommandID ? (commandID ?? TypeID.make("cmd")) : ""
        let callID = state.withLock { state -> UInt64? in
            guard !state.closed else { return nil }
            defer { state.nextID += 1 }
            return state.nextID
        }
        guard let id = callID else { throw Failure.closed }
        let frame = VPFrame.with {
            $0.request = .with {
                $0.id = id
                $0.op = op.operation.rawValue
                $0.payload = payload
                $0.commandID = command
            }
        }
        do {
            _ = try FrameCodec.encode(frame)
        } catch let FrameCodec.Failure.frameTooLarge(bytes) {
            throw Failure.frameTooLarge(bytes)
        }
        let sendLock = OSAllocatedUnfairLock<(cancelled: Bool, sent: Bool)>(initialState: (false, false))
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VPResponse, any Error>) in
                let rejection: (any Error)? = state.withLock { state in
                    if state.closed { return Failure.closed }
                    if Task.isCancelled { return CancellationError() }
                    state.calls[id] = continuation
                    return nil
                }
                if let rejection {
                    return continuation.resume(throwing: rejection)
                }
                let shouldSend = sendLock.withLock { s -> Bool in
                    guard !s.cancelled, !Task.isCancelled else {
                        s.cancelled = true
                        return false
                    }
                    s.sent = true
                    return true
                }
                if shouldSend {
                    transport.send(frame)
                } else if let removed = state.withLock({ $0.calls.removeValue(forKey: id) }) {
                    removed.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let shouldSendCancel = sendLock.withLock { s -> Bool in
                s.cancelled = true
                return s.sent
            }
            if let continuation = state.withLock({ $0.calls.removeValue(forKey: id) }) {
                continuation.resume(throwing: CancellationError())
                if shouldSendCancel {
                    transport.send(.with { $0.cancel = .with { $0.id = id; $0.isStream = false } })
                }
            }
        }
        switch response.result {
        case let .ok(bytes): return try Response(serializedBytes: bytes)
        case let .error(error): throw VPRemoteError(error)
        case nil: return Response()
        }
    }

    /// Opens a subscription. Cancel by ending iteration or calling `cancel(stream:)`.
    public func subscribe(_ op: VPOperation, _ request: some Message = VPEmpty(), resume cursor: UInt64 = 0) -> (sid: UInt64, items: AsyncThrowingStream<StreamItem, any Error>) {
        let (stream, continuation) = AsyncThrowingStream<StreamItem, any Error>.makeStream()
        let payload: Data = (try? request.serializedData()) ?? Data()
        let sid = state.withLock { state -> UInt64? in
            guard !state.closed else { return nil }
            defer { state.nextID += 1 }
            state.streams[state.nextID] = continuation
            return state.nextID
        }
        guard let sid else {
            continuation.finish(throwing: Failure.closed)
            return (0, stream)
        }
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination { self?.cancel(stream: sid) }
        }
        transport.send(.with {
            $0.streamOpen = .with {
                $0.sid = sid
                $0.op = op.rawValue
                $0.payload = payload
                $0.resumeCursor = cursor
            }
        })
        return (sid, stream)
    }

    /// Opens a media stream such as `surface.watch`. Ends when iteration stops.
    public func watch(_ op: VPOperation, _ request: some Message) -> (sid: UInt64, events: AsyncThrowingStream<MediaEvent, any Error>) {
        let payload: Data = (try? request.serializedData()) ?? Data()
        let result: (sid: UInt64, inbox: MediaInbox)? = state.withLock { state in
            guard !state.closed else { return nil }
            let sid = state.nextID
            state.nextID += 1
            let inbox = MediaInbox(sid: sid, client: self)
            state.media[sid] = WeakMediaInbox(value: inbox)
            return (sid, inbox)
        }
        guard let (sid, inbox) = result else {
            return (0, AsyncThrowingStream { $0.finish(throwing: Failure.closed) })
        }
        let stream = AsyncThrowingStream<MediaEvent, any Error> {
            try await inbox.next()
        }
        transport.send(.with { $0.streamOpen = .with { $0.sid = sid; $0.op = op.rawValue; $0.payload = payload } })
        return (sid, stream)
    }

    /// Reports viewer backlog or decode recovery status to the host so a fresh keyframe can be emitted.
    public func reportMedia(stream sid: UInt64, lastRenderedPtsUs: Int64 = 0, backlog: UInt32) {
        guard state.withLock({ !$0.closed && $0.media[sid] != nil }) else { return }
        transport.send(.with {
            $0.mediaReport = .with {
                $0.sid = sid
                $0.lastRenderedPtsUs = lastRenderedPtsUs
                $0.backlog = backlog
            }
        })
    }

    /// Opens a client-to-host stream such as `surface.input`; send items with `send(input:_:)`.
    public func openInput(_ op: VPOperation, _ request: some Message) -> UInt64 {
        let payload: Data = (try? request.serializedData()) ?? Data()
        let sid = state.withLock { state -> UInt64? in
            guard !state.closed else { return nil }
            defer { state.nextID += 1 }
            state.inputs.insert(state.nextID)
            return state.nextID
        }
        guard let sid else { return 0 }
        transport.send(.with { $0.streamOpen = .with { $0.sid = sid; $0.op = op.rawValue; $0.payload = payload } })
        return sid
    }

    /// Opens a bidirectional credit-controlled byte stream such as `terminal.attach`.
    /// Delivers host items via `items`; send client items with `send(input:_:)`
    /// and replenish flow-control credit with `sendCredit(stream:bytes:)`.
    public func openByteStream(
        _ op: VPOperation,
        _ request: some Message,
        initialCredit: UInt64 = 512 * 1024
    ) -> (sid: UInt64, items: AsyncThrowingStream<StreamItem, any Error>) {
        let (stream, continuation) = AsyncThrowingStream<StreamItem, any Error>.makeStream()
        let payload: Data = (try? request.serializedData()) ?? Data()
        let sid = state.withLock { state -> UInt64? in
            guard !state.closed else { return nil }
            defer { state.nextID += 1 }
            let id = state.nextID
            state.streams[id] = continuation
            state.inputs.insert(id)
            return id
        }
        guard let sid else {
            continuation.finish(throwing: Failure.closed)
            return (0, stream)
        }
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination { self?.cancel(stream: sid) }
        }
        transport.send(.with {
            $0.streamOpen = .with {
                $0.sid = sid
                $0.op = op.rawValue
                $0.payload = payload
                $0.initialCredit = initialCredit
            }
        })
        return (sid, stream)
    }

    /// Grants additional receive credit to the host on an active byte stream.
    public func sendCredit(stream sid: UInt64, bytes: UInt64) {
        guard bytes > 0, state.withLock({ !$0.closed && $0.streams[sid] != nil }) else { return }
        transport.send(.with { $0.streamCredit = .with { $0.sid = sid; $0.bytes = bytes } })
    }

    public func send(input sid: UInt64, _ message: some Message) {
        guard state.withLock({ !$0.closed && $0.inputs.contains(sid) }), let payload = try? message.serializedData() else { return }
        let frame = VPFrame.with { $0.streamItem = .with { $0.sid = sid; $0.payload = payload } }
        guard (try? FrameCodec.encode(frame)) != nil else { return }
        transport.send(frame)
    }

    public func closeInput(_ sid: UInt64) {
        guard state.withLock({ $0.inputs.remove(sid) }) != nil else { return }
        transport.send(.with { $0.cancel = .with { $0.id = sid; $0.isStream = true } })
    }

    public func cancel(stream sid: UInt64) {
        enum Target {
            case stream(AsyncThrowingStream<StreamItem, any Error>.Continuation)
            case media(MediaInbox?)
        }
        let target: Target? = state.withLock { state in
            state.inputs.remove(sid)
            if let continuation = state.streams.removeValue(forKey: sid) { return .stream(continuation) }
            if let media = state.media.removeValue(forKey: sid) { return .media(media.value) }
            return nil
        }
        guard let target else { return }
        transport.send(.with { $0.cancel = .with { $0.id = sid; $0.isStream = true } })
        switch target {
        case let .stream(continuation): continuation.finish()
        case let .media(media): media?.finish(throwing: nil)
        }
    }

    public func close() {
        transport.close()
        finish(Failure.closed)
    }

    private func dispatch(_ frame: VPFrame) {
        switch frame.kind {
        case let .hello(hello):
            let continuation = state.withLock { state -> CheckedContinuation<VPHello, any Error>? in
                defer { state.hello = nil }
                return state.hello
            }
            continuation?.resume(returning: hello)
        case let .response(response):
            state.withLock { $0.calls.removeValue(forKey: response.id) }?.resume(returning: response)
        case let .streamItem(item):
            let (subscription, media) = state.withLock { ($0.streams[item.sid], $0.media[item.sid]?.value) }
            subscription?.yield(StreamItem(seq: item.seq, payload: item.payload))
            media?.push(.item(StreamItem(seq: item.seq, payload: item.payload)))
        case let .mediaFrame(frame):
            state.withLock { $0.media[frame.sid]?.value }?.push(.frame(frame))
        case let .mediaMeta(meta):
            state.withLock { $0.media[meta.sid]?.value }?.push(.meta(meta))
        case let .streamEnd(end):
            let (continuation, media) = state.withLock { state -> (AsyncThrowingStream<StreamItem, any Error>.Continuation?, MediaInbox?) in
                state.inputs.remove(end.sid)
                return (state.streams.removeValue(forKey: end.sid), state.media.removeValue(forKey: end.sid)?.value)
            }
            if end.hasError { continuation?.finish(throwing: VPRemoteError(end.error)) } else { continuation?.finish() }
            if end.hasError { media?.finish(throwing: VPRemoteError(end.error)) } else { media?.finish(throwing: nil) }
        case let .ping(ping):
            transport.send(.with { $0.pong = .with { $0.nonce = ping.nonce } })
        default:
            break
        }
    }

    private func finish(_ error: any Error) {
        let (calls, streams, hello, media) = state.withLock { state in
            state.closed = true
            defer {
                state.calls = [:]
                state.streams = [:]
                state.media = [:]
                state.inputs = []
                state.hello = nil
            }
            return (Array(state.calls.values), Array(state.streams.values), state.hello, state.media.values.compactMap(\.value))
        }
        media.forEach { $0.finish(throwing: error) }
        calls.forEach { $0.resume(throwing: error) }
        streams.forEach { $0.finish(throwing: error) }
        hello?.resume(throwing: error)
    }
}

/// Never include transport messages or untrusted payload bytes in the UI.
public enum SubscriptionFailure {
    public static func describe(_ error: Error?, operation: String) -> VPVeilError {
        if let remote = error as? VPRemoteError { return remote.error }
        switch error as? VPClient.Failure {
        case let .handshakeRejected(detail): return detail
        case .frameTooLarge: return .init(code: VPErrorCode.protocolFrameTooLarge)
        case .unexpectedFrame: return .init(code: VPErrorCode.protocolInvalidPayload, args: ["op": operation])
        default: return .init(code: VPErrorCode.connectionClosed)
        }
    }
}

/// Retain a command identity for an unchanged, unacknowledged form only.
/// No prompt, attachment or member metadata is written to disk.
public struct FormAttempt<Value: Equatable> {
    private var pending: (Value, String)?
    public init() {}
    public mutating func command(for value: Value) -> String {
        if let pending, pending.0 == value { return pending.1 }
        let id = TypeID.make("cmd")
        pending = (value, id)
        return id
    }
    public mutating func clear() { pending = nil }
}
