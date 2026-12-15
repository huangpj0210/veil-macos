import Foundation
import VeilEngine
import VeilProtocol
import VeilTransport

/// The VP calls of one feature, with exactly the host services they use.
struct InboundMCPRoutes {
    let dataDirectory: String
    let inboundMCP: InboundMCPService?
    let mcp: HostMCPServer?
    let mcpBridgeExecutable: String?

    init(_ host: HostContext) {
        dataDirectory = host.dataDirectory
        inboundMCP = host.inboundMCP
        mcp = host.mcp
        mcpBridgeExecutable = host.mcpBridgeExecutable
    }

    /// Routes for mcpInboundGet, mcpInboundPut, mcpInboundRotate.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.mcpInboundGet) { host, request, call in try await Self(host).handleMcpInboundGet(request, call) }
        routes.on(.mcpInboundPut) { host, request, call in try await Self(host).handleMcpInboundPut(request, call) }
        routes.on(.mcpInboundRotate) { host, request, call in try await Self(host).handleMcpInboundRotate(request, call) }
    }

    /// The inbound MCP service and how an outside client reaches it (bridge command and endpoint).
    private func inboundMCPEndpoint() throws -> (service: InboundMCPService, url: String?, command: String, arguments: [String]) {
        guard let inboundMCP else { throw DomainError(VPErrorCode.mcpConnection) }
        var arguments = ["--inbound-mcp"]
        if dataDirectory != LocalEndpoint.dataDirectory {
            arguments.append(contentsOf: ["--data-dir", dataDirectory])
        }
        return (inboundMCP, mcp?.inboundURL, mcpBridgeExecutable ?? "veild", arguments)
    }

    func handleMcpInboundGet(_ request: VPInboundMcpRequest, _ call: CallContext) async throws -> VPInboundMcpStatus {
        let endpoint = try inboundMCPEndpoint()
        return await endpoint.service.status(includeToken: request.includeToken, endpointURL: endpoint.url,
                                             bridgeCommand: endpoint.command, bridgeArguments: endpoint.arguments)
    }

    func handleMcpInboundPut(_ request: VPInboundMcpRequest, _ call: CallContext) async throws -> VPInboundMcpStatus {
        let endpoint = try inboundMCPEndpoint()
        return try await endpoint.service.setAccessLevel(request.accessLevel, includeToken: request.includeToken, endpointURL: endpoint.url,
                                                         bridgeCommand: endpoint.command, bridgeArguments: endpoint.arguments)
    }

    func handleMcpInboundRotate(_ _: VPInboundMcpRequest, _ call: CallContext) async throws -> VPInboundMcpStatus {
        let endpoint = try inboundMCPEndpoint()
        return try await endpoint.service.rotateToken(endpointURL: endpoint.url, bridgeCommand: endpoint.command, bridgeArguments: endpoint.arguments)
    }
}
