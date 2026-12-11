import Foundation
import Network
import os

/// A minimal HTTP/1.1 server bound to 127.0.0.1, for the host MCP endpoint
/// (architecture §8.6) and test fixtures. Requests need a Content-Length body
/// (no chunked uploads); connections are kept alive.
public final class LoopbackHTTPServer: Sendable {
    public struct Request: Sendable {
        public var method: String
        public var path: String
        /// Lowercased names.
        public var headers: [String: String]
        public var body: Data
    }

    public struct Response: Sendable {
        public var status: Int
        public var headers: [String: String]
        public var body: Data

        public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        public static func text(_ status: Int, _ text: String, type: String = "text/plain; charset=utf-8") -> Response {
            Response(status: status, headers: ["Content-Type": type], body: Data(text.utf8))
        }
    }

    private final class ConnectionBox: Sendable {
        let connection: NWConnection
        private let activeTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

        init(_ connection: NWConnection) {
            self.connection = connection
        }

        func setTask(_ task: Task<Void, Never>?) {
            let old = activeTask.withLock { current -> Task<Void, Never>? in
                let prev = current
                current = task
                return prev
            }
            old?.cancel()
        }

        func cancel() {
            let task = activeTask.withLock { current -> Task<Void, Never>? in
                let prev = current
                current = nil
                return prev
            }
            task?.cancel()
            connection.cancel()
        }
    }

    public let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.veildawn.veil.http")
    private let connections = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: ConnectionBox]())
    private static let maxConnections = 64
    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 32 * 1024 * 1024
    private static let keepAliveIdleTimeout: TimeInterval = 30
    public static let defaultRequestReadTimeout: TimeInterval = 30

    public init(port: UInt16 = 0, requestReadTimeout: TimeInterval = LoopbackHTTPServer.defaultRequestReadTimeout, handler: @escaping @Sendable (Request) async -> Response) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        let failed = OSAllocatedUnfairLock(initialState: false)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed, .cancelled:
                failed.withLock { $0 = true }
                ready.signal()
            default: break
            }
        }
        let queue = queue
        let connections = connections
        listener.newConnectionHandler = { connection in
            let id = ObjectIdentifier(connection)
            let box = ConnectionBox(connection)
            let accepted = connections.withLock { active -> Bool in
                guard active.count < Self.maxConnections else { return false }
                active[id] = box
                return true
            }
            guard accepted else {
                connection.cancel()
                return
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .failed, .cancelled:
                    let removed = connections.withLock { $0.removeValue(forKey: id) }
                    removed?.setTask(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            Self.serve(box, buffer: Data(), queue: queue, requestDeadline: nil, requestReadTimeout: requestReadTimeout, handler: handler)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard !failed.withLock({ $0 }), let bound = listener.port?.rawValue else {
            listener.cancel()
            throw NWError.posix(.EADDRNOTAVAIL)
        }
        self.port = bound
    }

    public func stop() {
        listener.cancel()
        let active = connections.withLock { state -> [ConnectionBox] in
            defer { state.removeAll() }
            return Array(state.values)
        }
        active.forEach { $0.cancel() }
    }

    private enum ParseResult {
        case incomplete
        case request(Request, Data, Bool)
        case invalid(Int)
    }

    private static func serve(_ box: ConnectionBox, buffer: Data, queue: DispatchQueue,
                              requestDeadline: DispatchTime? = nil,
                              requestReadTimeout: TimeInterval = defaultRequestReadTimeout,
                              handler: @escaping @Sendable (Request) async -> Response) {
        let connection = box.connection
        switch parseFrame(buffer) {
        case let .request(request, rest, closeAfter):
            let task = Task {
                let response = await handler(request)
                guard !Task.isCancelled else { return }
                var head = "HTTP/1.1 \(response.status) \(reason(response.status))\r\n"
                var headers = response.headers
                headers["Content-Length"] = String(response.body.count)
                if headers["Connection"] == nil {
                    headers["Connection"] = closeAfter ? "close" : "keep-alive"
                }
                for (name, value) in headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
                head += "\r\n"
                let closing = closeAfter || headers.first(where: { $0.key.lowercased() == "connection" })?.value.lowercased() == "close"
                connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { error in
                    if error != nil || closing { box.cancel(); return }
                    let nextDeadline: DispatchTime? = rest.isEmpty ? nil : (.now() + requestReadTimeout)
                    serve(box, buffer: rest, queue: queue, requestDeadline: nextDeadline, requestReadTimeout: requestReadTimeout, handler: handler)
                })
            }
            box.setTask(task)
            return
        case let .invalid(status):
            let response = Response.text(status, reason(status))
            let head = "HTTP/1.1 \(status) \(reason(status))\r\nConnection: close\r\nContent-Length: \(response.body.count)\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
            connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in
                box.cancel()
            })
            return
        case .incomplete:
            break
        }
        let timeoutAt: DispatchTime = buffer.isEmpty
            ? (.now() + keepAliveIdleTimeout)
            : (requestDeadline ?? (.now() + requestReadTimeout))
        guard timeoutAt > .now() else {
            box.cancel()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: timeoutAt)
        timer.setEventHandler { box.cancel() }
        timer.resume()
        let activeDeadline: DispatchTime? = buffer.isEmpty ? nil : timeoutAt
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
            timer.cancel()
            guard error == nil else {
                box.cancel()
                return
            }
            guard let data, !data.isEmpty else {
                if complete {
                    box.cancel()
                } else {
                    serve(box, buffer: buffer, queue: queue, requestDeadline: activeDeadline, requestReadTimeout: requestReadTimeout, handler: handler)
                }
                return
            }
            var next = buffer
            next.append(data)
            guard next.count <= maxBodyBytes + maxHeaderBytes else { box.cancel(); return }
            serve(box, buffer: next, queue: queue, requestDeadline: activeDeadline ?? (.now() + requestReadTimeout), requestReadTimeout: requestReadTimeout, handler: handler)
        }
    }

    static func parse(_ buffer: Data) -> (Request, Data)? {
        guard case let .request(request, rest, _) = parseFrame(buffer) else { return nil }
        return (request, rest)
    }

    private static func parseFrame(_ buffer: Data) -> ParseResult {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeaderBytes ? .invalid(431) : .incomplete
        }
        guard buffer.distance(from: buffer.startIndex, to: end.lowerBound) <= maxHeaderBytes else {
            return .invalid(431)
        }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let startLine = lines.removeFirst()
        let start = startLine.split(separator: " ", omittingEmptySubsequences: false)
        guard start.count == 3, !start[0].isEmpty, !start[1].isEmpty, start[2].hasPrefix("HTTP/") else { return .invalid(400) }
        var headers: [String: String] = [:]
        var contentLength: Int?
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(400) }
            let rawName = line[..<colon]
            guard !rawName.isEmpty, !rawName.contains(where: \.isWhitespace) else { return .invalid(400) }
            let name = rawName.lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                guard !value.isEmpty, value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber),
                      let parsed = Int(value), parsed >= 0 else { return .invalid(400) }
                if let existing = contentLength, existing != parsed { return .invalid(400) }
                contentLength = parsed
            }
            if name == "transfer-encoding" { return .invalid(501) }
            if let existing = headers[name] {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }
        let length = contentLength ?? 0
        guard length <= maxBodyBytes else { return .invalid(413) }
        let bodyStart = end.upperBound
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= length else { return .incomplete }
        let bodyEnd = buffer.index(bodyStart, offsetBy: length)
        let connectionHeader = headers["connection"]?.lowercased()
        let closeAfter = connectionHeader == "close" || (start[2] == "HTTP/1.0" && connectionHeader != "keep-alive")
        let request = Request(method: String(start[0]), path: String(start[1]), headers: headers, body: Data(buffer[bodyStart..<bodyEnd]))
        return .request(request, Data(buffer[bodyEnd...]), closeAfter)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        case 431: "Request Header Fields Too Large"
        case 501: "Not Implemented"
        default: "Status"
        }
    }
}
