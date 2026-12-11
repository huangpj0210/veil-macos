import Foundation

extension ActionRunner {
    static func parseDurationMs(_ args: JSON, default fallback: Int? = nil, max cap: Int = 10_000) throws -> Int? {
        guard let raw = args["durationMs"], !raw.isNull else { return fallback }
        guard let ms = raw.int, ms >= 0, ms <= cap else {
            throw StepFailure("invalid_argument", ["field": "durationMs", "expected": JSON("an integer between 0 and \(cap)")])
        }
        return ms
    }

    func sleepCancellable(milliseconds: Int) async throws {
        guard milliseconds > 0 else { return }
        var remaining = milliseconds
        while remaining > 0 {
            if isCancelled() { throw ActionCancelled() }
            let slice = min(remaining, 50)
            try await Task.sleep(for: .milliseconds(slice))
            remaining -= slice
        }
        if isCancelled() { throw ActionCancelled() }
    }

    /// Resolves which frame(s) match a `frame=<selector>` prefix (by iframe CSS selector, frame name, or URL substring).
    func matchingFrames(for selector: String) async -> [FrameRecord] {
        let all = driver.framesInSearchOrder
        guard let main = driver.mainFrame else { return [] }
        var matchedIDs = Set<String>()

        let cssSel = selector.hasPrefix("css=") ? String(selector.dropFirst(4)) : selector
        for parent in all {
            if let ids = try? await driver.elements("queryAll", frame: parent.id, [JSON(cssSel)]), !ids.isEmpty {
                for frame in all where frame.id != main.id {
                    if let owner = try? await driver.call("DOM.getFrameOwner", ["frameId": JSON(frame.id)], frame: parent.id, timeout: .seconds(2)),
                       let backend = owner["backendNodeId"]?.int, ids.contains(backend) {
                        matchedIDs.insert(frame.id)
                    }
                }
            }
        }
        if matchedIDs.isEmpty {
            let lowered = selector.lowercased()
            for frame in all where frame.id != main.id {
                if frame.url.lowercased().contains(lowered) || frame.id.lowercased() == lowered {
                    matchedIDs.insert(frame.id)
                }
            }
        }
        return all.filter { matchedIDs.contains($0.id) }
    }

    /// Filters resolved nodes by visibility and/or inner text for `>> visible` and `>> hasText=...`.
    func filterNodes(_ nodes: [ResolvedNode], hasText: String?, exactText: Bool, visible: Bool?) async throws -> [ResolvedNode] {
        var out: [ResolvedNode] = []
        for node in nodes {
            let result = try? await driver.helper(
                "nodeMatchesFilter",
                node: node.backendNodeID,
                frame: node.frame,
                [hasText.map { JSON($0) } ?? .null, JSON(exactText), JSON(visible == true)]
            )
            if result?.bool == true { out.append(node) }
        }
        return out
    }

    /// Runs extended step kinds (`check`, `uncheck`, `setChecked`, `selectText`, `paste`, `downloadMedia`).
    func runExtended(_ kind: String, _ args: JSON, target: (String) throws -> Locator, label: String?, modifiers: Int, deadline: ContinuousClock.Instant) async throws -> [String: JSON] {
        switch kind {
        case "check", "uncheck", "setChecked":
            let desired: Bool
            if kind == "setChecked" {
                guard let value = args["checked"]?.bool else {
                    throw StepFailure("invalid_argument", ["field": "checked", "expected": "a boolean"])
                }
                desired = value
            } else {
                desired = (kind == "check")
            }
            let locator = try target("target")
            let actionDeadline = min(deadline, .now + actionTimeout)
            let node = try await resolve(locator, for: .click, deadline: actionDeadline)
            let initial = try await driver.helper("checkedState", node: node.backendNodeID, frame: node.frame)
            guard initial["checkable"]?.bool == true else {
                throw StepFailure("not_actionable", ["reason": "not_checkable"])
            }
            if initial["checked"]?.bool == desired && initial["mixed"]?.bool != true {
                return ["checked": JSON(desired), "changed": false]
            }
            try await retrying(until: actionDeadline) { sent in
                let point = try await actionPoint(node, hitTest: true, purpose: .click)
                await emitCursor(point.x, point.y, kind, label)
                try await mouse("mouseMoved", point.x, point.y, modifiers: modifiers)
                try await checkHit(node, point)
                sent = true
                try await mouse("mousePressed", point.x, point.y, button: "left", clicks: 1, modifiers: modifiers)
                try await mouse("mouseReleased", point.x, point.y, button: "left", clicks: 1, modifiers: modifiers)
                cue(.pulse(x: point.x, y: point.y, kind: kind))
            }
            let after = try? await driver.helper("checkedState", node: node.backendNodeID, frame: node.frame)
            return ["checked": JSON(after?["checked"]?.bool ?? desired), "changed": true]

        case "selectText":
            guard let text = args["text"]?.string, !text.isEmpty else {
                throw StepFailure("invalid_argument", ["field": "text", "expected": "a non-empty string"])
            }
            let mode = args["mode"]?.string ?? "select"
            guard ["select", "before", "after"].contains(mode) else {
                throw StepFailure("invalid_argument", ["field": "mode", "expected": "select, before or after"])
            }
            let prefix = args["prefix"]?.string ?? ""
            let suffix = args["suffix"]?.string ?? ""
            let node = try await resolve(try target("target"), for: .fill, deadline: min(deadline, .now + actionTimeout))
            let point = try await actionPoint(node, hitTest: false, purpose: .fill)
            await emitCursor(point.x, point.y, "selectText", label)
            let res = try await driver.helper("selectText", node: node.backendNodeID, frame: node.frame, [JSON(text), JSON(prefix), JSON(suffix), JSON(mode)])
            if let error = res["error"]?.string {
                throw StepFailure("not_actionable", ["reason": JSON(error)])
            }
            return ["start": res["start"] ?? 0, "end": res["end"] ?? 0]

        case "paste":
            let format = args["format"]?.string ?? "text"
            guard ["text", "md", "html"].contains(format) else {
                throw StepFailure("invalid_argument", ["field": "format", "expected": "text, md or html"])
            }
            let rawText: String
            if let explicit = args["text"]?.string {
                rawText = explicit
            } else {
                let items = clipboardRead?() ?? []
                let plain = items.first?.entries.first(where: { $0.mimeType == "text/plain" })?.text
                let html = items.first?.entries.first(where: { $0.mimeType == "text/html" })?.text
                if format == "html", let html {
                    rawText = html
                } else if let plain {
                    rawText = plain
                } else if let any = items.first?.entries.first(where: { $0.text != nil })?.text {
                    rawText = any
                } else {
                    throw StepFailure("invalid_argument", ["field": "text", "expected": "text to paste, or write to virtual clipboard first"])
                }
            }
            let plain: String
            let html: String?
            switch format {
            case "html":
                plain = rawText.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                html = rawText
            case "md":
                plain = rawText
                html = Self.markdownToHTML(rawText)
            default:
                plain = rawText
                html = nil
            }
            if args["target"] != nil {
                let node = try await resolve(try target("target"), for: .fill, deadline: min(deadline, .now + actionTimeout))
                let point = try await actionPoint(node, hitTest: false, purpose: .fill)
                await emitCursor(point.x, point.y, "paste", label)
                let res = try await driver.helper("pasteInto", node: node.backendNodeID, frame: node.frame, [JSON(plain), html.map { JSON($0) } ?? .null])
                if let err = res["error"]?.string { throw StepFailure("not_actionable", ["reason": JSON(err)]) }
            } else if let main = driver.mainFrame {
                let res = try await driver.helper("pasteInto", frame: main.id, [.null, JSON(plain), html.map { JSON($0) } ?? .null])
                if let err = res["error"]?.string { throw StepFailure("not_actionable", ["reason": JSON(err)]) }
            }
            return ["format": JSON(format), "length": JSON(plain.count)]

        case "downloadMedia":
            return try await downloadMedia(args, target: target, label: label, deadline: deadline)

        default:
            throw StepFailure("invalid_argument", ["field": "step", "expected": "click, dblclick, hover, drag, fill, select, press, type, scroll, upload, dialog, wait, pointer, check, uncheck, setChecked, selectText, paste or downloadMedia"])
        }
    }

    func waitForDownloadEvent(timeoutLimit: ContinuousClock.Instant, afterSeq: Int) async throws -> [String: JSON] {
        var latest: DownloadRecord?
        while true {
            if isCancelled() { throw ActionCancelled() }
            if driver.dialog != nil { throw StepFailure("dialog_open") }
            let records = driver.downloads(after: afterSeq)
            if let finished = records.last(where: { $0.state == "complete" || $0.state == "cancelled" }) {
                if finished.state == "cancelled" {
                    throw StepFailure("navigation_failed", ["reason": "download_cancelled", "name": JSON(finished.name)])
                }
                return [
                    "download": [
                        "name": JSON(finished.name),
                        "path": JSON(finished.path),
                        "url": JSON(finished.url),
                        "state": JSON(finished.state),
                        "bytes": JSON(Int(finished.received > 0 ? finished.received : finished.total)),
                    ],
                ]
            }
            latest = records.last ?? latest
            guard ContinuousClock.now < timeoutLimit else {
                var details: [String: JSON] = ["url": JSON(driver.mainFrame?.url ?? driver.url), "title": JSON(driver.title)]
                if let latest { details["download"] = ["name": JSON(latest.name), "state": JSON(latest.state)] }
                throw StepFailure("timeout", details)
            }
            try await Task.sleep(for: .milliseconds(100))
            if isCancelled() { throw ActionCancelled() }
        }
    }

    private func downloadMedia(_ args: JSON, target: (String) throws -> Locator, label: String?, deadline: ContinuousClock.Instant) async throws -> [String: JSON] {
        let timeoutMs = max(1_000, min(args["timeoutMs"]?.int ?? 30_000, 120_000))
        let limit = min(deadline, .now + .milliseconds(timeoutMs))
        let resolvedURL: String
        if args["target"] != nil {
            let node = try await resolve(try target("target"), for: .any, deadline: min(limit, .now + actionTimeout))
            let point = try? await center(node)
            if let point { await emitCursor(point.x, point.y, "downloadMedia", label) }
            let raw = try await driver.helper("mediaSource", node: node.backendNodeID, frame: node.frame)
            guard let url = raw.string, !url.isEmpty else {
                throw StepFailure("not_actionable", ["reason": "no_media_source"])
            }
            resolvedURL = url
        } else if let x = args["x"]?.double, let y = args["y"]?.double, x.isFinite, y.isFinite, let main = driver.mainFrame {
            await emitCursor(x, y, "downloadMedia", label)
            let res = try await driver.helper("inspectPoint", frame: main.id, [JSON(x), JSON(y), true])
            guard let url = res.array?.first?["imageUrl"]?.string, !url.isEmpty else {
                throw StepFailure("not_actionable", ["reason": "no_media_source"])
            }
            resolvedURL = url
        } else {
            throw StepFailure("invalid_argument", ["field": "target", "expected": "target locator or x,y coordinates"])
        }

        if let host = URL(string: resolvedURL)?.host?.lowercased(), !host.isEmpty {
            try await allowDownloadSite?(resolvedURL)
        }
        guard let downloadsDir = downloadsDirectory else {
            throw StepFailure("invalid_argument", ["field": "downloadsDirectory"])
        }
        try FileManager.default.createDirectory(atPath: downloadsDir, withIntermediateDirectories: true)

        if resolvedURL.hasPrefix("data:") {
            let saved = try Self.saveDataURL(resolvedURL, into: downloadsDir)
            onDownloadSaved?(saved.name, saved.path, "data:...", saved.bytes)
            return ["download": ["name": JSON(saved.name), "path": JSON(saved.path), "url": JSON("data:..."), "bytes": JSON(saved.bytes)]]
        }
        guard let url = URL(string: resolvedURL), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw StepFailure("invalid_argument", ["field": "url", "expected": "http, https, or data URL"])
        }
        let (data, response) = try await Self.fetchValidatedData(
            from: url,
            timeoutSeconds: TimeInterval(timeoutMs) / 1000,
            maxBytes: 100 * 1024 * 1024,
            validateURL: { next in try await allowDownloadSite?(next) }
        )
        let suggested = response.suggestedFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = (suggested?.isEmpty == false ? suggested! : url.lastPathComponent)
        let safeName = Self.sanitizedFileName(rawName.isEmpty ? "media-download" : rawName)
        let destPath = Self.uniquePath(directory: downloadsDir, fileName: safeName)
        try data.write(to: URL(fileURLWithPath: destPath), options: .atomic)
        let finalName = (destPath as NSString).lastPathComponent
        onDownloadSaved?(finalName, destPath, resolvedURL, data.count)
        return ["download": ["name": JSON(finalName), "path": JSON(destPath), "url": JSON(resolvedURL), "bytes": JSON(data.count)]]
    }

    static func saveDataURL(_ raw: String, into directory: String) throws -> (name: String, path: String, bytes: Int) {
        guard let comma = raw.firstIndex(of: ",") else { throw StepFailure("invalid_argument", ["field": "url"]) }
        let meta = String(raw[raw.index(raw.startIndex, offsetBy: 5)..<comma])
        let payload = String(raw[raw.index(after: comma)...])
        let isBase64 = meta.contains(";base64")
        let mime = meta.split(separator: ";").first.map(String.init) ?? "application/octet-stream"
        let ext = mime.split(separator: "/").last.map { String($0).components(separatedBy: "+").first ?? "bin" } ?? "bin"
        let data: Data
        if isBase64 {
            guard let decoded = Data(base64Encoded: payload) else { throw StepFailure("invalid_argument", ["field": "url"]) }
            data = decoded
        } else {
            data = Data((payload.removingPercentEncoding ?? payload).utf8)
        }
        let dest = uniquePath(directory: directory, fileName: "media.\(sanitizedFileName(ext))")
        try data.write(to: URL(fileURLWithPath: dest), options: .atomic)
        return ((dest as NSString).lastPathComponent, dest, data.count)
    }

    static func sanitizedFileName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "download" : cleaned
    }

    static func uniquePath(directory: String, fileName: String) -> String {
        let fm = FileManager.default
        let candidate = (directory as NSString).appendingPathComponent(fileName)
        if !fm.fileExists(atPath: candidate) { return candidate }
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        for i in 1...1000 {
            let numbered = ext.isEmpty ? "\(stem)-\(i)" : "\(stem)-\(i).\(ext)"
            let path = (directory as NSString).appendingPathComponent(numbered)
            if !fm.fileExists(atPath: path) { return path }
        }
        return (directory as NSString).appendingPathComponent("\(UUID().uuidString)-\(fileName)")
    }

    static func markdownToHTML(_ markdown: String) -> String {
        let escaped = markdown
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return escaped
            .components(separatedBy: "\n\n")
            .map { "<p>\($0.replacingOccurrences(of: "\n", with: "<br>"))</p>" }
            .joined()
    }

    /// Downloads an HTTP/HTTPS resource while enforcing redirect limits, hop site checks, and a byte cap.
    static func fetchValidatedData(
        from url: URL,
        timeoutSeconds: TimeInterval,
        maxRedirects: Int = 5,
        maxBytes: Int,
        validateURL: @escaping @Sendable (String) async throws -> Void
    ) async throws -> (Data, URLResponse) {
        let delegate = ValidatedDownloadDelegate(maxRedirects: maxRedirects, maxBytes: maxBytes, validateURL: validateURL)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeoutSeconds
        configuration.timeoutIntervalForResource = max(timeoutSeconds, 30)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "GET"
        let task = session.dataTask(with: request)
        delegate.attach(task: task)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(continuation: continuation)
            }
        } onCancel: {
            delegate.cancel(with: ActionCancelled())
        }
    }
}

private final class ValidatedDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
        var response: URLResponse?
        var data = Data()
        var redirects = 0
        var storedError: (any Error)?
        var finished = false
    }

    private let maxRedirects: Int
    private let maxBytes: Int
    private let validateURL: @Sendable (String) async throws -> Void
    private let lock = NSLock()
    private var state = State()

    init(maxRedirects: Int, maxBytes: Int, validateURL: @escaping @Sendable (String) async throws -> Void) {
        self.maxRedirects = maxRedirects
        self.maxBytes = maxBytes
        self.validateURL = validateURL
    }

    func attach(task: URLSessionDataTask) {
        lock.withLock { state.task = task }
    }

    func start(continuation: CheckedContinuation<(Data, URLResponse), any Error>) {
        enum Action {
            case resumeTask(URLSessionDataTask?)
            case finishWithError(any Error)
        }
        let action: Action = lock.withLock {
            if state.finished {
                return .finishWithError(state.storedError ?? ActionCancelled())
            }
            state.continuation = continuation
            return .resumeTask(state.task)
        }
        switch action {
        case let .resumeTask(task):
            task?.resume()
        case let .finishWithError(error):
            continuation.resume(throwing: error)
        }
    }

    func cancel(with error: any Error) {
        let (task, continuation) = lock.withLock { () -> (URLSessionDataTask?, CheckedContinuation<(Data, URLResponse), any Error>?) in
            guard !state.finished else { return (nil, nil) }
            state.storedError = state.storedError ?? error
            state.finished = true
            let cont = state.continuation
            state.continuation = nil
            return (state.task, cont)
        }
        task?.cancel()
        continuation?.resume(throwing: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let nextURL = request.url, let scheme = nextURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            recordFailureAndCancel(StepFailure("site_not_allowed", ["reason": "unsupported_redirect_scheme"]))
            completionHandler(nil)
            return
        }
        let withinLimit = lock.withLock { () -> Bool in
            guard state.redirects < maxRedirects else { return false }
            state.redirects += 1
            return true
        }
        guard withinLimit else {
            recordFailureAndCancel(StepFailure("navigation_failed", ["reason": "too_many_redirects", "url": JSON(nextURL.absoluteString)]))
            completionHandler(nil)
            return
        }
        let validate = self.validateURL
        Task {
            do {
                try await validate(nextURL.absoluteString)
                completionHandler(request)
            } catch {
                self.recordFailureAndCancel(error)
                completionHandler(nil)
            }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let urlText = response.url?.absoluteString ?? ""
            recordFailureAndCancel(StepFailure("navigation_failed", ["status": JSON(http.statusCode), "url": JSON(urlText)]))
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(maxBytes) {
            recordFailureAndCancel(StepFailure("max_bytes_exceeded"))
            completionHandler(.cancel)
            return
        }
        lock.withLock { state.response = response }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = lock.withLock { () -> Bool in
            if state.data.count + data.count > maxBytes {
                return true
            }
            state.data.append(data)
            return false
        }
        if exceeded {
            recordFailureAndCancel(StepFailure("max_bytes_exceeded"))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (cont, storedError, data, response) = lock.withLock { () -> (CheckedContinuation<(Data, URLResponse), any Error>?, (any Error)?, Data, URLResponse?) in
            guard !state.finished else { return (nil, nil, Data(), nil) }
            state.finished = true
            let cont = state.continuation
            state.continuation = nil
            return (cont, state.storedError, state.data, state.response)
        }
        guard let cont else { return }
        if let storedError {
            cont.resume(throwing: storedError)
        } else if let error {
            cont.resume(throwing: error)
        } else if let response {
            cont.resume(returning: (data, response))
        } else {
            cont.resume(throwing: StepFailure("navigation_failed"))
        }
    }

    private func recordFailureAndCancel(_ error: any Error) {
        let task = lock.withLock { () -> URLSessionDataTask? in
            if state.storedError == nil { state.storedError = error }
            return state.task
        }
        task?.cancel()
    }
}
