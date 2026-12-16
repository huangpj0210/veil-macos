import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

public typealias HistoryImportSource = HistorySource

public struct HistorySessionCandidate: Sendable, Equatable {
    public var source: HistoryImportSource
    public var sessionID: String
    var selectionID: String { source.rawValue + ":" + sessionID }
    public var filePath: String
    public var projectPath: String?
    public var title: String
    public var updatedAt: Date
    public var messageCount: Int
    var messages: [ImportedMessage]
    var nativeID = false
    var incomplete = false
    var ambiguous = false
    public var transcriptPreview: String {
        messages.map { "[\($0.speaker)] \($0.text)" }.joined(separator: "\n\n")
    }
}

/// Scans and imports local conversation transcripts (ONB-18).
/// Strictly complies with C2: only `.jsonl` transcript files and Devin's
/// session store are read; credentials, tokens, and auth configs are never touched.
public enum HistoryImporter {
    struct Cache {
        struct Entry {
            let modified: Date
            let size: Int
            let changed: timespec
            let inode: ino_t
            let candidate: HistorySessionCandidate?
        }
        var entries: [String: Entry] = [:]
    }

    /// Keep independent source quotas so a busy desktop client cannot bury CLI sessions.
    public static func scan(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        limit: Int = HistorySource.scanLimit
    ) -> [HistorySessionCandidate] {
        var cache = Cache()
        return scan(homeDirectory: homeDirectory, limit: limit, cache: &cache)
    }

    static func scan(homeDirectory: String, limit: Int, cache: inout Cache) -> [HistorySessionCandidate] {
        guard let canonicalHome = PathTools.canonical(homeDirectory) else { return [] }
        let fm = FileManager.default
        var candidates: [HistorySessionCandidate] = []
        var next = Cache()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]

        for (source, directory) in [(HistorySource.claudeProjects, ".claude/projects"), (.codexSessions, ".codex/sessions")] {
            let base = (canonicalHome as NSString).appendingPathComponent(directory)
            guard let canonicalBase = PathTools.canonical(base),
                  canonicalBase == base else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: canonicalBase),
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }

            var files: [(path: String, date: Date, size: Int)] = []
            for case let url as URL in enumerator {
                guard url.pathExtension == "jsonl", !url.pathComponents.contains("subagents"),
                      !url.lastPathComponent.hasPrefix("agent-"),
                      let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, let size = values.fileSize, size > 0,
                      PathTools.canonical(url.path) == url.path else { continue }
                files.append((url.path, values.contentModificationDate ?? .distantPast, size))
            }
            var positions: [String: Int] = [:]
            var counts: [HistorySource: Int] = [:]
            for file in files.sorted(by: { ($0.date, $0.path) > ($1.date, $1.path) }) {
                if Task.isCancelled { return [] }
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                let entry: Cache.Entry
                if let cached = cache.entries[file.path], cached.modified == file.date,
                   cached.inode == info.st_ino, cached.size == file.size,
                   cached.changed.tv_sec == info.st_ctimespec.tv_sec, cached.changed.tv_nsec == info.st_ctimespec.tv_nsec {
                    entry = cached
                } else {
                    var parsed = parseTranscriptFile(at: file.path, source: source, modifiedAt: file.date)
                    var end = stat()
                    if lstat(file.path, &end) != 0 || end.st_ino != info.st_ino || end.st_size != info.st_size ||
                        end.st_ctimespec.tv_sec != info.st_ctimespec.tv_sec || end.st_ctimespec.tv_nsec != info.st_ctimespec.tv_nsec {
                        parsed?.incomplete = true
                    }
                    entry = Cache.Entry(modified: file.date, size: file.size, changed: info.st_ctimespec,
                                        inode: info.st_ino, candidate: parsed)
                }
                next.entries[file.path] = entry
                guard let item = entry.candidate else { continue }
                // A client can copy or resume a transcript written by its sibling.
                // Collapse only proven mirrors. Different histories stay independent.
                if let index = positions[item.selectionID] {
                    let other = candidates[index]
                    if !item.nativeID || !other.nativeID {
                        candidates[index].ambiguous = true
                    } else if item.messages.starts(with: other.messages), !other.ambiguous {
                        if item.messageCount > other.messageCount { candidates[index] = item }
                    } else if !other.messages.starts(with: item.messages) {
                        candidates[index].ambiguous = true
                    }
                    continue
                }
                if item.nativeID, let index = candidates.firstIndex(where: {
                    $0.source.driver == item.source.driver && $0.nativeID && $0.sessionID == item.sessionID &&
                        ($0.messages.starts(with: item.messages) || item.messages.starts(with: $0.messages))
                }) {
                    if item.messageCount > candidates[index].messageCount { candidates[index] = item }
                    positions[item.selectionID] = index
                    continue
                }
                guard counts[item.source, default: 0] < limit else { continue }
                positions[item.selectionID] = candidates.count
                counts[item.source, default: 0] += 1
                candidates.append(item)
            }
        }
        candidates += scanDevin(home: canonicalHome, limit: limit, cache: cache, next: &next)
        if Task.isCancelled { return [] }
        cache = next
        return candidates.sorted { ($0.updatedAt, $0.selectionID) > ($1.updatedAt, $1.selectionID) }
    }

    // Read bounded blocks. A valid final object need not have a newline. An
    // unfinished final write is retried on the next scan, never hashed as text.
    private static func transcriptLines(_ path: String, visit: (Data, Bool) -> Void) throws {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw DomainError(VPErrorCode.invalidArgument) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DomainError(VPErrorCode.invalidArgument) }
        var carry = Data()
        while let block = try file.read(upToCount: 1 << 20), !block.isEmpty {
            try Task.checkCancellation()
            block.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while let newline = memchr(base + offset, 10, bytes.count - offset) {
                    let end = base.distance(to: newline)
                    let slice = block[offset..<end]
                    if carry.isEmpty {
                        if !slice.isEmpty { visit(slice, true) }
                    } else {
                        carry.append(slice)
                        visit(carry, true)
                        carry = Data()
                    }
                    offset = end + 1
                }
                carry.append(block[offset...])
            }
            guard carry.count <= 64 << 20 else { throw DomainError(VPErrorCode.invalidArgument) }
        }
        if !carry.isEmpty { visit(carry, false) }
    }

    // Large tool results may contain megabytes of images. Only fast-path
    // known, non-conversation envelopes. Other encodings take the JSON path.
    private static let typeMarker = Data("\"type\":\"".utf8)
    private static let nonConversation = [
        "api-request-blob", "api-request-shape", "prompt_snapshot", "token_usage_record",
        "compacted", "world_state", "event_msg\",\"payload\":{\"type\":\"item_completed",
        "event_msg\",\"payload\":{\"type\":\"token_count",
        "response_item\",\"payload\":{\"type\":\"reasoning",
        "response_item\",\"payload\":{\"type\":\"function_call_output",
        "response_item\",\"payload\":{\"type\":\"custom_tool_call_output"
    ].map { Data(($0 + "\"").utf8) }

    private static func skipLargeEnvelope(_ line: Data) -> Bool {
        guard line.count > 2048, line.last == 125,
              let marker = line.prefix(512).range(of: typeMarker) else { return false }
        let value = line[marker.upperBound...]
        return nonConversation.contains { value.starts(with: $0) }
    }

    private static func parseTranscriptFile(
        at path: String, source: HistorySource, modifiedAt: Date
    ) -> HistorySessionCandidate? {
        var subagent = false
        var incomplete = false
        var hasID = false
        var projectPath: String?
        var client = source
        var sessionID = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        var customTitle: String?
        var messages: [(role: String, text: String)] = []
        var previousKind: String?
        var claudeOrdinals: [String: Int] = [:]
        func consume(_ line: Data, _ terminated: Bool) {
            if subagent || skipLargeEnvelope(line) || line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) { return }
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let kind = object["type"] as? String else {
                if terminated { incomplete = true }
                return
            }
            let message: (role: String, text: String)?
            let claudeID = source == .claudeProjects && object["isSidechain"] as? Bool != true ? object["uuid"] as? String : nil
            if let claudeID, claudeOrdinals[claudeID] != nil { return }
            defer {
                if let claudeID { claudeOrdinals[claudeID] = messages.count }
            }
            if source == .codexSessions {
                guard kind == "session_meta" || kind == "event_msg" || kind == "response_item",
                      let payload = object["payload"] as? [String: Any] else { return }
                projectPath = projectPath ?? payload["cwd"] as? String
                if kind == "session_meta" {
                    let origin = (payload["originator"] as? String ?? "").lowercased()
                    let entry = (payload["source"] as? String)?.lowercased()
                    if (payload["source"] as? [String: Any])?["subagent"] != nil || entry == "subagent" { subagent = true; return }
                    if ["codex desktop", "codex_desktop", "codex_app"].contains(origin) || entry == "desktop" {
                        client = .codexDesktop
                    } else if entry == "cli" || (entry == nil && ["codex_cli_rs", "codex_cli"].contains(origin)) {
                        client = .codexCLI
                    }
                    if let id = payload["id"] as? String, !id.isEmpty { sessionID = id; hasID = true }
                }
                if kind == "event_msg", payload["type"] as? String == "thread_rolled_back" {
                    guard let turns = payload["num_turns"] as? Int, turns > 0 else { incomplete = true; return }
                    let starts = messages.indices.filter { messages[$0].role == "user" }
                    if let start = starts.suffix(turns).first { messages.removeSubrange(start...) }
                    previousKind = nil
                    return
                }
                message = extractCodexText(payload: payload)
            } else {
                if object["isSidechain"] as? Bool == true || object["isMeta"] as? Bool == true { return }
                projectPath = projectPath ?? object["cwd"] as? String
                if let id = object["sessionId"] as? String, !id.isEmpty { sessionID = id; hasID = true }
                let entry = (object["entrypoint"] as? String)?.lowercased()
                if entry?.hasPrefix("claude-desktop") == true || entry == "desktop" {
                    client = .claudeDesktop
                } else if entry == "cli", client != .claudeDesktop {
                    client = .claudeCLI
                }
                if kind == "custom-title" { customTitle = object["customTitle"] as? String }
                message = extractClaudeText(object: object)
            }
            guard let message else { return }
            let text = message.role == "user" ? cleanPrompt(message.text) : message.text
            guard !text.isEmpty else { return }
            // Claude Code can rewind by writing a new user prompt whose
            // parent predates a prior user turn, without truncating the file.
            if source == .claudeProjects, message.role == "user",
               let parent = object["parentUuid"] as? String, let cutoff = claudeOrdinals[parent],
               cutoff < messages.count, messages[cutoff...].contains(where: { $0.role == "user" }) {
                messages.removeSubrange(cutoff...)
                claudeOrdinals = claudeOrdinals.filter { $0.value <= cutoff }
            }
            // Codex mirrors each turn as both an event and a response item.
            if source == .codexSessions, previousKind != kind,
               messages.last?.role == message.role, messages.last?.text == text {
                previousKind = nil
                return
            }
            messages.append((message.role, text))
            previousKind = kind
        }
        do {
            try transcriptLines(path) { line, terminated in
                autoreleasepool { consume(line, terminated) }
            }
        } catch { return nil }
        guard !subagent else { return nil }
        guard let first = messages.first(where: { $0.role == "user" }) else { return nil }
        let name = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = (name.isEmpty ? first.text : name).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let rows = messages.map {
            ImportedMessage(speaker: $0.role == "user" ? .user : .assistant, text: $0.text)
        }
        return HistorySessionCandidate(
            source: client, sessionID: sessionID, filePath: path, projectPath: projectPath,
            title: String(title.prefix(120)), updatedAt: modifiedAt, messageCount: rows.count,
            messages: rows, nativeID: hasID, incomplete: incomplete || rows.count > 60_000
        )
    }

    static func cleanPrompt(_ raw: String) -> String {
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

/// Isolates the cache from engine transactions and UI callers.
actor HistoryCatalog {
    private var cache = HistoryImporter.Cache()

    func sessions(home: String) -> [HistorySessionCandidate] {
        HistoryImporter.scan(homeDirectory: home, limit: .max, cache: &cache)
    }
}
