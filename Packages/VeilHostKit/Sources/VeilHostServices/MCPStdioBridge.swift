import Darwin
import Foundation
import os
import VeilTransport

/// The stdio transport of the built-in MCP server (§8.6). This mode has no
/// database, VP connection, or access to another thread's MCP endpoint.
public enum MCPStdioBridge {
    enum Failure: Error { case configuration, requestTooLarge, transport }

    public static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["VEIL_MCP_URL"], let token = env["VEIL_MCP_TOKEN"] else { throw Failure.configuration }
        try await forward(address: address, token: token, input: .standardInput, output: .standardOutput)
    }

    public static func runInbound(dataDirectory: String? = nil) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let token = env["VEIL_MCP_TOKEN"], !token.isEmpty else { throw Failure.configuration }
        let root = dataDirectory.flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath } ?? LocalEndpoint.dataDirectory
        let file = InboundMCPService.discoveryFileURL(dataDirectory: root)
        guard let data = FileManager.default.contents(atPath: file.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let address = object["url"] as? String else {
            throw Failure.configuration
        }
        try await forward(address: address, token: token, input: .standardInput, output: .standardOutput)
    }

    static func forward(address: String, token: String, input: FileHandle, output: FileHandle, requestTimeout: TimeInterval = 3600) async throws {
        guard let url = URL(string: address), let port = url.port, (1...65535).contains(port),
              address == "http://127.0.0.1:\(port)/mcp" || address == "http://127.0.0.1:\(port)/inbound/mcp",
              token.wholeMatch(of: /[0-9a-f]{64}/) != nil
        else { throw Failure.configuration }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = max(86400, requestTimeout)
        let session = URLSession(configuration: config, delegate: RejectMCPRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let sessionIDBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        let unauthorizedBox = OSAllocatedUnfairLock(initialState: false)
        let writeLock = OSAllocatedUnfairLock(initialState: ())
        let (lines, stopReading) = readLines(from: input)

        @Sendable func sendLine(_ body: Data) async throws {
            var request = URLRequest(url: url, timeoutInterval: requestTimeout)
            request.httpMethod = "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let sessionID = sessionIDBox.withLock({ $0 }) {
                request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
            }
            request.httpBody = body
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    try writeErrorReply(for: body, to: output, lock: writeLock)
                    return
                }
                if http.statusCode == 401 {
                    unauthorizedBox.withLock { $0 = true }
                    stopReading()
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    try writeErrorReply(for: body, to: output, lock: writeLock)
                    return
                }
                if let id = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
                    sessionIDBox.withLock { $0 = id }
                }
                if !data.isEmpty {
                    try writeFrame(data, to: output, lock: writeLock)
                }
            } catch is CancellationError {
                return
            } catch let urlError as URLError where urlError.code == .cancelled {
                return
            } catch let failure as Failure {
                stopReading()
                throw failure
            } catch {
                if !unauthorizedBox.withLock({ $0 }) {
                    try writeErrorReply(for: body, to: output, lock: writeLock)
                }
            }
        }

        func isToolCall(_ body: Data) -> Bool {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let method = obj["method"] as? String else { return false }
            return method == "tools/call"
        }

        // Keep handshake/discovery calls ordered while dispatching `tools/call` concurrently
        // so long-running tools (e.g. veil_share wait=true) never head-of-line block ping or parallel calls.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for try await body in lines {
                if Task.isCancelled || unauthorizedBox.withLock({ $0 }) { break }
                if isToolCall(body) {
                    group.addTask { try await sendLine(body) }
                } else {
                    try await sendLine(body)
                    if unauthorizedBox.withLock({ $0 }) { break }
                }
            }
            if unauthorizedBox.withLock({ $0 }) {
                group.cancelAll()
            }
            try await group.waitForAll()
        }
    }

    private static func readLines(from input: FileHandle) -> (stream: AsyncThrowingStream<Data, any Error>, stop: @Sendable () -> Void) {
        let box = OSAllocatedUnfairLock<AsyncThrowingStream<Data, any Error>.Continuation?>(initialState: nil)
        let stream = AsyncThrowingStream<Data, any Error> { continuation in
            box.withLock { $0 = continuation }
            let fd = input.fileDescriptor
            let reader = Thread {
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 65_536)
                while true {
                    if box.withLock({ $0 == nil }) { return }
                    let count = chunk.withUnsafeMutableBytes { ptr in
                        Darwin.read(fd, ptr.baseAddress, ptr.count)
                    }
                    if count > 0 {
                        buffer.append(chunk, count: count)
                        while let newline = buffer.firstIndex(of: 10) {
                            let line = buffer[..<newline]
                            guard line.count <= 16 << 20 else {
                                box.withLock { c in defer { c = nil }; return c }?.finish(throwing: Failure.requestTooLarge)
                                return
                            }
                            let body = Data(line)
                            buffer.removeSubrange(...newline)
                            if !body.isEmpty {
                                _ = box.withLock { $0 }?.yield(body)
                            }
                        }
                        if buffer.count > 16 << 20 {
                            box.withLock { c in defer { c = nil }; return c }?.finish(throwing: Failure.requestTooLarge)
                            return
                        }
                    } else if count == 0 {
                        box.withLock { c in defer { c = nil }; return c }?.finish()
                        return
                    } else if errno == EINTR {
                        continue
                    } else {
                        box.withLock { c in defer { c = nil }; return c }?.finish(throwing: Failure.transport)
                        return
                    }
                }
            }
            reader.name = "com.veildawn.veil.mcp-stdio"
            reader.start()
        }
        let stop: @Sendable () -> Void = {
            box.withLock { c in defer { c = nil }; return c }?.finish()
        }
        return (stream, stop)
    }

    private static func writeFrame(_ data: Data, to output: FileHandle, lock: OSAllocatedUnfairLock<Void>) throws {
        try lock.withLock {
            try output.write(contentsOf: data)
            try output.write(contentsOf: Data([10]))
        }
    }

    private static func writeErrorReply(for requestLine: Data, to output: FileHandle, lock: OSAllocatedUnfairLock<Void>) throws {
        guard let parsed = try? JSONSerialization.jsonObject(with: requestLine) else { return }
        func replyObject(_ item: [String: Any]) -> [String: Any]? {
            guard let id = item["id"], !(id is NSNull) else { return nil }
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "host request failed"]]
        }
        let payload: Any
        if let single = parsed as? [String: Any] {
            guard let error = replyObject(single) else { return }
            payload = error
        } else if let batch = parsed as? [[String: Any]] {
            let errors = batch.compactMap(replyObject)
            guard !errors.isEmpty else { return }
            payload = errors
        } else {
            return
        }
        let encoded = try JSONSerialization.data(withJSONObject: payload)
        try writeFrame(encoded, to: output, lock: lock)
    }
}

final class RejectMCPRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
