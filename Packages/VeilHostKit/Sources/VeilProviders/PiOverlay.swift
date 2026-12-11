import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilSystem

/// Per-session `PI_CODING_AGENT_DIR` symlink overlay. Auth, settings, and skills
/// stay shared within the instance while isolating each session's bearer token
/// and MCP server set.
final class PiOverlay: Sendable {
    let directory: URL
    private let cleaned = OSAllocatedUnfairLock(initialState: false)

    init(environment: [String: String], servers: [SessionMCPServer]) throws {
        let fm = FileManager.default
        let isolated = environment["VEIL_AGENT_INSTANCE"] != nil
        let tempRoot: String
        if isolated {
            guard let isolatedTemp = environment["TMPDIR"], !isolatedTemp.isEmpty, isolatedTemp.hasPrefix("/") else {
                throw ProviderFailure(VPErrorCode.isolationFailed, ["driver": "pi"])
            }
            tempRoot = isolatedTemp
        } else {
            tempRoot = environment["TMPDIR"] ?? NSTemporaryDirectory()
        }
        let realAgentDir: String
        if let explicit = environment["PI_CODING_AGENT_DIR"], !explicit.isEmpty {
            if isolated {
                let home = try IsolatedStorage.verifiedHome(in: environment)
                realAgentDir = try IsolatedStorage.resolvePath(explicit, inside: home, isolated: true).path
            } else {
                realAgentDir = explicit
            }
        } else if isolated {
            throw ProviderFailure(VPErrorCode.isolationFailed, ["driver": "pi"])
        } else {
            let home = environment["HOME"] ?? NSHomeDirectory()
            realAgentDir = (home as NSString).appendingPathComponent(".pi/agent")
        }

        let overlay = URL(fileURLWithPath: tempRoot).appendingPathComponent("veil-pi-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: overlay, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        directory = overlay
        do {
            if fm.fileExists(atPath: realAgentDir) {
                for entry in try fm.contentsOfDirectory(atPath: realAgentDir) where entry != "mcp.json" {
                    let source = (realAgentDir as NSString).appendingPathComponent(entry)
                    let target = overlay.appendingPathComponent(entry).path
                    try fm.createSymbolicLink(atPath: target, withDestinationPath: source)
                }
            }

            let mergedConfig = try Self.mergedMCPConfig(realAgentDir: realAgentDir, servers: servers)
            let mcpFile = overlay.appendingPathComponent("mcp.json")
            guard fm.createFile(atPath: mcpFile.path, contents: try mergedConfig.serialized(),
                                attributes: [.posixPermissions: 0o600]) else {
                throw ProviderFailure(VPErrorCode.isolationFailed, ["driver": "pi"])
            }
        } catch {
            try? fm.removeItem(at: overlay)
            throw error
        }
    }

    deinit {
        cleanup()
    }

    func cleanup() {
        let shouldRemove = cleaned.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        if shouldRemove {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func mergedMCPConfig(realAgentDir: String, servers: [SessionMCPServer]) throws -> JSONValue {
        var root: [String: JSONValue] = [:]
        var mcpServers: [String: JSONValue] = [:]
        let existingURL = URL(fileURLWithPath: realAgentDir, isDirectory: true).appendingPathComponent("mcp.json")
        if let data = try IsolatedStorage.readRegularFile(existingURL, maxBytes: 1 << 20),
           !data.isEmpty,
           let parsed = try? JSONValue.parse(data),
           let existingObject = parsed.object {
            for (key, value) in existingObject where key != "mcpServers" {
                root[key] = value
            }
            if let existingServers = existingObject["mcpServers"]?.object {
                for (name, value) in existingServers where name.lowercased() != McpEndpoint.serverName {
                    mcpServers[name] = value
                }
            }
        }
        for server in servers {
            mcpServers[server.name] = PiMapping.mcpServerConfig(server)
        }
        root["mcpServers"] = .object(mcpServers)
        return .object(root)
    }
}
