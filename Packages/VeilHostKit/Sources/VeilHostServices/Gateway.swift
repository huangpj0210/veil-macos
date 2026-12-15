import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilTransport
import VeilWorkspace

/// One VP connection: handshake, per-call authorization, calls and
/// subscriptions (§11). Mutating calls run strictly in arrival order; reads
/// and subscriptions run concurrently.
final class Connection: Sendable {
    let transport: any FrameTransport
    private let host: HostContext
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let commands: AsyncStream<VPRequest>.Continuation
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "gateway")
    private let surfaces: SurfaceStreams
    private let terminals: TerminalStreams

    private enum StreamSlot {
        case opening(UInt64)
        case running(UInt64, Task<Void, Never>)

        var gen: UInt64 {
            switch self {
            case let .opening(g), let .running(g, _): g
            }
        }

        var task: Task<Void, Never>? {
            switch self {
            case .opening: nil
            case let .running(_, t): t
            }
        }
    }

    /// Cancellation can arrive while a detached call task is being attached.
    /// The slot is registered before the task starts, so no completion/cancel
    /// interleaving can lose either the task handle or the cancellation.
    private final class CallSlot: Sendable {
        private struct State {
            var task: Task<Void, Never>?
            var cancelled = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func attach(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { state in
                if state.cancelled { return true }
                state.task = task
                return false
            }
            if shouldCancel { task.cancel() }
        }

        func cancel() {
            let task = state.withLock { state -> Task<Void, Never>? in
                state.cancelled = true
                return state.task
            }
            task?.cancel()
        }
    }

    private struct State {
        var hello: VPHello?
        var streams: [UInt64: StreamSlot] = [:]
        var calls: [UInt64: CallSlot] = [:]
        var nextGeneration: UInt64 = 0
        var closed = false
    }

    init(transport: any FrameTransport, host: HostContext) {
        self.transport = transport
        self.host = host
        surfaces = SurfaceStreams(host: host)
        terminals = TerminalStreams(host: host)
        let (stream, continuation) = AsyncStream<VPRequest>.makeStream()
        commands = continuation
        Task.detached { [self] in
            for await request in stream { await handleCall(request) }
        }
    }

    func run() async {
        do {
            for try await frame in transport.inbound { await handle(frame) }
        } catch {
            log.info("connection ended: \(String(describing: error), privacy: .public)")
        }
        close()
    }

    func close() {
        let (streams, calls) = state.withLock { state -> ([Task<Void, Never>], [CallSlot]) in
            state.closed = true
            defer {
                state.streams = [:]
                state.calls = [:]
            }
            return (state.streams.values.compactMap(\.task), Array(state.calls.values))
        }
        streams.forEach { $0.cancel() }
        calls.forEach { $0.cancel() }
        surfaces.closeAll()
        terminals.closeAll()
        commands.finish()
        transport.close()
    }

    private func handle(_ frame: VPFrame) async {
        switch frame.kind {
        case let .hello(hello):
            handshake(hello)
        case let .request(request):
            guard state.withLock({ $0.hello != nil }) else { return reject(request.id, VPErrorCode.protocolHelloRequired) }
            guard let op = VPOperation(rawValue: request.op) else { return reject(request.id, VPErrorCode.protocolUnknownOp, ["op": request.op]) }
            guard op.shape == .call else { return reject(request.id, VPErrorCode.protocolWrongShape, ["op": request.op]) }
            if op.requiresCommandID, CommandID(validating: request.commandID) == nil {
                return reject(request.id, VPErrorCode.protocolMissingCommandID)
            }
            if op.isOrdered {
                commands.yield(request)
            } else {
                let slot = CallSlot()
                let shouldRun = state.withLock { state in
                    guard !state.closed else { return false }
                    state.calls[request.id] = slot
                    return true
                }
                if shouldRun {
                    let task = Task.detached { [self] in
                        defer { removeCall(request.id, slot) }
                        await handleCall(request)
                    }
                    slot.attach(task)
                }
            }
        case let .streamOpen(open):
            openStream(open)
        case let .cancel(cancel):
            if cancel.isStream {
                endStream(cancel.id)
            } else {
                let slot = state.withLock { $0.calls.removeValue(forKey: cancel.id) }
                slot?.cancel()
            }
        case let .streamItem(item):
            // Client-sent items: a person's input on `surface.input` or `terminal.attach`.
            if !surfaces.received(item) {
                _ = terminals.received(item)
            }
        case let .streamCredit(credit):
            terminals.receivedCredit(credit)
        case let .mediaReport(report):
            surfaces.reported(report)
        case let .ping(ping):
            transport.send(.with { $0.pong = .with { $0.nonce = ping.nonce } })
        default:
            break
        }
    }

    private func handshake(_ hello: VPHello) {
        var reply = VPHello.with {
            $0.version = VPProtocol.current
            $0.kind = .host
            $0.appVersion = host.appVersion
            $0.hostID = host.hostID
            $0.schemaFingerprint = VPProtocol.schemaFingerprint
        }
        guard hello.schemaFingerprint == VPProtocol.schemaFingerprint else {
            reply.error = VPVeilError(code: VPErrorCode.protocolUnsupportedVersion,
                                      args: ["client": VPProtocol.shortFingerprint(hello.schemaFingerprint),
                                             "host": VPProtocol.shortFingerprint(VPProtocol.schemaFingerprint)])
            transport.send(.with { $0.hello = reply })
            transport.close()
            return
        }
        state.withLock { $0.hello = hello }
        transport.send(.with { $0.hello = reply })
    }

    private func reject(_ id: UInt64, _ code: String, _ args: [String: String] = [:]) {
        transport.send(.with { $0.response = .with { $0.id = id; $0.error = VPVeilError(code: code, args: args) } })
    }

    private func removeCall(_ id: UInt64, _ slot: CallSlot) {
        state.withLock { state in
            if state.calls[id] === slot { state.calls.removeValue(forKey: id) }
        }
    }

    private func handleCall(_ request: VPRequest) async {
        guard !Task.isCancelled else { return }
        let response: VPResponse
        do {
            let payload = try await host.call(VPOperation(rawValue: request.op)!, payload: request.payload, commandID: request.commandID,
                                              peer: state.withLock { $0.hello?.kind ?? .unspecified })
            response = .with { $0.id = request.id; $0.ok = Data(payload) }
        } catch is CancellationError {
            guard !Task.isCancelled else { return }
            log.error("\(request.op, privacy: .public) failed: cancellation propagated internally")
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.hostInternal) }
        } catch let error as DomainError {
            response = .with { $0.id = request.id; $0.error = VPMap.error(error) }
        } catch is BinaryDecodingError {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.protocolInvalidPayload, args: ["op": request.op]) }
        } catch {
            log.error("\(request.op, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.hostInternal) }
        }
        guard !Task.isCancelled else { return }
        let frame = VPFrame.with { $0.response = response }
        do {
            _ = try FrameCodec.encode(frame)
            transport.send(frame)
        } catch FrameCodec.Failure.frameTooLarge {
            log.error("\(request.op, privacy: .public) response exceeded max frame bytes")
            transport.send(.with {
                $0.response = .with {
                    $0.id = request.id
                    $0.error = VPVeilError(code: VPErrorCode.protocolFrameTooLarge)
                }
            })
        } catch {
            log.error("\(request.op, privacy: .public) encode failed: \(String(describing: error), privacy: .public)")
            transport.send(.with {
                $0.response = .with {
                    $0.id = request.id
                    $0.error = VPVeilError(code: VPErrorCode.hostInternal)
                }
            })
        }
    }

    // MARK: Streams

    private func openStream(_ open: VPStreamOpen) {
        let fail = { (code: String, args: [String: String]) in
            self.transport.send(.with { $0.streamEnd = .with { $0.sid = open.sid; $0.error = VPVeilError(code: code, args: args) } })
        }
        guard let op = VPOperation(rawValue: open.op) else { return fail(VPErrorCode.protocolUnknownOp, ["op": open.op]) }
        guard op.shape == .subscription || op.shape == .byteStream else { return fail(VPErrorCode.protocolWrongShape, ["op": open.op]) }
        enum ReserveResult {
            case ok(UInt64)
            case closed
            case noHello
            case duplicate
        }
        let reserved = state.withLock { state -> ReserveResult in
            if state.closed { return .closed }
            guard state.hello != nil else { return .noHello }
            guard state.streams[open.sid] == nil else { return .duplicate }
            state.nextGeneration &+= 1
            let gen = state.nextGeneration
            state.streams[open.sid] = .opening(gen)
            return .ok(gen)
        }
        let gen: UInt64
        switch reserved {
        case let .ok(g): gen = g
        case .closed: return
        case .noHello: return fail(VPErrorCode.protocolHelloRequired, [:])
        case .duplicate: return fail(VPErrorCode.protocolDuplicateStream, [:])
        }
        if op == .terminalAttach {
            terminals.prepareStream(sid: open.sid)
        }
        if op == .surfaceInput {
            surfaces.prepareInput(sid: open.sid, payload: open.payload)
        }

        let send: StreamSender = { [transport] seq, message in
            let bytes: [UInt8] = try message.serializedBytes()
            let frame = VPFrame.with { $0.streamItem = .with { $0.sid = open.sid; $0.seq = seq; $0.payload = Data(bytes) } }
            do {
                _ = try FrameCodec.encode(frame)
            } catch FrameCodec.Failure.frameTooLarge {
                throw DomainError(VPErrorCode.protocolFrameTooLarge)
            }
            transport.send(frame)
        }
        let task = Task.detached { [self] in
            var failure: VPVeilError?
            do {
                switch op {
                case .shellSubscribe:
                    try await ShellSubscription(host: host, send: send).run(resume: open.resumeCursor, acknowledgeIdle: true)
                case .threadSubscribe:
                    let request = try VPThreadSubscribeRequest(serializedBytes: open.payload)
                    guard let threadID = ThreadID(validating: request.threadID) else {
                        throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
                    }
                    try await ThreadSubscription(host: host, threadID: threadID, window: Int(request.window == 0 ? 100 : min(request.window, 500)),
                                                 send: send).runThread(resume: open.resumeCursor)
                case .itemOutputSubscribe:
                    try await streamCommandOutput(payload: open.payload, send: send)
                case .surfaceWatch:
                    try await surfaces.watch(transport: transport, sid: open.sid, payload: open.payload) { seq, msg in
                        try? send(seq, msg)
                    }
                case .surfaceInput:
                    try await surfaces.input(sid: open.sid, payload: open.payload)
                case .terminalAttach:
                    try await terminals.attach(sid: open.sid, payload: open.payload, initialCredit: open.initialCredit, send: send)
                case .providerSetupSubscribe:
                    let request = try VPProviderSetupSubscribeRequest(serializedBytes: open.payload)
                    guard let instanceID = InstanceID(validating: request.instanceID) else {
                        throw DomainError(VPErrorCode.invalidArgument, ["field": "instance_id"])
                    }
                    // Progress is live only: every (re)subscription starts with a snapshot.
                    var seq: UInt64 = 0
                    for await update in await host.setup.watch(instanceID) {
                        try Task.checkCancellation()
                        seq += 1
                        try send(seq, update)
                    }
                case .scheduleSubscribe:
                    var seq: UInt64 = 0
                    for await update in await host.scheduledTasks.watch() {
                        try Task.checkCancellation()
                        seq += 1
                        try send(seq, update)
                    }
                case .teamSubscribe:
                    var seq: UInt64 = 0
                    _ = try VPTeamSubscribeRequest(serializedBytes: open.payload)
                    for await update in await host.team.watch() {
                        try Task.checkCancellation()
                        seq += 1
                        try send(seq, update)
                    }
                default:
                    break
                }
            } catch is CancellationError {
            } catch let error as DomainError {
                failure = VPMap.error(error)
            } catch {
                failure = VPVeilError(code: VPErrorCode.hostInternal)
            }
            guard !Task.isCancelled else { return }
            transport.send(.with { $0.streamEnd = .with { $0.sid = open.sid; if let failure { $0.error = failure } } })
            state.withLock { state in
                if state.streams[open.sid]?.gen == gen {
                    state.streams.removeValue(forKey: open.sid)
                }
            }
        }
        let shouldCancel = state.withLock { state -> Bool in
            guard !state.closed, state.streams[open.sid]?.gen == gen, !task.isCancelled else {
                if state.streams[open.sid]?.gen == gen {
                    state.streams.removeValue(forKey: open.sid)
                }
                return true
            }
            state.streams[open.sid] = .running(gen, task)
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    private func endStream(_ sid: UInt64) {
        let entry = state.withLock { $0.streams.removeValue(forKey: sid) }
        surfaces.closeStream(sid)
        terminals.closeStream(sid)
        entry?.task?.cancel()
    }

    private func streamCommandOutput(payload: Data, send: StreamSender) async throws {
        let request = try VPItemOutputSubscribeRequest(serializedBytes: payload)
        guard let itemID = ItemID(validating: request.itemID) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "item_id"])
        }
        guard let record = try host.store.item(itemID), record.item.kind == .command else {
            throw DomainError(VPErrorCode.itemNotFound, ["item": request.itemID])
        }
        if record.item.status != .inProgress {
            let stored: (data: Data, truncated: Bool) = {
                if let blobID = record.item.command?.outputBlobID,
                   let read = host.blobs.read(blobID: blobID, fileName: "output.txt", maxBytes: 256 * 1024) {
                    return read
                }
                let summary = record.item.command?.outputSummary ?? ""
                let raw = Data(summary.utf8)
                let limit = 256 * 1024
                if raw.count > limit {
                    return (Data(raw.suffix(limit)), true)
                }
                return (raw, false)
            }()
            try send(1, VPItemOutputUpdate.with {
                $0.chunk = stored.data
                $0.reset = true
                $0.done = true
                $0.truncated = stored.truncated
            })
            return
        }
        let sessionID: SessionID? = await host.processor.read { state in
            record.item.turnID.flatMap { state.turns[$0]?.sessionID }
        }
        guard let nativeID = record.item.nativeID, let sessionID else {
            try send(1, VPItemOutputUpdate.with {
                $0.reset = true
                $0.done = true
            })
            return
        }
        var seq: UInt64 = 0
        for await update in await host.commandOutput.watch(sessionID: sessionID, nativeItemID: nativeID) {
            try Task.checkCancellation()
            seq += 1
            try send(seq, update)
        }
    }
}
