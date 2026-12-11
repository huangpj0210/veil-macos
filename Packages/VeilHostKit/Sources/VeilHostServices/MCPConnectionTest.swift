import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

/// Explicit local action only. Discover tools, never invoke one.
enum MCPConnectionTest {
    private static let hello: JSONValue = ["protocolVersion": "2025-06-18", "capabilities": [:],
                                          "clientInfo": ["name": "veil", "version": "1"]]
    private static var failure: DomainError { DomainError(VPErrorCode.mcpConnection) }

    static func tools(_ server: SessionMCPServer, environment: [String: String],
                      observer: any ProcessObserver) async throws -> [String] {
        switch server.transport {
        case let .stdio(command, arguments, variables):
            guard let path = ExecutableLocator.find(command, path: environment["PATH"]) else { throw failure }
            let process = try ChildProcess(executable: path, arguments: arguments, environment: environment.merging(variables) { _, v in v },
                                           directory: environment["HOME"])
            observer.started(process.stamp, kind: "mcp-test", owner: server.name)
            let rpc = JSONRPCConnection(process: process, includeVersion: true)
            let drain = Task { for await _ in process.stderr {} }
            let reader = Task {
                for await message in rpc.incoming {
                    if case let .request(id, method, _) = message {
                        if method == "ping" { rpc.respond(id: id, result: [:]) }
                        else { rpc.respond(id: id, errorCode: -32601, message: "method_not_found") }
                    }
                }
            }
            defer { reader.cancel(); drain.cancel(); observer.exited(process.stamp) }
            do {
                let result = try await discover { method, params in
                    if method == "notifications/initialized" { rpc.notify(method, params); return [:] }
                    return try await rpc.request(method, params, timeout: .seconds(10))
                }
                await process.terminate(grace: .milliseconds(300))
                return result
            } catch {
                await process.terminate(grace: .milliseconds(300))
                throw error
            }
        case let .http(address, headers):
            guard let url = URL(string: address) else { throw failure }
            let config = URLSessionConfiguration.ephemeral
            if Self.isLoopbackHost(url.host) { config.connectionProxyDictionary = [:] }
            let session = URLSession(configuration: config, delegate: RejectMCPRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let deadline = ContinuousClock.now + .seconds(30)
            var sessionID: String?, version: String?, sequence: Int64 = 0
            func request() throws -> URLRequest {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw failure }
                let timeout = min(12.0, max(1.0, Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18))
                var r = URLRequest(url: url, timeoutInterval: timeout)
                for (key, value) in headers { r.setValue(value, forHTTPHeaderField: key) }
                r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
                r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                r.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
                r.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
                return r
            }
            let result = try await discover { method, params in
                sequence += 1
                let notify = method == "notifications/initialized"
                var r = try request()
                r.httpMethod = "POST"
                var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method), "params": params]
                if !notify { message["id"] = .int(sequence) }
                r.httpBody = try JSONValue.object(message).serialized()
                let (bytes, response) = try await session.bytes(for: r)
                guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw failure }
                if notify { return [:] }
                if method == "initialize" { sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id") }
                let sse = response.mimeType == "text/event-stream"
                var data = Data()
                var totalRead = 0
                for try await byte in bytes {
                    guard ContinuousClock.now < deadline else { throw failure }
                    totalRead += 1
                    guard totalRead <= 4 << 20 else { throw failure }
                    data.append(byte)
                    guard data.count <= 4 << 20 else { throw failure }
                    if sse, byte == 10 {
                        let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                        data.removeAll(keepingCapacity: true)
                        if line.hasPrefix("data:"), let value = try? JSONValue.parse(Data(line.dropFirst(5).utf8)),
                           value["id"]?.int == sequence {
                            data = try value.serialized()
                            break
                        }
                    }
                }
                let reply = try JSONValue.parse(data)
                guard reply["id"]?.int == sequence, let value = reply["result"] else { throw failure }
                if method == "initialize" { version = value["protocolVersion"]?.string }
                return value
            }
            if sessionID != nil, var end = try? request() {
                end.httpMethod = "DELETE"
                end.timeoutInterval = 2
                _ = try? await session.bytes(for: end)
            }
            return result
        }
    }

    private static func isLoopbackHost(_ raw: String?) -> Bool {
        guard var host = raw?.lowercased() else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int(part), (0...255).contains(value) else { return false }
            octets.append(value)
        }
        return octets[0] == 127
    }

    private static func discover(_ call: (String, JSONValue) async throws -> JSONValue) async throws -> [String] {
        let initResult = try await call("initialize", hello)
        guard initResult["protocolVersion"]?.string != nil else { throw failure }
        _ = try await call("notifications/initialized", [:])
        var names: [String] = [], cursors = Set<String>(), params: JSONValue = [:]
        repeat {
            let page = try await call("tools/list", params)
            guard let tools = page["tools"]?.array else { throw failure }
            names += tools.compactMap { $0["name"]?.string }.map { String($0.prefix(256)) }
            guard names.count <= 4096 else { throw failure }
            guard let next = page["nextCursor"]?.string, !next.isEmpty else { break }
            guard cursors.count < 32, cursors.insert(next).inserted else { throw failure }
            params = ["cursor": .string(next)]
        } while !Task.isCancelled
        return names.sorted()
    }
}
