import Foundation
import VeilProtocol

/// Parse only the selected payload, never a CLI's account or global config file.
/// Keep header/env values out of the public server metadata.
public struct MCPImport: Sendable {
    public var server: VPMcpServer
    public var fields: [String: String]

    private struct Entry: Decodable {
        var name: String?
        var type: String?
        var command: String?
        var args: [String]?
        var env: [String: String]?
        var url: String?
        var headers: [String: String]?
        var http_headers: [String: String]?
    }
    private struct Envelope: Decodable {
        var mcpServers: [String: Entry]?
        var mcp_servers: [String: Entry]?
    }
    public enum Failure: Error { case invalid }

    public static func parse(_ text: String) throws -> [Self] {
        let data = Data(text.utf8)
        guard data.count < 1 << 20 else { throw Failure.invalid }
        guard let rawObject = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalid }
        let decoder = JSONDecoder()
        let outer = try? decoder.decode(Envelope.self, from: data)
        let entries: [String: Entry]
        let isSingleEntry: Bool
        if let outer, let map = outer.mcpServers ?? outer.mcp_servers,
           (rawObject["mcpServers"] is [String: Any] || rawObject["mcp_servers"] is [String: Any]),
           !rawObject.keys.contains(where: { key in
               guard key != "mcpServers" && key != "mcp_servers", let nested = rawObject[key] as? [String: Any] else { return false }
               return nested["command"] != nil || nested["url"] != nil
           }) {
            entries = map
            isSingleEntry = false
        } else {
            let valuesAreAllObjects = !rawObject.isEmpty && rawObject.values.allSatisfy { $0 is [String: Any] }
            let looksLikeSingleEntry = rawObject["command"] is String || rawObject["url"] is String
            if looksLikeSingleEntry && !valuesAreAllObjects {
                let entry = try decoder.decode(Entry.self, from: data)
                entries = [entry.name ?? "": entry]
                isSingleEntry = true
            } else {
                entries = try decoder.decode([String: Entry].self, from: data)
                isSingleEntry = false
            }
        }
        guard !entries.isEmpty else { throw Failure.invalid }
        return try entries.keys.sorted().map { name in
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (isSingleEntry || !trimmedName.isEmpty), let input = entries[name], (input.command == nil) != (input.url == nil) else {
                throw Failure.invalid
            }
            var server = VPMcpServer()
            server.enabled = true
            server.name = trimmedName
            let fields: [String: String]
            if let command = input.command {
                guard input.type == nil || input.type == "stdio", input.headers == nil, input.http_headers == nil,
                      !command.isEmpty, !Self.hasControlCharacters(command),
                      input.args?.contains(where: Self.hasControlCharacters) != true else { throw Failure.invalid }
                server.command = command
                server.arguments = input.args ?? []
                fields = input.env ?? [:]
            } else {
                guard input.type == nil || ["http", "streamable-http", "streamableHttp"].contains(input.type ?? ""),
                      input.env == nil, input.args == nil, let url = input.url, !url.isEmpty,
                      !Self.hasControlCharacters(url),
                      let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      parsed.host != nil,
                      input.headers == nil || input.http_headers == nil else { throw Failure.invalid }
                server.url = url
                fields = input.headers ?? input.http_headers ?? [:]
            }
            for (key, value) in fields {
                guard !key.isEmpty, !Self.hasControlCharacters(key), !value.contains("\r"), !value.contains("\n"), !value.contains("\0") else {
                    throw Failure.invalid
                }
            }
            server.secretKeys = fields.keys.sorted()
            return MCPImport(server: server, fields: fields)
        }
    }

    private static func hasControlCharacters(_ text: String) -> Bool {
        text.contains("\n") || text.contains("\r") || text.contains("\0")
    }
}
