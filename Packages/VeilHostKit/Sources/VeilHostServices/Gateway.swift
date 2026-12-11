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
    let origin: Origin
    let grantedScope: VPScope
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

    private struct State {
        var hello: VPHello?
        var scope: VPScope = .unspecified
        var streams: [UInt64: StreamSlot] = [:]
        var nextGeneration: UInt64 = 0
        var closed = false
    }

    init(transport: any FrameTransport, origin: Origin, scope: VPScope, host: HostContext) {
        self.transport = transport
        self.origin = origin
        grantedScope = scope
        self.host = host
        surfaces = SurfaceStreams(host: host, origin: origin)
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
        let streams = state.withLock { state -> [Task<Void, Never>] in
            state.closed = true
            defer { state.streams = [:] }
            return state.streams.values.compactMap(\.task)
        }
        streams.forEach { $0.cancel() }
        surfaces.closeAll()
        terminals.closeAll()
        commands.finish()
        transport.close()
    }

    private var scope: VPScope { state.withLock { $0.scope } }

    private func handle(_ frame: VPFrame) async {
        switch frame.kind {
        case let .hello(hello):
            handshake(hello)
        case let .request(request):
            guard state.withLock({ $0.hello != nil }) else { return reject(request.id, VPErrorCode.protocolHelloRequired) }
            guard let op = VPOperation(rawValue: request.op) else { return reject(request.id, VPErrorCode.protocolUnknownOp, ["op": request.op]) }
            guard op.shape == .call else { return reject(request.id, VPErrorCode.protocolWrongShape, ["op": request.op]) }
            guard scope.permits(op.requiredScope) else { return reject(request.id, VPErrorCode.notAuthorized, ["op": request.op]) }
            if op.requiresCommandID {
                guard CommandID(validating: request.commandID) != nil else { return reject(request.id, VPErrorCode.protocolMissingCommandID) }
                commands.yield(request)
            } else if Self.isOrderedMutation(op) {
                commands.yield(request)
            } else {
                Task.detached { [self] in await handleCall(request) }
            }
        case let .streamOpen(open):
            openStream(open)
        case let .cancel(cancel):
            if cancel.isStream { endStream(cancel.id) }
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
            $0.minClientVersion = VPProtocol.minimumClient
        }
        guard hello.version.major == VPProtocol.current.major else {
            reply.error = VPVeilError(code: VPErrorCode.protocolUnsupportedVersion,
                                      args: ["client": "\(hello.version.major).\(hello.version.minor)", "host": "\(VPProtocol.current.major)"])
            transport.send(.with { $0.hello = reply })
            transport.close()
            return
        }
        // Too-old clients stay connected read-only with an upgrade prompt (§11.4).
        let upgrade = hello.version < VPProtocol.minimumClient
        let scope = upgrade ? min(grantedScope, .readOnly) : grantedScope
        state.withLock {
            $0.hello = hello
            $0.scope = scope
        }
        reply.scope = scope
        reply.upgradeRequired = upgrade
        transport.send(.with { $0.hello = reply })
    }

    private func reject(_ id: UInt64, _ code: String, _ args: [String: String] = [:]) {
        transport.send(.with { $0.response = .with { $0.id = id; $0.error = VPVeilError(code: code, args: args) } })
    }

    private func handleCall(_ request: VPRequest) async {
        let response: VPResponse
        do {
            let payload = try await host.call(VPOperation(rawValue: request.op)!, payload: request.payload, commandID: request.commandID, origin: origin)
            response = .with { $0.id = request.id; $0.ok = Data(payload) }
        } catch let error as DomainError {
            response = .with { $0.id = request.id; $0.error = VPMap.error(error) }
        } catch is BinaryDecodingError {
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.protocolInvalidPayload, args: ["op": request.op]) }
        } catch {
            log.error("\(request.op, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            response = .with { $0.id = request.id; $0.error = VPVeilError(code: VPErrorCode.hostInternal) }
        }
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
        guard scope.permits(op.requiredScope) else { return fail(VPErrorCode.notAuthorized, ["op": open.op]) }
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
                    try await ShellSubscription(host: host, send: send).run(resume: open.resumeCursor)
                case .threadSubscribe:
                    let request = try VPThreadSubscribeRequest(serializedBytes: open.payload)
                    guard let threadID = ThreadID(validating: request.threadID) else {
                        throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
                    }
                    try await ThreadSubscription(host: host, threadID: threadID, window: Int(request.window == 0 ? 100 : min(request.window, 500)),
                                                 send: send).run(resume: open.resumeCursor)
                case .itemOutputSubscribe:
                    try await streamCommandOutput(payload: open.payload, send: send)
                case .surfaceWatch:
                    try await surfaces.watch(transport: transport, sid: open.sid, payload: open.payload, origin: origin) { seq, msg in
                        try? send(seq, msg)
                    }
                case .surfaceInput:
                    try await surfaces.input(sid: open.sid, payload: open.payload)
                case .terminalAttach:
                    try await terminals.attach(sid: open.sid, payload: open.payload, initialCredit: open.initialCredit, send: send)
                case .providerSetupSubscribe:
                    guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized) }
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

    private static func isOrderedMutation(_ op: VPOperation) -> Bool {
        switch op {
        case .providerSetupInput, .blobPut, .surfaceOpen, .surfaceClose, .surfaceNavigate,
             .surfaceControl, .surfaceAdopt, .surfaceDialog, .surfaceConfigure,
             .terminalOpen, .terminalClose, .terminalResize:
            true
        default:
            false
        }
    }
}
