import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

public typealias HistoryImportSource = HistorySource

public struct HistorySessionCandidate: Sendable, Equatable {
    public var source: HistoryImportSource
    public var sessionID: String
    fileprivate var selectionID: String { source.rawValue + ":" + sessionID }
    public var filePath: String
    public var projectPath: String?
    public var title: String
    public var updatedAt: Date
    public var messageCount: Int
    fileprivate var messages: [ImportedMessage]
    public var transcriptPreview: String {
        messages.map { "[\($0.speaker)] \($0.text)" }.joined(separator: "\n\n")
    }
}

/// Scans and imports local conversation transcripts (ONB-18).
/// Strictly complies with C2: only `.jsonl` transcript files are read;
/// credentials, tokens, and auth configs are never touched.
public enum HistoryImporter {
    private static let maxFileBytes = 2_097_152
    private static let maxTranscriptCharacters = 12_000

    /// Keep independent source quotas so a busy desktop client cannot bury CLI sessions.
    public static func scan(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        limit: Int = HistorySource.scanLimit
    ) -> [HistorySessionCandidate] {
        guard let canonicalHome = PathTools.canonical(homeDirectory) else { return [] }
        let fm = FileManager.default
        var candidates: [HistorySessionCandidate] = []

        for (source, directory) in [(HistorySource.claudeProjects, ".claude/projects"), (.codexSessions, ".codex/sessions")] {
            let base = (canonicalHome as NSString).appendingPathComponent(directory)
            guard let canonicalBase = PathTools.canonical(base),
                  canonicalBase == base else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: canonicalBase),
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }

            var files: [(path: String, date: Date)] = []
            for case let url as URL in enumerator {
                guard url.pathExtension == "jsonl", !url.pathComponents.contains("subagents"),
                      !url.lastPathComponent.hasPrefix("agent-"),
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile == true, (values.fileSize ?? 0) > 0,
                      PathTools.canonical(url.path) == url.path else { continue }
                files.append((url.path, values.contentModificationDate ?? .distantPast))
            }
            var seen = Set<String>()
            var counts: [HistorySource: Int] = [:]
            let clients = HistorySource.allCases.filter { $0.driver == source.driver }
            for file in files.sorted(by: { ($0.date, $0.path) > ($1.date, $1.path) }) {
                if clients.allSatisfy({ counts[$0, default: 0] >= limit }) { break }
                guard let item = parseTranscriptFile(at: file.path, source: source, modifiedAt: file.date),
                      counts[item.source, default: 0] < limit, seen.insert(item.selectionID).inserted else { continue }
                counts[item.source, default: 0] += 1
                candidates.append(item)
            }
        }
        return candidates.sorted { ($0.updatedAt, $0.selectionID) > ($1.updatedAt, $1.selectionID) }
    }

    // Keep metadata and the newest turns even for large, image-heavy desktop logs.
    private static func transcriptLines(_ path: String) throws -> [Data] {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        let half = maxFileBytes / 2
        let large = size > maxFileBytes
        let head = try file.read(upToCount: large ? half : maxFileBytes) ?? Data()
        func lines(_ data: Data) -> [Data] {
            data.withUnsafeBytes { buffer in
                guard let start = buffer.baseAddress else { return [] }
                var result: [Data] = []
                var offset = 0
                while offset < buffer.count,
                      let newline = memchr(start + offset, 10, buffer.count - offset) {
                    let end = start.distance(to: newline)
                    result.append(data[offset..<end])
                    offset = end + 1
                }
                result.append(data[offset...])
                return result
            }
        }
        guard large else { return lines(head) }
        try file.seek(toOffset: size - UInt64(half))
        let tail = try file.read(upToCount: half) ?? Data()
        return Array(lines(head).dropLast() + lines(tail).dropFirst())
    }

    private static func parseTranscriptFile(
        at path: String, source: HistorySource, modifiedAt: Date
    ) -> HistorySessionCandidate? {
        guard let lines = try? transcriptLines(path) else { return nil }
        var projectPath: String?
        var client = source
        var sessionID = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        var customTitle: String?
        var messages: [(role: String, text: String)] = []
        var previousKind: String?
        for line in lines where !line.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let kind = object["type"] as? String else { continue }
            let message: (role: String, text: String)?
            if source == .codexSessions {
                guard kind == "session_meta" || kind == "event_msg" || kind == "response_item",
                      let payload = object["payload"] as? [String: Any] else { continue }
                projectPath = projectPath ?? payload["cwd"] as? String
                if kind == "session_meta" {
                    let origin = (payload["originator"] as? String ?? "").lowercased()
                    let entry = (payload["source"] as? String)?.lowercased()
                    if (payload["source"] as? [String: Any])?["subagent"] != nil || entry == "subagent" { return nil }
                    if ["codex desktop", "codex_desktop", "codex_app"].contains(origin) || entry == "desktop" {
                        client = .codexDesktop
                    } else if entry == "cli" || (entry == nil && ["codex_cli_rs", "codex_cli"].contains(origin)) {
                        client = .codexCLI
                    }
                    if let id = payload["id"] as? String, !id.isEmpty { sessionID = id }
                }
                message = extractCodexText(payload: payload)
            } else {
                if object["isSidechain"] as? Bool == true || object["isMeta"] as? Bool == true { continue }
                projectPath = projectPath ?? object["cwd"] as? String
                if let id = object["sessionId"] as? String, !id.isEmpty { sessionID = id }
                let entry = (object["entrypoint"] as? String)?.lowercased()
                if entry?.hasPrefix("claude-desktop") == true || entry == "desktop" {
                    client = .claudeDesktop
                } else if entry == "cli", client != .claudeDesktop {
                    client = .claudeCLI
                }
                if kind == "custom-title" { customTitle = object["customTitle"] as? String }
                message = extractClaudeText(object: object)
            }
            guard let message else { continue }
            let text = message.role == "user" ? cleanPrompt(message.text) : message.text
            guard !text.isEmpty else { continue }
            // Codex mirrors each turn as both an event and a response item.
            if source == .codexSessions, previousKind != kind,
               messages.last?.role == message.role, messages.last?.text == text {
                previousKind = nil
                continue
            }
            messages.append((message.role, text))
            previousKind = kind
        }
        guard let first = messages.first(where: { $0.role == "user" }) else { return nil }
        let name = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = (name.isEmpty ? first.text : name).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var remaining = maxTranscriptCharacters
        var rows: [ImportedMessage] = []
        for message in messages.suffix(24).reversed() where remaining > 0 {
            let text = String(message.text.prefix(remaining))
            rows.append(ImportedMessage(speaker: message.role == "user" ? .user : .assistant, text: text))
            remaining -= text.count
        }
        return HistorySessionCandidate(
            source: client, sessionID: sessionID, filePath: path, projectPath: projectPath,
            title: String(title.prefix(120)), updatedAt: modifiedAt, messageCount: rows.count,
            messages: rows.reversed()
        )
    }

    private static func cleanPrompt(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for tag in ["environment_context", "permissions instructions", "app-context", "system-reminder", "local-command-caveat"] {
            while text.hasPrefix("<" + tag + ">") {
                guard let end = text.range(of: "</" + tag + ">") else { return "" }
                text = String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if text.hasPrefix("# AGENTS.md instructions") || text.hasPrefix("<local-command-stdout>") ||
            text.hasPrefix("<command-name>") || text.hasPrefix("<turn_aborted>") { return "" }
        if text.hasPrefix("# Files mentioned by the user:") || text.hasPrefix("# Context from my IDE setup:"),
           let start = text.range(of: "## My request"), let colon = text[start.upperBound...].firstIndex(of: ":") {
            text = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func extractClaudeText(object: [String: Any]) -> (role: String, text: String)? {
        guard let type = object["type"] as? String, type == "user" || type == "assistant",
              let message = object["message"] as? [String: Any] else {
            return nil
        }
        let role = (message["role"] as? String) ?? type
        guard role == "user" || role == "assistant" else { return nil }
        if let stringContent = message["content"] as? String {
            let trimmed = stringContent.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (role, trimmed)
        }
        if let parts = message["content"] as? [[String: Any]] {
            let joined = parts.compactMap { part -> String? in
                guard (part["type"] as? String) == "text" else { return nil }
                return part["text"] as? String
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : (role, joined)
        }
        return nil
    }

    private static func extractCodexText(payload: [String: Any]) -> (role: String, text: String)? {
        let payloadType = (payload["type"] as? String) ?? ""
        if payloadType == "user_message" || payloadType == "agent_message" {
            let role = payloadType == "user_message" ? "user" : "assistant"
            let raw = (payload["message"] as? String) ?? (payload["text"] as? String) ?? ""
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (role, trimmed)
        }
        if let role = payload["role"] as? String, role == "user" || role == "assistant",
           let parts = payload["content"] as? [[String: Any]] {
            let joined = parts.compactMap { $0["text"] as? String }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : (role, joined)
        }
        return nil
    }
}

extension HostContext {
    func scanHistoryImport(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        includePreview: Bool = false
    ) -> VPHistoryImportScanResponse {
        let candidates = HistoryImporter.scan(homeDirectory: homeDirectory)
        return .with {
            $0.sessions = candidates.map { candidate in
                .with {
                    $0.source = candidate.source.rawValue
                    $0.sessionID = candidate.selectionID
                    $0.projectPath = candidate.projectPath ?? ""
                    $0.title = candidate.title
                    $0.updatedAtMs = VPMap.millis(candidate.updatedAt)
                    $0.messageCount = UInt32(candidate.messageCount)
                    if includePreview {
                        $0.preview = candidate.messages.suffix(3).map { message in
                            .with {
                                $0.fromUser = message.speaker == .user
                                let text = EngineStore.truncateUTF8(message.text, maxBytes: 480)
                                $0.text = text + (text.utf8.count < message.text.utf8.count ? "…" : "")
                            }
                        }
                    }
                }
            }
        }
    }

    func runHistoryImport(
        _ request: VPHistoryImportRunRequest,
        commandID: String,
        origin: Origin,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) async throws -> VPHistoryImportRunResponse {

        let requestedIDs = request.sessionIds
        guard !requestedIDs.isEmpty, requestedIDs.count <= HistorySource.batchSize else {
            throw DomainError(VPErrorCode.invalidArgument)
        }
        let candidates = HistoryImporter.scan(homeDirectory: homeDirectory)
        let sourceFilter = request.source.trimmingCharacters(in: .whitespacesAndNewlines)
        let eligible = candidates.filter { sourceFilter.isEmpty || $0.source.rawValue == sourceFilter }
        // Preserve request order so the client can reconcile an interrupted batch.
        // Never guess when a legacy, unqualified ID has more than one match.
        let selected = try requestedIDs.map { id in
            let matches = eligible.filter {
                $0.selectionID == id || $0.sessionID == id || $0.source.driver + ":" + $0.sessionID == id
            }
            guard matches.count == 1, let candidate = matches.first else {
                throw DomainError(VPErrorCode.invalidArgument)
            }
            return candidate
        }
        guard Set(selected.map(\.selectionID)).count == selected.count else {
            throw DomainError(VPErrorCode.invalidArgument)
        }
        let instances = await processor.read { Array($0.instances.values) }
        let available = instances.filter { $0.state.isRunnable }.sorted {
            ($0.isDefault ? 0 : 1, $0.createdAt ?? .distantPast, $0.id)
                < ($1.isDefault ? 0 : 1, $1.createdAt ?? .distantPast, $1.id)
        }

        // Resolve the whole batch before creating projects or threads.
        let targets = try selected.map { candidate in
            guard let target = available.first(where: { $0.driver == candidate.source.driver }) else {
                throw DomainError(VPErrorCode.providerNotFound, ["driver": candidate.source.driver])
            }
            return target
        }
        var importedIDs: [String] = []
        do {
            for (candidate, target) in zip(selected, targets) {
                let linkedProjectID = await resolveOrCreateProject(for: candidate.projectPath, origin: origin)
                var spec = NewThread(
                    projectID: linkedProjectID,
                    title: candidate.title,
                    workspaceMode: linkedProjectID == nil ? .scratch : .main,
                    selection: ModelSelection(instance: target.id, model: target.preferences.defaultModel),
                    runtimeMode: target.preferences.defaultRuntimeMode ?? .supervised
                )
                spec.importedHistory = candidate.messages
                let subCommandID = CommandID.make().rawValue
                let receipt = try await submit(.createThread(spec), commandID: subCommandID, origin: origin)
                guard case let .thread(threadID, _) = receipt.result else {
                    throw DomainError(VPErrorCode.hostInternal)
                }
                importedIDs.append(threadID.rawValue)
            }
        } catch {
            guard !importedIDs.isEmpty else { throw error }
            return .with {
                $0.importedThreadIds = importedIDs
                $0.failure = VPMap.error(error as? DomainError ?? DomainError(VPErrorCode.hostInternal))
            }
        }

        return .with {
            $0.importedThreadIds = importedIDs
        }
    }

    private func resolveOrCreateProject(for rawPath: String?, origin: Origin) async -> ProjectID? {
        guard let rawPath = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              let canonical = PathTools.canonical(rawPath) else {
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        if let existing = await processor.read({ state in
            state.projects.values.first { PathTools.canonical($0.rootPath) == canonical }?.id
        }) {
            return existing
        }

        let info = await workspace().inspect(canonical)
        let name = (canonical as NSString).lastPathComponent
        let git = GitInfo(
            isRepository: info.isRepository,
            defaultBranch: info.defaultBranch,
            currentBranch: info.currentBranch,
            remoteURL: info.remoteURL
        )
        let receipt = try? await submit(
            .addProject(rootPath: canonical, name: name, git: git),
            commandID: CommandID.make().rawValue,
            origin: origin
        )
        if case let .project(id, _) = receipt?.result {
            return id
        }
        return nil
    }
}
