import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

public enum HistoryImportSource: String, Codable, Sendable, CaseIterable {
    case claudeProjects = "claude_projects"
    case codexSessions = "codex_sessions"

    var relativeDirectory: String {
        switch self {
        case .claudeProjects: [".claude", "projects"].joined(separator: "/")
        case .codexSessions: [".codex", "sessions"].joined(separator: "/")
        }
    }
}

public struct HistorySessionCandidate: Sendable, Equatable {
    public var source: HistoryImportSource
    public var sessionID: String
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

/// Scans and imports local CLI conversation transcripts (ONB-18).
/// Strictly complies with C2: only `.jsonl` transcript files are read;
/// credentials, tokens, and auth configs are never touched.
public enum HistoryImporter {
    private static let maxFileBytes = 2_097_152
    private static let maxTranscriptCharacters = 12_000

    public static func scan(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        limit: Int = 100
    ) -> [HistorySessionCandidate] {
        guard let canonicalHome = PathTools.canonical(homeDirectory) else { return [] }
        let fm = FileManager.default
        var candidates: [HistorySessionCandidate] = []

        for source in HistoryImportSource.allCases {
            let base = (canonicalHome as NSString).appendingPathComponent(source.relativeDirectory)
            guard let canonicalBase = PathTools.canonical(base),
                  canonicalBase == canonicalHome || canonicalBase.hasPrefix(canonicalHome + "/") else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: canonicalBase),
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }

            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "jsonl" else { continue }
                let filePath = fileURL.path
                guard let resolved = PathTools.canonical(filePath),
                      resolved.hasPrefix(canonicalBase + "/"),
                      let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile == true,
                      let size = values.fileSize, size > 0, size <= maxFileBytes,
                      let parsed = parseTranscriptFile(at: resolved, source: source, modifiedAt: values.contentModificationDate ?? .distantPast) else {
                    continue
                }
                candidates.append(parsed)
            }
        }

        return Array(candidates.sorted { ($0.updatedAt, $0.sessionID) > ($1.updatedAt, $1.sessionID) }.prefix(limit))
    }

    private static func parseTranscriptFile(
        at path: String,
        source: HistoryImportSource,
        modifiedAt: Date
    ) -> HistorySessionCandidate? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
        var projectPath: String?
        var messages: [(role: String, text: String)] = []
        var extractedSessionID = ((path as NSString).lastPathComponent as NSString).deletingPathExtension

        for line in lines.prefix(600) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if projectPath == nil, let cwd = object["cwd"] as? String, !cwd.isEmpty {
                projectPath = cwd
            }
            if let payload = object["payload"] as? [String: Any] {
                if projectPath == nil, let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                    projectPath = cwd
                }
                if object["type"] as? String == "session_meta", let sid = payload["id"] as? String, !sid.isEmpty {
                    extractedSessionID = sid
                }
                if let text = extractCodexText(payload: payload) {
                    messages.append(text)
                    continue
                }
            }
            if let sessionID = object["sessionId"] as? String, !sessionID.isEmpty {
                extractedSessionID = sessionID
            }
            if let text = extractClaudeText(object: object) {
                messages.append(text)
            }
        }

        guard !messages.isEmpty else { return nil }
        let firstUser = messages.first { $0.role == "user" }?.text ?? messages[0].text
        let compactTitle = firstUser
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = compactTitle.count > 120 ? String(compactTitle.prefix(117)) + "..." : compactTitle
        guard !title.isEmpty else { return nil }

        var remaining = maxTranscriptCharacters
        var rows: [ImportedMessage] = []
        for message in messages.prefix(24) where remaining > 0 {
            let text = String(message.text.prefix(remaining))
            rows.append(ImportedMessage(speaker: message.role == "user" ? .user : .assistant, text: text))
            remaining -= text.count
        }

        return HistorySessionCandidate(
            source: source,
            sessionID: extractedSessionID,
            filePath: path,
            projectPath: projectPath,
            title: title,
            updatedAt: modifiedAt,
            messageCount: messages.count,
            messages: rows
        )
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
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> VPHistoryImportScanResponse {
        let candidates = HistoryImporter.scan(homeDirectory: homeDirectory)
        return .with {
            $0.sessions = candidates.map { candidate in
                .with {
                    $0.source = candidate.source.rawValue
                    $0.sessionID = candidate.sessionID
                    $0.projectPath = candidate.projectPath ?? ""
                    $0.title = candidate.title
                    $0.updatedAtMs = VPMap.millis(candidate.updatedAt)
                    $0.messageCount = UInt32(candidate.messageCount)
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

        let candidates = HistoryImporter.scan(homeDirectory: homeDirectory)
        let sourceFilter = request.source.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedIDs = Set(request.sessionIds)
        let selected = candidates.filter { candidate in
            let matchesSource = sourceFilter.isEmpty || candidate.source.rawValue == sourceFilter
            let matchesID = requestedIDs.isEmpty || requestedIDs.contains(candidate.sessionID)
            return matchesSource && matchesID
        }

        let instances = await processor.read { Array($0.instances.values) }
        let available = instances.filter { $0.state != .unsupported }.sorted {
            ($0.state.isRunnable ? 0 : 1, $0.isDefault ? 0 : 1, $0.createdAt ?? .distantPast, $0.id)
                < ($1.state.isRunnable ? 0 : 1, $1.isDefault ? 0 : 1, $1.createdAt ?? .distantPast, $1.id)
        }

        var importedIDs: [String] = []
        for candidate in selected.prefix(20) {
            let sourceDriver = candidate.source == .codexSessions ? "codex" : "claude"
            guard let target = available.first(where: { $0.driver == sourceDriver })
                ?? available.first(where: { !$0.capabilities.isSynthetic }) ?? available.first else {
                throw DomainError(VPErrorCode.providerNotFound)
            }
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
            if case let .thread(threadID, _) = receipt.result {
                importedIDs.append(threadID.rawValue)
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
