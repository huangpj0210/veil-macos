import Foundation
import VeilEngine
import VeilProtocol
import VeilTransport

extension HostContext {
    func inboundMCPCall(_ op: VPOperation, payload: Data, commandID: String, origin: Origin) async throws -> [UInt8] {
        guard case .local = origin else {
            throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue])
        }
        guard let inboundMCP else {
            throw DomainError(VPErrorCode.mcpConnection)
        }
        let request = try VPInboundMcpRequest(serializedBytes: payload)
        let endpointURL = mcp?.inboundURL
        let bridgeCommand = mcpBridgeExecutable ?? "veild"
        var bridgeArguments = ["--inbound-mcp"]
        if dataDirectory != LocalEndpoint.dataDirectory {
            bridgeArguments.append(contentsOf: ["--data-dir", dataDirectory])
        }

        switch op {
        case .mcpInboundGet:
            let status = await inboundMCP.status(
                includeToken: request.includeToken,
                endpointURL: endpointURL,
                bridgeCommand: bridgeCommand,
                bridgeArguments: bridgeArguments
            )
            return try Self.encode(status)

        case .mcpInboundPut:
            return try await idempotent(op, commandID: commandID) {
                let status = try await inboundMCP.setAccessLevel(
                    request.accessLevel,
                    includeToken: request.includeToken,
                    endpointURL: endpointURL,
                    bridgeCommand: bridgeCommand,
                    bridgeArguments: bridgeArguments
                )
                return try Self.encode(status)
            }

        case .mcpInboundRotate:
            return try await idempotent(op, commandID: commandID) {
                let status = try await inboundMCP.rotateToken(
                    endpointURL: endpointURL,
                    bridgeCommand: bridgeCommand,
                    bridgeArguments: bridgeArguments
                )
                return try Self.encode(status)
            }

        default:
            throw DomainError(VPErrorCode.protocolUnknownOp, ["op": op.rawValue])
        }
    }
}
