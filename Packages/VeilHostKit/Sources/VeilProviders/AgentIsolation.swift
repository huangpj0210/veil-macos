import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// Isolation is versioned separately from wire compatibility. `version` is the
/// minimum CLI version verified to honor isolation (forward-compatible for
/// newer releases); versions below this baseline or unparseable versions are
/// rejected and must never fall through to a shared account.
public struct AgentIsolation: Sendable, Equatable {
    public var version: String
    public var skillDirectory: String
    public var stdio: Bool
    public var http: Bool
    public var homeDirectories: [String]
    public var homePathVariables: [String: String]
    public var cachePathVariables: [String: String]
    public var staticVariables: [String: String]
    public var usesShortSocketTempDir: Bool
    public var socketFileVariables: [String: String]

    public var minimumVersion: SemanticVersion? { SemanticVersion(version) }

    public init(_ version: String, _ skills: String, stdio: Bool = true, http: Bool = true,
                homeDirectories: [String] = [], homePathVariables: [String: String] = [:],
                cachePathVariables: [String: String] = [:], staticVariables: [String: String] = [:],
                usesShortSocketTempDir: Bool = false, socketFileVariables: [String: String] = [:]) {
        self.version = version
        skillDirectory = skills
        self.stdio = stdio
        self.http = http
        self.homeDirectories = homeDirectories
        self.homePathVariables = homePathVariables
        self.cachePathVariables = cachePathVariables
        self.staticVariables = staticVariables
        self.usesShortSocketTempDir = usesShortSocketTempDir
        self.socketFileVariables = socketFileVariables
    }

    public func supports(_ installed: SemanticVersion) -> Bool {
        guard let floor = minimumVersion else { return false }
        return installed >= floor
    }

    public func supports(_ installedVersion: String?) -> Bool {
        guard let installedVersion, let parsed = SemanticVersion(installedVersion) else { return false }
        return supports(parsed)
    }

    public static let profiles: [String: Self] = Dictionary(
        uniqueKeysWithValues: DriverRegistry.builtInDrivers().compactMap { driver in
            driver.descriptor.isolation.map { (driver.kind, $0) }
        }
    )

    static func rejected(_ context: ProbeContext, driver: String, version: SemanticVersion, path: String,
                         isolation: AgentIsolation? = nil) -> ProbeResult? {
        guard context.environment["VEIL_AGENT_INSTANCE"] != nil else { return nil }
        guard let profile = isolation ?? profiles[driver] else {
            return ProbeResult(state: .error, version: version.description, executablePath: path, capabilities: Capabilities(),
                               error: DomainError(VPErrorCode.isolationUnsupported, ["driver": driver, "version": version.description]))
        }
        guard profile.supports(version) else {
            return ProbeResult(state: .versionTooLow, version: version.description, executablePath: path, capabilities: Capabilities(),
                               error: DomainError(VPErrorCode.isolationUnsupported,
                                                  ["driver": driver, "version": version.description, "minimum": profile.version],
                                                  recovery: [.runSetup(instance: context.instanceID, driver: driver)]))
        }
        return nil
    }
}

/// Resolved only in memory, after the local user has enabled a server.
public struct SessionMCPServer: Sendable, Equatable {
    public enum Transport: Sendable, Equatable {
        case stdio(command: String, arguments: [String], environment: [String: String])
        case http(url: String, headers: [String: String])
    }
    public let name: String
    public let transport: Transport
    public let hostEndpoint: McpEndpoint?

    public init(name: String, transport: Transport, hostEndpoint: McpEndpoint? = nil) {
        self.name = name
        self.transport = transport
        self.hostEndpoint = hostEndpoint
    }

    private static func pairs(_ values: [String: String]) -> JSONValue {
        .array(values.sorted { $0.key < $1.key }.map { ["name": .string($0.key), "value": .string($0.value)] })
    }

    func acp(http: Bool) -> JSONValue? {
        switch transport {
        case let .stdio(command, arguments, environment):
            // Both ACP and ZCode 0.18.4 reject a 'type' key for stdio.
            return ["name": .string(name), "command": .string(command),
                    "args": .array(arguments.map(JSONValue.string)), "env": Self.pairs(environment)]
        case let .http(url, headers):
            if !http {
                if let stdio = hostEndpoint?.stdioServer(name: name) {
                    return stdio.acp(http: false)
                }
                return nil
            }
            return ["type": "http", "name": .string(name), "url": .string(url), "headers": Self.pairs(headers)]
        }
    }

    /// Wire schema used when serializing MCP servers into a native config map.
    enum MCPConfigFormat: Sendable {
        case standard
        case snakeCase
    }

    func config(format: MCPConfigFormat) -> JSONValue {
        let snakeCase = format == .snakeCase
        var value: [String: JSONValue]
        switch transport {
        case let .stdio(command, arguments, environment):
            value = ["command": .string(command), "args": .array(arguments.map(JSONValue.string)),
                     "env": .object(environment.mapValues(JSONValue.string))]
            if !snakeCase { value["type"] = "stdio" }
        case let .http(url, headers):
            value = ["url": .string(url), snakeCase ? "http_headers" : "headers": .object(headers.mapValues(JSONValue.string))]
            if !snakeCase { value["type"] = "http" }
        }
        if snakeCase && (name == McpEndpoint.serverName || hostEndpoint != nil) {
            value["startup_timeout_sec"] = 10
            value["tool_timeout_sec"] = 180
        }
        return .object(value)
    }
}

extension McpEndpoint {
    public static let serverName = "veil"

    public func httpServer(name: String) -> SessionMCPServer {
        .init(name: name, transport: .http(url: url, headers: ["Authorization": "Bearer " + token]), hostEndpoint: self)
    }

    /// A stdio-only peer launches the same signed veild in bridge mode.
    /// The session credential belongs to this MCP child, never the agent's shell or argv.
    public func stdioServer(name: String) -> SessionMCPServer? {
        guard let bridgeExecutable, bridgeExecutable.hasPrefix("/") else { return nil }
        return .init(name: name, transport: .stdio(command: bridgeExecutable, arguments: ["--mcp-bridge"],
            environment: ["VEIL_MCP_URL": url, "VEIL_MCP_TOKEN": token]), hostEndpoint: self)
    }

    public var httpServer: SessionMCPServer { httpServer(name: Self.serverName) }

    var stdioServer: SessionMCPServer? { stdioServer(name: Self.serverName) }
}

extension SessionRequest {
    private var userMCPServers: [SessionMCPServer] {
        externalMCP.filter { $0.name.lowercased() != McpEndpoint.serverName }
    }

    var allMCPServers: [SessionMCPServer] {
        userMCPServers + [mcp?.httpServer].compactMap { $0 }
    }

    func acpMCPServers(http: Bool) -> [JSONValue] {
        let builtin = http ? mcp?.httpServer : mcp?.stdioServer
        return (userMCPServers + [builtin].compactMap { $0 }).compactMap { $0.acp(http: http) }
    }

    func mcpConfiguration(format: SessionMCPServer.MCPConfigFormat) -> JSONValue {
        .object(Dictionary(allMCPServers.map { ($0.name, $0.config(format: format)) }, uniquingKeysWith: { _, last in last }))
    }
}
