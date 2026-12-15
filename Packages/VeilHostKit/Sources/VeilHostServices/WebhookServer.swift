import CryptoKit
import Foundation
import os
import Security
import VeilEngine
import VeilProtocol
import VeilSystem

/// Persisted configuration for the opt-in loopback-only HTTP webhook receiver (MA-46).
public struct WebhookServerConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var port: UInt16
    public var defaultProjectID: String?

    public init(enabled: Bool = false, port: UInt16 = 0, defaultProjectID: String? = nil) {
        self.enabled = enabled
        self.port = port
        self.defaultProjectID = defaultProjectID
    }
}

public struct ParsedWebhookPayload: Sendable, Equatable {
    public var kind: String?
    public var title: String?
    public var body: String?
    public var sourceRef: String?
    public var projectID: String?

    public init(kind: String? = nil, title: String? = nil, body: String? = nil, sourceRef: String? = nil, projectID: String? = nil) {
        self.kind = kind
        self.title = title
        self.body = body
        self.sourceRef = sourceRef
        self.projectID = projectID
    }
}

/// Parses GitHub (`pull_request`, `issue`, `workflow_run`, `push`) and generic webhook JSON payloads.
public enum WebhookPayloadParser {
    public static func parse(_ data: Data, eventHeader: String? = nil) throws -> ParsedWebhookPayload {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "payload"])
        }

        if let pr = object["pull_request"] as? [String: Any] {
            let number = (pr["number"] as? Int).map { "PR #\($0)" }
            let url = (pr["html_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let repo = (object["repository"] as? [String: Any])?["full_name"] as? String
            let rawTitle = (pr["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let prTitle = (rawTitle?.isEmpty == false ? rawTitle : nil) ?? number
            return ParsedWebhookPayload(
                kind: "pr",
                title: repo.map { r in prTitle.map { "[\(r)] \($0)" } ?? r } ?? prTitle,
                body: pr["body"] as? String,
                sourceRef: url ?? number
            )
        }

        if let issue = object["issue"] as? [String: Any] {
            let comment = object["comment"] as? [String: Any]
            let number = (issue["number"] as? Int).map { "Issue #\($0)" }
            let url = ((comment?["html_url"] as? String) ?? (issue["html_url"] as? String))
                .flatMap { $0.isEmpty ? nil : $0 }
            let rawTitle = (issue["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = (comment?["body"] as? String) ?? (issue["body"] as? String)
            return ParsedWebhookPayload(
                kind: "issue",
                title: rawTitle?.isEmpty == false ? rawTitle : number,
                body: body,
                sourceRef: url ?? number
            )
        }

        if let run = object["workflow_run"] as? [String: Any] {
            let name = (run["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let conclusion = (run["conclusion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let runTitle: String? = switch (name, conclusion) {
            case let (n?, c?) where !n.isEmpty && !c.isEmpty: "\(n) (\(c))"
            case let (n?, _) where !n.isEmpty: n
            default: nil
            }
            let url = (run["html_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let branch = (run["head_branch"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return ParsedWebhookPayload(
                kind: "ci",
                title: runTitle,
                body: branch.map { "Branch: \($0)" },
                sourceRef: url ?? (run["id"] as? Int).map { "Run #\($0)" }
            )
        }

        if let commits = object["commits"] as? [[String: Any]], let ref = object["ref"] as? String {
            let repo = (object["repository"] as? [String: Any])?["full_name"] as? String
            let branch = ref.replacingOccurrences(of: "refs/heads/", with: "")
            let headMessage = ((object["head_commit"] as? [String: Any])?["message"] as? String)?
                .split(whereSeparator: \.isNewline)
                .first
                .map(String.init)
            let pushTitle = [repo, "Push to \(branch)", headMessage].compactMap { item -> String? in
                guard let item, !item.isEmpty else { return nil }
                return item
            }.joined(separator: " · ")
            let lines = commits.prefix(10).compactMap { commit -> String? in
                guard let msg = (commit["message"] as? String)?.split(whereSeparator: \.isNewline).first else { return nil }
                let sha = (commit["id"] as? String).map { String($0.prefix(7)) } ?? ""
                return sha.isEmpty ? "- \(msg)" : "- \(sha) \(msg)"
            }
            let url = (object["compare"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return ParsedWebhookPayload(
                kind: "webhook",
                title: pushTitle.isEmpty ? "Push to \(branch)" : pushTitle,
                body: lines.isEmpty ? nil : lines.joined(separator: "\n"),
                sourceRef: url ?? branch
            )
        }

        let headerKind: String? = switch eventHeader?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "pull_request", "pull_request_review", "pull_request_review_comment": "pr"
        case "issues", "issue_comment": "issue"
        case "workflow_run", "check_run", "check_suite": "ci"
        default: nil
        }

        let genericTitle = ((object["title"] as? String) ?? (object["summary"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let genericRef = ((object["source_ref"] as? String) ?? (object["ref"] as? String) ?? (object["url"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let genericKind = ((object["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? headerKind
        let genericBody = (object["body"] as? String) ?? (object["message"] as? String)
        let genericProject = (object["project_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        return ParsedWebhookPayload(
            kind: genericKind,
            title: genericTitle?.isEmpty == false ? genericTitle : nil,
            body: genericBody,
            sourceRef: genericRef?.isEmpty == false ? genericRef : nil,
            projectID: genericProject?.isEmpty == false ? genericProject : nil
        )
    }
}

/// Manages an opt-in 127.0.0.1 HTTP webhook listener bound to host triggers (MA-46).
public actor WebhookServerManager {
    public typealias FireHandler = @Sendable (VPTriggerEventRequest) async throws -> VPTriggerEventResponse

    static let settingKey = "trigger.webhook"
    private static let maxBodyBytes = 256 * 1024
    private static let allowedKinds: Set<String> = ["webhook", "pr", "issue", "ci", "custom"]

    private let dataDirectory: String
    private let store: EngineStore
    private let fireHandlerBox = OSAllocatedUnfairLock<FireHandler?>(initialState: nil)
    private let secretLock: OSAllocatedUnfairLock<String>
    private let defaultProjectLock: OSAllocatedUnfairLock<String?>
    private var config: WebhookServerConfig
    private var server: LoopbackHTTPServer?
    private var lastError = ""

    public init(
        dataDirectory: String,
        store: EngineStore,
        fireHandler: FireHandler? = nil
    ) {
        self.dataDirectory = dataDirectory
        self.store = store
        if let fireHandler {
            self.fireHandlerBox.withLock { $0 = fireHandler }
        }
        let loaded = (try? store.setting(Self.settingKey, as: WebhookServerConfig.self)) ?? WebhookServerConfig()
        self.config = loaded
        let initialSecret = Self.loadOrCreateSecret(in: dataDirectory)
        self.secretLock = OSAllocatedUnfairLock(initialState: initialSecret)
        self.defaultProjectLock = OSAllocatedUnfairLock(initialState: loaded.defaultProjectID)
    }

    public func setFireHandler(_ handler: @escaping FireHandler) {
        fireHandlerBox.withLock { $0 = handler }
    }

    public func startIfEnabled() {
        guard config.enabled else { return }
        startServerIfNeeded()
    }

    public func stop() {
        server?.stop()
        server = nil
    }

    public func status() -> VPTriggerWebhookStatusResponse {
        buildStatusResponse()
    }

    public func configure(_ request: VPTriggerWebhookConfigureRequest) throws -> VPTriggerWebhookStatusResponse {
        var next = config
        var portChanged = false

        if request.hasEnabled {
            next.enabled = request.enabled
        }
        if request.hasPort {
            guard request.port == 0 || (1024...65535).contains(request.port),
                  let bounded = UInt16(exactly: request.port) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "port"])
            }
            if next.port != bounded {
                next.port = bounded
                portChanged = true
            }
        }
        if request.hasDefaultProjectID {
            let trimmed = request.defaultProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                next.defaultProjectID = nil
            } else {
                guard ProjectID(validating: trimmed) != nil else {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "default_project_id"])
                }
                next.defaultProjectID = trimmed
            }
        }

        if request.rotateToken {
            let rotated = Self.generateRandomHexSecret()
            try Self.writeSecretFile(rotated, in: dataDirectory)
            secretLock.withLock { $0 = rotated }
        }

        try store.setSetting(Self.settingKey, next)
        config = next
        let defaultProjectID = next.defaultProjectID
        defaultProjectLock.withLock { $0 = defaultProjectID }

        if !config.enabled {
            stop()
            lastError = ""
        } else if portChanged || server == nil {
            stop()
            startServerIfNeeded()
        }

        return buildStatusResponse()
    }

    private func buildStatusResponse() -> VPTriggerWebhookStatusResponse {
        let running = server != nil
        let boundPort = server?.port ?? config.port
        let token = secretLock.withLock { $0 }
        return .with {
            $0.enabled = config.enabled
            $0.running = running
            $0.port = UInt32(boundPort)
            $0.url = running ? "http://127.0.0.1:\(boundPort)/webhook" : ""
            $0.token = token
            $0.defaultProjectID = config.defaultProjectID ?? ""
            $0.lastError = lastError
        }
    }

    private func startServerIfNeeded() {
        guard server == nil else { return }
        let secretBox = secretLock
        let fireBox = fireHandlerBox
        let projectBox = defaultProjectLock
        do {
            let http = try LoopbackHTTPServer(port: config.port) { request in
                await Self.handleHTTPRequest(
                    request,
                    secretProvider: { secretBox.withLock { $0 } },
                    defaultProjectProvider: { projectBox.withLock { $0 } },
                    fireHandler: fireBox.withLock { $0 }
                )
            }
            self.server = http
            self.lastError = ""
        } catch {
            self.server = nil
            self.lastError = error.localizedDescription
        }
    }

    static func authorize(headers: [String: String], body: Data, secret: String) -> Bool {
        let secretBytes = Array(secret.utf8)
        guard !secretBytes.isEmpty else { return false }

        if let auth = headers["authorization"] {
            let prefix = "bearer "
            if auth.lowercased().hasPrefix(prefix) {
                let candidate = String(auth.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if constantTimeEqual(Array(candidate.utf8), secretBytes) {
                    return true
                }
            }
        }

        if let directToken = headers["x-veil-token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           constantTimeEqual(Array(directToken.utf8), secretBytes) {
            return true
        }

        if let sigHeader = headers["x-hub-signature-256"] {
            let trimmed = sigHeader.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let prefix = "sha256="
            if trimmed.hasPrefix(prefix) {
                let providedHex = String(trimmed.dropFirst(prefix.count))
                let mac = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data(secretBytes)))
                let expectedHex = mac.map { String(format: "%02x", $0) }.joined()
                if constantTimeEqual(Array(providedHex.utf8), Array(expectedHex.utf8)) {
                    return true
                }
            }
        }

        return false
    }

    private static func handleHTTPRequest(
        _ request: LoopbackHTTPServer.Request,
        secretProvider: @Sendable () -> String,
        defaultProjectProvider: @Sendable () -> String?,
        fireHandler: FireHandler?
    ) async -> LoopbackHTTPServer.Response {
        let parts = request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts.first ?? "")
        let queryString = parts.count > 1 ? String(parts[1]) : nil

        let trimmedPath = rawPath.hasSuffix("/") && rawPath.count > 1 ? String(rawPath.dropLast()) : rawPath
        let pathProjectID: String?
        if trimmedPath == "/webhook" {
            pathProjectID = nil
        } else if trimmedPath.hasPrefix("/webhook/") {
            let segment = String(trimmedPath.dropFirst("/webhook/".count))
            guard !segment.isEmpty, !segment.contains("/") else {
                return jsonResponse(status: 404, ["ok": false, "error": "not_found"])
            }
            pathProjectID = segment
        } else {
            return jsonResponse(status: 404, ["ok": false, "error": "not_found"])
        }

        guard request.method.uppercased() == "POST" else {
            return LoopbackHTTPServer.Response(
                status: 405,
                headers: ["Allow": "POST", "Content-Type": "application/json"],
                body: Data(#"{"ok":false,"error":"method_not_allowed"}"#.utf8)
            )
        }

        guard request.body.count <= maxBodyBytes else {
            return jsonResponse(status: 413, ["ok": false, "error": "payload_too_large"])
        }

        let secret = secretProvider()
        guard authorize(headers: request.headers, body: request.body, secret: secret) else {
            return jsonResponse(status: 401, ["ok": false, "error": "unauthorized"])
        }

        var queryProjectID: String?
        var queryKind: String?
        if let queryString, let comps = URLComponents(string: "http://127.0.0.1/webhook?\(queryString)") {
            for item in comps.queryItems ?? [] {
                if item.name == "project", let val = item.value, !val.isEmpty {
                    queryProjectID = val
                } else if item.name == "kind", let val = item.value, !val.isEmpty {
                    queryKind = val
                }
            }
        }

        let parsed: ParsedWebhookPayload
        do {
            parsed = try WebhookPayloadParser.parse(request.body, eventHeader: request.headers["x-github-event"])
        } catch {
            return jsonResponse(status: 400, ["ok": false, "error": "invalid_payload"])
        }

        guard let title = parsed.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return jsonResponse(status: 400, ["ok": false, "error": "missing_title"])
        }

        let resolvedKind = (queryKind ?? parsed.kind ?? "webhook").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedKinds.contains(resolvedKind) else {
            return jsonResponse(status: 400, ["ok": false, "error": "invalid_kind"])
        }

        let resolvedProject = pathProjectID ?? queryProjectID ?? parsed.projectID ?? defaultProjectProvider() ?? ""
        guard let fireHandler else {
            return jsonResponse(status: 503, ["ok": false, "error": "host_unavailable"])
        }

        let triggerReq = VPTriggerEventRequest.with {
            $0.kind = resolvedKind
            $0.projectID = resolvedProject
            $0.title = String(title.prefix(240))
            $0.body = parsed.body ?? ""
            $0.sourceRef = parsed.sourceRef ?? ""
        }

        do {
            let response = try await fireHandler(triggerReq)
            return jsonResponse(status: 200, ["ok": true, "thread_id": response.threadID])
        } catch let error as DomainError {
            let httpStatus: Int = switch error.code {
            case VPErrorCode.projectNotFound: 404
            case VPErrorCode.providerNotFound: 503
            case VPErrorCode.invalidArgument: 400
            default: 500
            }
            return jsonResponse(status: httpStatus, ["ok": false, "error": error.code])
        } catch {
            return jsonResponse(status: 500, ["ok": false, "error": "internal_error"])
        }
    }

    private static func jsonResponse(status: Int, _ object: [String: Any]) -> LoopbackHTTPServer.Response {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return LoopbackHTTPServer.Response(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    private static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }

    private static func secretPath(in directory: String) -> String {
        DataDirectory(directory).path(DataDirectory.webhookSecret)
    }

    private static func loadOrCreateSecret(in directory: String) -> String {
        let path = secretPath(in: directory)
        if let raw = try? String(contentsOfFile: path, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 32 {
                return trimmed
            }
        }
        let generated = generateRandomHexSecret()
        try? writeSecretFile(generated, in: directory)
        return generated
    }

    private static func writeSecretFile(_ secret: String, in directory: String) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let target = secretPath(in: directory)
        let tmp = target + ".tmp.\(UUID().uuidString)"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let bytes = Array((secret + "\n").utf8)
        var written = 0
        let writeOK = bytes.withUnsafeBytes { rawBuf -> Bool in
            while written < rawBuf.count {
                let n = Darwin.write(fd, rawBuf.baseAddress!.advanced(by: written), rawBuf.count - written)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += n
            }
            return true
        }
        _ = fchmod(fd, 0o600)
        close(fd)
        guard writeOK, rename(tmp, target) == 0 else {
            unlink(tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func generateRandomHexSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
