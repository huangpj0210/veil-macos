import Foundation
import os
import VeilSurfaces
import VeilSystem

/// Pure-Swift Streamable HTTP MCP proxy used by compatibility entries (e.g.
/// Context7 remote HTTP and Figma Desktop local HTTP). Unwraps upstream SSE
/// (`text/event-stream`) and JSON responses into single-line JSON-RPC replies.
final class MCPStreamableHTTPProxy: Sendable {
    private struct State: Sendable {
        var sessionID: String?
        var protocolVersion: String?
        var closed = false
    }

    private static let discoveryMethods: Set<String> = ["initialize", "notifications/initialized", "ping", "tools/list"]
    private static let maxResponseBytes = 8 << 20

    private let upstreamURL: URL
    private let staticHeaders: [String: String]
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let session: URLSession

    init(upstreamURL: URL, staticHeaders: [String: String] = [:], bypassSystemProxy: Bool) {
        self.upstreamURL = upstreamURL
        self.staticHeaders = staticHeaders
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        if bypassSystemProxy {
            config.connectionProxyDictionary = [:]
        }
        self.session = URLSession(configuration: config, delegate: RejectMCPRedirects(), delegateQueue: nil)
    }

    func forward(messages: [JSON], isBatch: Bool, discoveryOnly: Bool) async -> LoopbackHTTPServer.Response {
        if state.withLock({ $0.closed }) {
            return errorResponse(for: messages, isBatch: isBatch, code: -32000, message: "session closed")
        }
        if discoveryOnly {
            var filtered: [JSON] = []
            var blockedReplies: [JSON] = []
            for message in messages {
                let method = message["method"]?.string ?? ""
                if Self.discoveryMethods.contains(method) {
                    filtered.append(message)
                } else if let id = message["id"], !id.isNull {
                    blockedReplies.append(HostMCPServer.error(id, -32601, "method not found"))
                }
            }
            if filtered.isEmpty {
                guard !blockedReplies.isEmpty else { return LoopbackHTTPServer.Response(status: 202) }
                return HostMCPServer.reply(isBatch ? .array(blockedReplies) : blockedReplies[0])
            }
            if !blockedReplies.isEmpty {
                let upstream = await forwardAllowed(filtered, isBatch: filtered.count > 1, discoveryOnly: true)
                guard upstream.status == 200, let parsed = try? JSON.parse(upstream.body) else {
                    return errorResponse(for: messages, isBatch: isBatch, code: -32601, message: "method not found")
                }
                let combined = (parsed.array ?? [parsed]) + blockedReplies
                return HostMCPServer.reply(isBatch ? .array(combined) : combined[0])
            }
        }
        return await forwardAllowed(messages, isBatch: isBatch, discoveryOnly: discoveryOnly)
    }

    private func forwardAllowed(_ messages: [JSON], isBatch: Bool, discoveryOnly: Bool) async -> LoopbackHTTPServer.Response {
        let expectedIDs = Set(messages.compactMap { msg -> String? in
            guard let id = msg["id"], !id.isNull else { return nil }
            return idKey(id)
        })
        let hasToolCall = messages.contains { $0["method"]?.string == "tools/call" }
        let timeout: TimeInterval = (discoveryOnly || !hasToolCall) ? 15 : 90
        let requestBody: Data = (isBatch ? JSON.array(messages) : messages[0]).data()

        var request = URLRequest(url: upstreamURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        for (key, value) in staticHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let snapshot = state.withLock { $0 }
        if let sid = snapshot.sessionID {
            request.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let ver = snapshot.protocolVersion {
            request.setValue(ver, forHTTPHeaderField: "MCP-Protocol-Version")
        }
        request.httpBody = requestBody

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return errorResponse(for: messages, isBatch: isBatch, code: -32000, message: "upstream invalid response")
            }
            if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
                state.withLock { $0.sessionID = sid }
            }
            guard (200..<300).contains(http.statusCode) else {
                return errorResponse(for: messages, isBatch: isBatch, code: -32000, message: "upstream HTTP \(http.statusCode)")
            }
            if expectedIDs.isEmpty {
                return LoopbackHTTPServer.Response(status: 202)
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? http.mimeType?.lowercased() ?? ""
            let replyJSON: JSON
            if contentType.contains("text/event-stream") {
                replyJSON = try await readSSE(bytes: bytes, expectedIDs: expectedIDs, isBatch: isBatch)
            } else {
                replyJSON = try await readJSON(bytes: bytes)
            }
            captureProtocolVersion(from: replyJSON)
            return HostMCPServer.reply(replyJSON)
        } catch {
            return errorResponse(for: messages, isBatch: isBatch, code: -32000, message: "upstream request failed")
        }
    }

    func close() async {
        let (alreadyClosed, sid, ver) = state.withLock { s -> (Bool, String?, String?) in
            let was = s.closed
            s.closed = true
            let sid = s.sessionID
            s.sessionID = nil
            return (was, sid, s.protocolVersion)
        }
        guard !alreadyClosed else { return }
        if let sid {
            var request = URLRequest(url: upstreamURL, timeoutInterval: 2)
            request.httpMethod = "DELETE"
            for (key, value) in staticHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
            if let ver {
                request.setValue(ver, forHTTPHeaderField: "MCP-Protocol-Version")
            }
            _ = try? await session.data(for: request)
        }
        session.invalidateAndCancel()
    }

    private func readJSON(bytes: URLSession.AsyncBytes) async throws -> JSON {
        var buffer = Data()
        for try await byte in bytes {
            guard buffer.count < Self.maxResponseBytes else { throw URLError(.dataLengthExceedsMaximum) }
            buffer.append(byte)
        }
        return try JSON.parse(buffer)
    }

    private func readSSE(bytes: URLSession.AsyncBytes, expectedIDs: Set<String>, isBatch: Bool) async throws -> JSON {
        var lineData = Data()
        var totalBytes = 0
        var eventDataLines: [String] = []
        var collected: [JSON] = []
        var matchedIDs = Set<String>()

        func flushEvent() -> Bool {
            guard !eventDataLines.isEmpty else { return false }
            let joined = eventDataLines.joined(separator: "\n")
            eventDataLines.removeAll(keepingCapacity: true)
            guard let parsed = try? JSON.parse(joined) else { return false }
            let items = parsed.array ?? [parsed]
            for item in items {
                guard let id = item["id"], !id.isNull else { continue }
                let key = idKey(id)
                if expectedIDs.contains(key) {
                    collected.append(item)
                    matchedIDs.insert(key)
                }
            }
            return matchedIDs == expectedIDs
        }

        for try await byte in bytes {
            totalBytes += 1
            guard totalBytes <= Self.maxResponseBytes else { throw URLError(.dataLengthExceedsMaximum) }
            if byte == 10 {
                let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                lineData.removeAll(keepingCapacity: true)
                if line.isEmpty {
                    if flushEvent() { break }
                } else if line.hasPrefix("data:") {
                    var payload = line.dropFirst(5)
                    if payload.first == " " { payload = payload.dropFirst() }
                    eventDataLines.append(String(payload))
                }
            } else {
                lineData.append(byte)
            }
        }
        if !lineData.isEmpty {
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix("data:") {
                var payload = line.dropFirst(5)
                if payload.first == " " { payload = payload.dropFirst() }
                eventDataLines.append(String(payload))
            }
        }
        _ = flushEvent()

        guard !collected.isEmpty else { throw URLError(.cannotParseResponse) }
        return isBatch ? .array(collected) : collected[0]
    }

    private func captureProtocolVersion(from reply: JSON) {
        let items = reply.array ?? [reply]
        for item in items {
            if let version = item["result"]?["protocolVersion"]?.string, !version.isEmpty {
                state.withLock { $0.protocolVersion = version }
                break
            }
        }
    }

    private func idKey(_ id: JSON) -> String { id.text }

    private func errorResponse(for messages: [JSON], isBatch: Bool, code: Int, message: String) -> LoopbackHTTPServer.Response {
        let replies = messages.compactMap { msg -> JSON? in
            guard let id = msg["id"], !id.isNull else { return nil }
            return HostMCPServer.error(id, code, message)
        }
        guard !replies.isEmpty else { return LoopbackHTTPServer.Response(status: 202) }
        return HostMCPServer.reply(isBatch ? .array(replies) : replies[0])
    }
}
