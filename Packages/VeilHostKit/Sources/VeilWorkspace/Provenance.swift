import Foundation

public struct CommitProvenance: Codable, Sendable, Equatable {
    public var version: Int
    public var threadID: String
    public var turnID: String?
    public var driver: String
    public var model: String?
    public var prompt: String?
    public var recordedAt: Date

    public init(version: Int = 1, threadID: String, turnID: String? = nil, driver: String, model: String? = nil,
                prompt: String? = nil, recordedAt: Date) {
        self.version = version
        self.threadID = threadID
        self.turnID = turnID
        self.driver = driver
        self.model = model
        self.prompt = prompt
        self.recordedAt = recordedAt
    }
}

public struct CommitAttribution: Sendable, Equatable {
    public var sha: String
    public var subject: String
    public var author: String
    public var committedAt: Date
    public var provenance: CommitProvenance?
    public var file: String?
    public var line: Int?
    public var lineText: String?

    public init(sha: String, subject: String, author: String, committedAt: Date, provenance: CommitProvenance? = nil,
                file: String? = nil, line: Int? = nil, lineText: String? = nil) {
        self.sha = sha
        self.subject = subject
        self.author = author
        self.committedAt = committedAt
        self.provenance = provenance
        self.file = file
        self.line = line
        self.lineText = lineText
    }
}

extension WorkspaceService {
    public static let provenanceNotesRef = "refs/notes/veil"

    public func currentHead(workspace: String) async -> String? {
        await git.value(["rev-parse", "--verify", "--quiet", "HEAD"], in: workspace)
    }

    public func newCommits(workspace: String, from base: String?, to head: String, limit: Int = 50) async throws -> [String] {
        guard !head.isEmpty, !head.hasPrefix("-") else {
            throw GitError(step: "rev-list", exitCode: 128, detail: "invalid head")
        }
        if let base {
            guard !base.isEmpty, !base.hasPrefix("-") else {
                throw GitError(step: "rev-list", exitCode: 128, detail: "invalid base")
            }
            if base == head { return [] }
        }
        let range = base.map { "\($0)..\(head)" } ?? head
        let output = try await git.run(["rev-list", "--max-count=\(max(1, limit))", range], in: workspace, readOnly: true)
        return output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    }

    public func recordProvenance(_ provenance: CommitProvenance, for commits: [String], in workspace: String) async throws -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(provenance)
        let jsonString = String(decoding: data, as: UTF8.self)
        var written = 0
        for sha in commits where !sha.isEmpty && !sha.hasPrefix("-") {
            if await git.value(["notes", "--ref=\(Self.provenanceNotesRef)", "show", "--", sha], in: workspace) != nil {
                continue
            }
            try await git.run(["notes", "--ref=\(Self.provenanceNotesRef)", "add", "-m", jsonString, "--", sha],
                              in: workspace, extraEnvironment: Self.checkpointIdentity)
            written += 1
        }
        return written
    }

    public func readProvenance(commit: String, in workspace: String) async throws -> CommitAttribution {
        guard !commit.isEmpty, !commit.hasPrefix("-") else {
            throw GitError(step: "rev-parse", exitCode: 128, detail: "invalid commit")
        }
        let sha = try await git.run(["rev-parse", "--verify", "--quiet", "\(commit)^{commit}"], in: workspace, readOnly: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let logOutput = try await git.run(["log", "-1", "--no-color", "--format=%H%x1f%an%x1f%ct%x1f%s%x1f%B", sha, "--"],
                                          in: workspace, readOnly: true)
        let fields = logOutput.split(separator: "\u{1f}", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 5 else {
            throw GitError(step: "log", exitCode: 1, detail: "unexpected log format")
        }
        let resolvedSHA = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let author = fields[1]
        let committedAt = Date(timeIntervalSince1970: TimeInterval(fields[2]) ?? 0)
        let subject = fields[3]
        let body = fields[4]

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var provenance: CommitProvenance?
        if let note = await git.value(["notes", "--ref=\(Self.provenanceNotesRef)", "show", "--", resolvedSHA], in: workspace),
           let noteData = note.data(using: .utf8),
           let decoded = try? decoder.decode(CommitProvenance.self, from: noteData) {
            provenance = decoded
        } else {
            provenance = Self.parseProvenanceTrailers(in: body, committedAt: committedAt)
        }

        return CommitAttribution(sha: resolvedSHA, subject: subject, author: author, committedAt: committedAt, provenance: provenance)
    }

    public func whyLine(file: String, line: Int, in workspace: String) async throws -> CommitAttribution {
        guard line > 0, !file.isEmpty, !file.hasPrefix("-") else {
            throw GitError(step: "blame", exitCode: 128, detail: "invalid line spec")
        }
        let output = try await git.run(["blame", "--porcelain", "-L", "\(line),\(line)", "--", file], in: workspace, readOnly: true)
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard let header = lines.first, let shaToken = header.split(separator: " ", maxSplits: 1).first else {
            throw GitError(step: "blame", exitCode: 1, detail: "unexpected blame output")
        }
        let sha = String(shaToken)
        let lineText = lines.first(where: { $0.hasPrefix("\t") }).map { String($0.dropFirst()) }
        if sha.allSatisfy({ $0 == "0" }) {
            return CommitAttribution(sha: "", subject: "", author: "", committedAt: Date(timeIntervalSince1970: 0),
                                     provenance: nil, file: file, line: line, lineText: lineText)
        }
        var attribution = try await readProvenance(commit: sha, in: workspace)
        attribution.file = file
        attribution.line = line
        attribution.lineText = lineText
        return attribution
    }

    public func commitsAttributed(to threadID: String, in workspace: String, limit: Int = 100) async throws -> [CommitAttribution] {
        let clampedLimit = max(1, limit)
        let format = "%H%x1f%s%x1f%an%x1f%ct%x1f%N%x1f%b%x1e"
        guard let output = try? await git.run(
            ["log", "--all", "--notes=\(Self.provenanceNotesRef)", "-n", "1000", "--format=\(format)"],
            in: workspace,
            readOnly: true
        ) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var matches: [CommitAttribution] = []
        var seen: Set<String> = []
        for record in output.split(separator: "\u{1e}", omittingEmptySubsequences: true) {
            let fields = record.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 6 else { continue }
            let sha = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sha.isEmpty, seen.insert(sha).inserted else { continue }
            let subject = fields[1]
            let author = fields[2]
            let committedAt = Date(timeIntervalSince1970: TimeInterval(fields[3]) ?? 0)
            let note = fields[4].trimmingCharacters(in: .whitespacesAndNewlines)
            let body = fields[5]
            let provenance: CommitProvenance?
            if !note.isEmpty, let noteData = note.data(using: .utf8),
               let decoded = try? decoder.decode(CommitProvenance.self, from: noteData) {
                provenance = decoded
            } else {
                provenance = Self.parseProvenanceTrailers(in: body, committedAt: committedAt)
            }
            if provenance?.threadID == threadID {
                matches.append(CommitAttribution(sha: sha, subject: subject, author: author, committedAt: committedAt, provenance: provenance))
                if matches.count >= clampedLimit { break }
            }
        }
        return matches
    }

    private static func parseProvenanceTrailers(in body: String, committedAt: Date) -> CommitProvenance? {
        var threadID: String?
        var turnID: String?
        var driver: String?
        var model: String?
        for rawLine in body.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if let value = trailerValue(line, key: "Veil-Thread:") { threadID = value }
            else if let value = trailerValue(line, key: "Veil-Turn:") { turnID = value }
            else if let value = trailerValue(line, key: "Veil-Driver:") { driver = value }
            else if let value = trailerValue(line, key: "Veil-Model:") { model = value }
        }
        guard let threadID, !threadID.isEmpty else { return nil }
        return CommitProvenance(threadID: threadID, turnID: turnID, driver: driver ?? "", model: model, prompt: nil, recordedAt: committedAt)
    }

    private static func trailerValue(_ line: String, key: String) -> String? {
        guard line.lowercased().hasPrefix(key.lowercased()) else { return nil }
        let value = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}
