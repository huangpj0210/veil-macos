import Darwin
import Foundation
import os
import Security
import VeilEngine
import VeilProtocol
import VeilSystem

struct OpenCodeHTTPError: Error, Sendable {
    var operation: String
    var status: Int?
    var body: String
    var detail: String

    var isNotFound: Bool {
        status == 404 || body.localizedCaseInsensitiveContains("NotFoundError")
    }

    var isUnauthorized: Bool {
        status == 401 || status == 403
    }
}

/// Incremental Server-Sent Events (SSE) parser that preserves blank lines
/// (Foundation's `AsyncBytes.lines` drops empty lines that delimit SSE events).
struct OpenCodeSSEParser: Sendable {
    private var lineBuffer = Data()
    private var dataLines: [String] = []
    private var dataBytes = 0
    private var eventOverflowed = false
    private static let maxLineBytes = 16 << 20
    /// Total bytes one logical SSE event may accumulate across its `data:` lines;
    /// the per-line cap alone cannot stop an endless stream of data lines.
    private static let maxEventBytes = 16 << 20

    mutating func feed(_ byte: UInt8) -> String? {
        if byte == 0x0A {
            return consumeLine()
        }
        if lineBuffer.count < Self.maxLineBytes {
            lineBuffer.append(byte)
        } else if !eventOverflowed {
            // Keep a nonempty buffer until the actual line ending. A truncated
            // line is neither a complete payload nor an event boundary.
            discardEvent()
        }
        return nil
    }

    mutating func feed(_ chunk: Data) -> [String] {
        var events: [String] = []
        for byte in chunk {
            if let event = feed(byte) {
                events.append(event)
            }
        }
        return events
    }

    mutating func finish() -> [String] {
        var events: [String] = []
        if !lineBuffer.isEmpty, let event = consumeLine() {
            events.append(event)
        }
        if !dataLines.isEmpty {
            let payload = dataLines.joined(separator: "\n")
            dataLines.removeAll()
            if !payload.isEmpty { events.append(payload) }
        }
        dataBytes = 0
        eventOverflowed = false
        return events
    }

    private mutating func discardEvent() {
        dataLines.removeAll()
        dataBytes = 0
        eventOverflowed = true
    }

    private mutating func appendDataLine(_ value: String) {
        guard !eventOverflowed else { return }
        dataBytes += value.utf8.count + 1
        if dataBytes > Self.maxEventBytes {
            // Drop the poisoned event entirely; accumulation resumes at the next one.
            discardEvent()
            return
        }
        dataLines.append(value)
    }

    private mutating func consumeLine() -> String? {
        if lineBuffer.last == 0x0D { lineBuffer.removeLast() }
        let line = String(decoding: lineBuffer, as: UTF8.self)
        lineBuffer.removeAll(keepingCapacity: true)
        if line.isEmpty {
            defer {
                dataBytes = 0
                eventOverflowed = false
            }
            guard !dataLines.isEmpty else { return nil }
            let payload = dataLines.joined(separator: "\n")
            dataLines.removeAll(keepingCapacity: true)
            return payload.isEmpty ? nil : payload
        }
        if line.hasPrefix(":") { return nil }
        if line.hasPrefix("data:") {
            var value = line.dropFirst(5)
            if value.first == " " { value = value.dropFirst() }
            appendDataLine(String(value))
        } else if line == "data" {
            appendDataLine("")
        }
        return nil
    }
}

/// HTTP + SSE client targeting a single OpenCode server and workspace directory.
struct OpenCodeClient: Sendable {
    let baseURL: URL
    let password: String?
    let directory: String
    let trace: ProtocolTrace?

    private static let httpSession: URLSession = makeLoopbackSession(requestTimeout: 30, resourceTimeout: 120)
    private static let sseSession: URLSession = makeLoopbackSession(requestTimeout: 3600, resourceTimeout: 86_400 * 7)
    /// Events repaired or dropped across this host's OpenCode servers.
    static let eventHealth = FrameHealth(driver: "opencode")

    private static func makeLoopbackSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        // Bypass macOS system HTTP proxies for loopback requests.
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config)
    }

    private var authorizationHeader: String? {
        guard let password, !password.isEmpty else { return nil }
        return "Basic " + Data("opencode:\(password)".utf8).base64EncodedString()
    }

    private func buildURL(path: String, query: [(String, String)] = [], includeDirectory: Bool = true) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw OpenCodeHTTPError(operation: path, status: nil, body: "", detail: "Invalid OpenCode base URL")
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        components.path = basePath + normalizedPath
        var items = components.queryItems ?? []
        if includeDirectory, !directory.isEmpty {
            items.append(URLQueryItem(name: "directory", value: directory))
        }
        for (name, value) in query {
            items.append(URLQueryItem(name: name, value: value))
        }
        if !items.isEmpty { components.queryItems = items }
        guard let url = components.url else {
            throw OpenCodeHTTPError(operation: path, status: nil, body: "", detail: "Failed to compose OpenCode URL")
        }
        return url
    }

    private func makeRequest(method: String, path: String, query: [(String, String)] = [],
                             body: JSONValue? = nil, includeDirectory: Bool = true,
                             timeout: TimeInterval? = nil) throws -> URLRequest {
        let url = try buildURL(path: path, query: query, includeDirectory: includeDirectory)
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        if let auth = authorizationHeader {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        if includeDirectory, !directory.isEmpty, directory.allSatisfy(\.isASCII) {
            request.setValue(directory, forHTTPHeaderField: "x-opencode-directory")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.serialized()
        }
        return request
    }

    func request(method: String, path: String, query: [(String, String)] = [],
                 body: JSONValue? = nil, includeDirectory: Bool = true,
                 timeout: TimeInterval? = nil) async throws -> (status: Int, data: Data) {
        let urlRequest = try makeRequest(method: method, path: path, query: query, body: body,
                                         includeDirectory: includeDirectory, timeout: timeout)
        if let trace {
            let summary: JSONValue = .object([
                "method": .string(method),
                "path": .string(path),
            ])
            if let data = try? summary.serialized() { trace.record(direction: "out", data) }
        }
        let (data, response) = try await Self.httpSession.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw OpenCodeHTTPError(operation: "\(method) \(path)", status: nil, body: "", detail: "Non-HTTP response")
        }
        return (http.statusCode, data)
    }

    @discardableResult
    func json(method: String, path: String, query: [(String, String)] = [],
              body: JSONValue? = nil, includeDirectory: Bool = true,
              timeout: TimeInterval? = nil) async throws -> JSONValue {
        let (status, data) = try await request(method: method, path: path, query: query,
                                               body: body, includeDirectory: includeDirectory, timeout: timeout)
        guard (200...299).contains(status) else {
            let text = String(decoding: data, as: UTF8.self)
            throw OpenCodeHTTPError(operation: "\(method) \(path)", status: status, body: text,
                                    detail: "HTTP \(status): \(text.prefix(400))")
        }
        if data.isEmpty { return .null }
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .null }
        // A message list can carry text the server cut mid-character.
        if let parsed = LenientJSON.parse(data) { return parsed.value }
        return try JSONValue.parse(data)
    }

    func subscribeEvents(onConnected: (@Sendable () -> Void)? = nil) -> AsyncThrowingStream<JSONValue, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = try makeRequest(method: "GET", path: "/event")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, response) = try await Self.sseSession.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw OpenCodeHTTPError(operation: "GET /event", status: nil, body: "", detail: "Non-HTTP SSE response")
                    }
                    guard (200...299).contains(http.statusCode) else {
                        var bodyData = Data()
                        for try await byte in bytes {
                            bodyData.append(byte)
                            if bodyData.count >= 4096 { break }
                        }
                        let text = String(decoding: bodyData, as: UTF8.self)
                        throw OpenCodeHTTPError(operation: "GET /event", status: http.statusCode, body: text,
                                                detail: "HTTP \(http.statusCode): \(text)")
                    }
                    onConnected?()
                    var parser = OpenCodeSSEParser()
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if let raw = parser.feed(byte) {
                            Self.emitParsedSSE(raw, trace: trace, continuation: continuation)
                        }
                    }
                    for raw in parser.finish() {
                        Self.emitParsedSSE(raw, trace: trace, continuation: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func emitParsedSSE(_ raw: String, trace: ProtocolTrace?,
                                      continuation: AsyncThrowingStream<JSONValue, Error>.Continuation) {
        let data = Data(raw.utf8)
        guard let value = eventHealth.parse(data) else { return }
        if let trace, value["type"]?.string != "message.part.delta" {
            trace.record(direction: "in", data)
        }
        continuation.yield(value)
    }
}

/// Manages a local `opencode serve` process bound to an ephemeral loopback port
/// with an in-memory per-process Basic password.
final class OpenCodeServerProcess: Sendable {
    let url: URL
    let password: String
    let version: String
    private let process: ChildProcess
    private let exitReporter: ProcessExitReporter
    private let drainTasks: [Task<Void, Never>]

    private init(url: URL, password: String, version: String, process: ChildProcess,
                 exitReporter: ProcessExitReporter, drainTasks: [Task<Void, Never>]) {
        self.url = url
        self.password = password
        self.version = version
        self.process = process
        self.exitReporter = exitReporter
        self.drainTasks = drainTasks
    }

    func client(directory: String, trace: ProtocolTrace? = nil) -> OpenCodeClient {
        OpenCodeClient(baseURL: url, password: password, directory: directory, trace: trace)
    }

    func terminate() async {
        await process.terminate(grace: .seconds(1))
        for task in drainTasks { task.cancel() }
        exitReporter.report()
    }

    func waitForExit() async -> Int32? {
        let code = await process.wait()
        exitReporter.report()
        return code
    }

    static func withTemporaryServer<T>(
        executable: String,
        environment: [String: String],
        directory: String,
        owner: String,
        observer: (any ProcessObserver)?,
        body: (OpenCodeServerProcess) async throws -> T
    ) async throws -> T {
        let server = try await start(executable: executable, environment: environment, directory: directory,
                                       owner: owner, observer: observer)
        do {
            let result = try await body(server)
            await server.terminate()
            return result
        } catch {
            await server.terminate()
            throw error
        }
    }

    static func start(
        executable: String,
        environment: [String: String],
        directory: String,
        owner: String,
        observer: (any ProcessObserver)?,
        startupTimeout: Duration = .seconds(30)
    ) async throws -> OpenCodeServerProcess {
        let port = try allocateLoopbackPort()
        let password = generatePassword()
        var launchEnv = environment
        launchEnv["OPENCODE_SERVER_PASSWORD"] = password
        if launchEnv["OPENCODE_CONFIG_CONTENT"] == nil {
            launchEnv["OPENCODE_CONFIG_CONTENT"] = "{}"
        }
        ensureLoopbackNoProxy(&launchEnv)

        let process: ChildProcess
        do {
            process = try ChildProcess(
                executable: executable,
                arguments: ["serve", "--hostname=127.0.0.1", "--port=\(port)"],
                environment: launchEnv,
                directory: directory,
                pipeStdin: false
            )
        } catch {
            throw ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "opencode", "reason": "spawn"])
        }

        observer?.started(process.stamp, kind: "opencode", owner: owner)
        let exitReporter = ProcessExitReporter(observer: observer, stamp: process.stamp)
        let stderrBuffer = StderrTailBuffer()
        let stderrTask = stderrBuffer.drain(process.stderr)

        let readyLock = OSAllocatedUnfairLock<Result<URL, any Error>?>(initialState: nil)
        let (readyStream, readyCont) = AsyncStream<Result<URL, any Error>>.makeStream(bufferingPolicy: .bufferingNewest(1))

        let stdoutTask = Task.detached {
            var lineBuffer = Data()
            var resolved = false
            for await chunk in process.stdout {
                if resolved { continue }
                lineBuffer.append(chunk)
                while let newline = lineBuffer.firstIndex(of: 0x0A) {
                    var rawLine = Data(lineBuffer[..<newline])
                    if rawLine.last == 0x0D { rawLine.removeLast() }
                    lineBuffer.removeSubrange(...newline)
                    let line = String(decoding: rawLine, as: UTF8.self)
                    if let parsed = parseServerURL(fromLine: line) {
                        resolved = true
                        let won = readyLock.withLock { state -> Bool in
                            guard state == nil else { return false }
                            state = .success(parsed)
                            return true
                        }
                        if won { readyCont.yield(.success(parsed)); readyCont.finish() }
                        break
                    }
                }
                if lineBuffer.count > 64 * 1024 {
                    lineBuffer = Data(lineBuffer.suffix(16 * 1024))
                }
            }
            if !resolved {
                let won = readyLock.withLock { state -> Bool in
                    guard state == nil else { return false }
                    state = .failure(ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "opencode", "reason": "startup"]))
                    return true
                }
                if won {
                    readyCont.yield(.failure(ProviderFailure(VPErrorCode.providerProcessExited, ["driver": "opencode", "reason": "startup"])))
                    readyCont.finish()
                }
            }
        }

        let timeoutTask = Task.detached {
            try? await Task.sleep(for: startupTimeout)
            let won = readyLock.withLock { state -> Bool in
                guard state == nil else { return false }
                state = .failure(ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "serve_timeout"]))
                return true
            }
            if won {
                readyCont.yield(.failure(ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "serve_timeout"])))
                readyCont.finish()
            }
        }

        var startupResult: Result<URL, any Error>?
        for await item in readyStream {
            startupResult = item
            break
        }
        timeoutTask.cancel()

        guard case let .success(url) = startupResult else {
            await process.terminate(grace: .milliseconds(500))
            // A server that never came up says why on stderr.
            await stderrBuffer.settle()
            stdoutTask.cancel()
            stderrTask.cancel()
            exitReporter.report()
            if case let .failure(error) = startupResult, let failure = error as? ProviderFailure {
                throw ProviderFailure(ProcessDiagnostics.attach(stderrBuffer, to: failure.error))
            }
            if case let .failure(error) = startupResult { throw error }
            throw ProviderFailure(ProcessDiagnostics.attach(stderrBuffer, to: DomainError(
                VPErrorCode.providerProcessExited, ["driver": "opencode", "reason": "startup"])))
        }

        do {
            let health = try await OpenCodeClient(baseURL: url, password: password, directory: directory, trace: nil)
                .json(method: "GET", path: "/global/health", includeDirectory: false, timeout: 5)
            guard health["healthy"]?.bool == true,
                  let versionText = health["version"]?.string,
                  let parsed = SemanticVersion(versionText) else {
                throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "health"])
            }
            return OpenCodeServerProcess(
                url: url,
                password: password,
                version: parsed.description,
                process: process,
                exitReporter: exitReporter,
                drainTasks: [stdoutTask, stderrTask]
            )
        } catch {
            await process.terminate(grace: .milliseconds(500))
            stdoutTask.cancel()
            stderrTask.cancel()
            exitReporter.report()
            throw error
        }
    }

    static func parseServerURL(fromLine line: String) -> URL? {
        let pattern = /(?i)server listening on\s+(https?:\/\/[^\s]+)/
        guard let match = line.firstMatch(of: pattern) else { return nil }
        return URL(string: String(match.1))
    }

    static func allocateLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "socket"])
        }
        defer { Darwin.close(fd) }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "bind"])
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard nameResult == 0 else {
            throw ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "opencode", "step": "getsockname"])
        }
        return UInt16(bigEndian: bound.sin_port)
    }

    private static func generatePassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func ensureLoopbackNoProxy(_ env: inout [String: String]) {
        for key in ["NO_PROXY", "no_proxy"] {
            let current = env[key] ?? ""
            var entries = current.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for host in ["127.0.0.1", "localhost"] where !entries.contains(host) {
                entries.append(host)
            }
            env[key] = entries.joined(separator: ",")
        }
    }
}
