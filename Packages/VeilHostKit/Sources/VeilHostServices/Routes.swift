import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

/// What a VP call handler knows about its call (§11.3).
struct CallContext: Sendable {
    /// The idempotency key of a mutating call; empty for other calls.
    let commandID: String
    /// The kind of client that made the call.
    let peer: VPPeerKind
}

/// The host's VP call table: one typed handler per call operation (§11.3).
/// Decoding, encoding and the replay of mutating calls happen here, once, so a
/// handler only sees its declared request type and returns its response type.
struct HostRouter: Sendable {
    typealias Handler = @Sendable (HostContext, Data, CallContext) async throws -> [UInt8]

    struct Builder {
        fileprivate var handlers: [VPOperation: Handler] = [:]

        mutating func on<Request, Response>(_ op: VPOp<Request, Response>,
                                            _ handler: @escaping @Sendable (HostContext, Request, CallContext) async throws -> Response) {
            precondition(op.operation.shape == .call, "\(op.operation.rawValue) is a stream, not a call")
            precondition(handlers[op.operation] == nil, "\(op.operation.rawValue) is routed twice")
            handlers[op.operation] = { host, payload, call in
                try await handler(host, try Request(serializedBytes: payload), call).serializedBytes()
            }
        }
    }

    private let handlers: [VPOperation: Handler]

    init(_ register: (inout Builder) -> Void) {
        var builder = Builder()
        register(&builder)
        handlers = builder.handlers
    }

    /// Every call the host serves, grouped by feature.
    static let standard = HostRouter { routes in
        HostContext.registerHost(&routes)
        HostContext.registerOrchestration(&routes)
        HostContext.registerProjects(&routes)
        HostContext.registerThreads(&routes)
        HostContext.registerWorkspace(&routes)
        HostContext.registerProviders(&routes)
        ThreadToolRoutes.register(&routes)
        WorkspaceAutomationRoutes.register(&routes)
        HostContext.registerLibrary(&routes)
        InboundMCPRoutes.register(&routes)
        CollaborationRoutes.register(&routes)
        TaskRoutes.register(&routes)
        MobileRoutes.register(&routes)
        SurfaceRoutes.register(&routes)
        SurfaceDataRoutes.register(&routes)
        TerminalRoutes.register(&routes)
        ScheduleRoutes.register(&routes)
        TeamRoutes.register(&routes)
        HostContext.registerPhase3(&routes)
    }

    /// The operations with a handler, for the completeness test.
    var routedOperations: Set<VPOperation> { Set(handlers.keys) }

    func handler(for op: VPOperation) -> Handler? { handlers[op] }
}

extension CommandProcessor {
    /// Submits the command of a VP call under the call's idempotency key.
    func submit(_ command: Command, commandID: String, origin: Origin = .local, entryPoint: LocalEntryPoint = .local) async throws -> CommandReceipt {
        guard let id = CommandID(validating: commandID) else { throw DomainError(VPErrorCode.protocolMissingCommandID) }
        return try await submit(CommandEnvelope(id: id, origin: origin, issuedAt: Date(), command: command, entryPoint: entryPoint))
    }
}

extension HostContext {
    /// One VP call. A mutating call whose command id was already answered
    /// returns the recorded response without running again (§11.1).
    func call(_ op: VPOperation, payload: Data, commandID: String, peer: VPPeerKind = .unspecified) async throws -> [UInt8] {
        #if DEBUG
        guard developmentCalls.enter() else { throw DomainError(VPErrorCode.hostShuttingDown) }
        defer { developmentCalls.leave() }
        #endif
        guard let handler = HostRouter.standard.handler(for: op) else {
            throw DomainError(VPErrorCode.protocolUnknownOp, ["op": op.rawValue])
        }
        let context = CallContext(commandID: commandID, peer: peer)
        guard op.requiresCommandID else { return try await handler(self, payload, context) }
        return try await idempotent(op, commandID: commandID) { try await handler(self, payload, context) }
    }
}
