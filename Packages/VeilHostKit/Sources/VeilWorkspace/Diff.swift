import Foundation

public enum DiffLineKind: Sendable, Equatable { case context, added, removed }

public struct DiffLine: Sendable, Equatable {
    public var kind: DiffLineKind
    public var oldNumber: Int?
    public var newNumber: Int?
    public var text: String
    /// The file ends right after this line, without a newline.
    public var noNewline = false

    public init(kind: DiffLineKind, oldNumber: Int?, newNumber: Int?, text: String, noNewline: Bool = false) {
        self.kind = kind
        self.oldNumber = oldNumber
        self.newNumber = newNumber
        self.text = text
        self.noNewline = noNewline
    }
}

public struct DiffHunk: Sendable, Equatable {
    public var oldStart: Int
    public var oldCount: Int
    public var newStart: Int
    public var newCount: Int
    /// What git prints after the ranges, usually the enclosing function.
    public var section: String
    public var lines: [DiffLine]
}

public enum DiffChangeKind: Sendable, Equatable { case added, modified, deleted, renamed }

public struct DiffFile: Sendable, Equatable {
    /// Path after the change (before it, for deletions), relative to the workspace.
    public var path: String
    public var oldPath: String?
    public var kind: DiffChangeKind
    public var isBinary: Bool
    public var additions: Int
    public var deletions: Int
    /// Left out to stay within the budget; ask again for this path alone.
    public var bodyOmitted: Bool
    public var hunks: [DiffHunk]
}

public struct CommitSummary: Sendable, Equatable {
    public var sha: String
    public var subject: String
    public var author: String
    public var committedAt: Date
}

/// Budgets that keep one diff response bounded (§11.5). A file asked for by
/// path gets the larger single-file budget.
public struct DiffLimits: Sendable, Equatable {
    public var fileLines: Int
    public var totalLines: Int
    public var singleFileLines: Int
    public var lineLength: Int
    public var maxBodyBytes: Int

    public init(fileLines: Int = 3000, totalLines: Int = 20000, singleFileLines: Int = 50000, lineLength: Int = 2000,
                maxBodyBytes: Int = 4 * 1024 * 1024) {
        self.fileLines = fileLines
        self.totalLines = totalLines
        self.singleFileLines = singleFileLines
        self.lineLength = lineLength
        self.maxBodyBytes = maxBodyBytes
    }
}

/// What to compare (§9.4). A nil `to` means the live working tree, untracked
/// files included and ignored files excluded.
public enum DiffQuery: Sendable, Equatable {
    case revisions(from: String?, to: String?)
    case uncommitted
    case base(branch: String)
    /// One commit against its parent; candidates are the commits since the
    /// merge base with `branch` (or the latest on HEAD).
    case commit(String?, branch: String?)
}

public struct DiffResult: Sendable, Equatable {
    public var files: [DiffFile]
    /// For `.commit`: the commit shown and the candidates, newest first.
    public var commit: String?
    public var commits: [CommitSummary]
    /// For `.base`: the ref actually compared against.
    public var baseRef: String?

    public init(files: [DiffFile], commit: String? = nil, commits: [CommitSummary] = [], baseRef: String? = nil) {
        self.files = files
        self.commit = commit
        self.commits = commits
        self.baseRef = baseRef
    }
}

extension WorkspaceService {
    /// One diff over the workspace, by file and hunk, with rename detection
    /// and binary detection. Bodies beyond the budget are omitted.
    public func diff(workspace: String, _ query: DiffQuery, path: String? = nil, allowedPaths: Set<String>? = nil,
                     limits: DiffLimits = DiffLimits()) async throws -> DiffResult {
        switch query {
        case let .revisions(from, to):
            let target = try await resolveTarget(to, workspace: workspace)
            let source = try await resolveSource(from, workspace: workspace)
            return DiffResult(files: try await files(workspace: workspace, from: source, to: target, path: path, allowedPaths: allowedPaths, limits: limits), commits: [])
        case .uncommitted:
            let head = try await resolveSource(nil, workspace: workspace)
            let tree = try await snapshotTree(workspace: workspace)
            return DiffResult(files: try await files(workspace: workspace, from: head, to: tree, path: path, allowedPaths: allowedPaths, limits: limits), commits: [])
        case let .base(branch):
            let (ref, base) = try await mergeBase(workspace: workspace, branch: branch)
            let tree = try await snapshotTree(workspace: workspace)
            return DiffResult(files: try await files(workspace: workspace, from: base, to: tree, path: path, allowedPaths: allowedPaths, limits: limits), commits: [], baseRef: ref)
        case let .commit(requested, branch):
            let commits = try await recentCommits(workspace: workspace, branch: branch)
            guard let sha = requested ?? commits.first?.sha else { return DiffResult(files: [], commits: commits) }
            guard Self.isObjectName(sha) else { throw GitError(step: "rev-parse", exitCode: 128, detail: "invalid commit") }
            guard await git.value(["rev-parse", "--verify", "--quiet", "\(sha)^{commit}"], in: workspace) != nil else {
                throw GitError(step: "rev-parse", exitCode: 128, detail: "unknown commit")
            }
            let from: String
            if let parent = await git.value(["rev-parse", "--verify", "--quiet", "\(sha)^{commit}^"], in: workspace) {
                from = parent
            } else {
                from = try await emptyTree(workspace: workspace)
            }
            return DiffResult(files: try await files(workspace: workspace, from: from, to: sha, path: path, allowedPaths: allowedPaths, limits: limits), commit: sha, commits: commits)
        }
    }

    /// The working tree as a tree object (respecting .gitignore), built in a
    /// temporary index so the user's staging area stays untouched (§9.3).
    public func snapshotTree(workspace: String) async throws -> String {
        let index = (NSTemporaryDirectory() as NSString).appendingPathComponent("veil-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: index) }
        let indexEnvironment = ["GIT_INDEX_FILE": index]
        if await git.value(["rev-parse", "--verify", "--quiet", "HEAD"], in: workspace) != nil {
            try await git.run(["read-tree", "HEAD"], in: workspace, extraEnvironment: indexEnvironment)
        }
        try await git.run(["add", "-A", "--", "."], in: workspace, extraEnvironment: indexEnvironment)
        return try await git.run(["write-tree"], in: workspace, extraEnvironment: indexEnvironment).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Local commits since the merge base with the upstream of HEAD's history,
    /// falling back to the most recent commits on HEAD.
    public func recentCommits(workspace: String, branch: String? = nil, limit: Int = 50) async throws -> [CommitSummary] {
        guard await git.value(["rev-parse", "--verify", "--quiet", "HEAD"], in: workspace) != nil else { return [] }
        var range = ["HEAD"]
        if let branch, let base = try? await mergeBase(workspace: workspace, branch: branch),
           let head = await git.value(["rev-parse", "HEAD"], in: workspace), head != base.sha {
            range = ["\(base.sha)..HEAD"]
        }
        let output = try await git.run(["log", "--no-color", "--format=%H%x1f%an%x1f%ct%x1f%s%x1e", "-n", String(limit)] + range,
                                       in: workspace, readOnly: true)
        return output.split(separator: "\u{1e}").compactMap { record in
            let fields = record.trimmingCharacters(in: .newlines).split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4 else { return nil }
            return CommitSummary(sha: String(fields[0]), subject: String(fields[3]), author: String(fields[1]),
                                 committedAt: Date(timeIntervalSince1970: TimeInterval(fields[2]) ?? 0))
        }
    }

    /// The merge base of HEAD with `branch`, preferring the local branch and
    /// falling back to `origin/<branch>`.
    func mergeBase(workspace: String, branch: String) async throws -> (ref: String, sha: String) {
        for ref in ["refs/heads/\(branch)", "refs/remotes/origin/\(branch)"]
        where await git.value(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"], in: workspace) != nil {
            let sha = try await git.run(["merge-base", ref, "HEAD"], in: workspace, readOnly: true).trimmingCharacters(in: .whitespacesAndNewlines)
            return (ref.hasPrefix("refs/heads/") ? branch : "origin/\(branch)", sha)
        }
        throw GitError(step: "merge-base", exitCode: 128, detail: "unknown branch")
    }

    /// A revision to diff from; nil resolves to `HEAD` when commits exist, or the empty tree otherwise.
    private func resolveSource(_ revision: String?, workspace: String) async throws -> String {
        if let revision {
            guard !revision.hasPrefix("-"), !revision.isEmpty else {
                throw GitError(step: "rev-parse", exitCode: 128, detail: "invalid revision")
            }
            return revision
        }
        if let head = await git.value(["rev-parse", "--verify", "--quiet", "HEAD"], in: workspace) { return head }
        return try await emptyTree(workspace: workspace)
    }

    private func resolveTarget(_ revision: String?, workspace: String) async throws -> String {
        if let revision {
            guard !revision.hasPrefix("-"), !revision.isEmpty else {
                throw GitError(step: "rev-parse", exitCode: 128, detail: "invalid revision")
            }
            return revision
        }
        return try await snapshotTree(workspace: workspace)
    }

    private func emptyTree(workspace: String) async throws -> String {
        try await git.run(["hash-object", "-t", "tree", "/dev/null"], in: workspace, readOnly: true).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isObjectName(_ value: String) -> Bool {
        (4...64).contains(value.count) && value.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    private static let diffOptions = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "-M"]

    private func files(workspace: String, from: String, to: String, path: String?, allowedPaths: Set<String>?,
                       limits: DiffLimits) async throws -> [DiffFile] {
        guard !from.hasPrefix("-"), !to.hasPrefix("-") else {
            throw GitError(step: "diff", exitCode: 128, detail: "invalid revision")
        }
        // Listing always covers the whole diff so renames pair up even when
        // only one file's body is wanted.
        let numstat = try await git.run(Self.diffOptions + ["--numstat", "-z", "--end-of-options", from, to], in: workspace, readOnly: true)
        let status = try await git.run(Self.diffOptions + ["--name-status", "-z", "--end-of-options", from, to], in: workspace, readOnly: true)
        let kinds = DiffParser.nameStatus(status)
        var entries = DiffParser.numstat(numstat)
        if let path {
            entries = entries.filter { $0.path == path || $0.oldPath == path }
        }
        if let allowedPaths {
            guard !allowedPaths.isEmpty else { return [] }
            entries = entries.filter { entry in
                allowedPaths.contains(entry.path) || (entry.oldPath.map { allowedPaths.contains($0) } ?? false)
            }
        }

        // Choose bodies within the budget, in order, then fetch only those.
        var budget = path == nil ? limits.totalLines : limits.singleFileLines
        var wanted: [Int] = []
        for (index, entry) in entries.enumerated() where !entry.isBinary {
            let size = entry.additions + entry.deletions
            let cap = path == nil ? limits.fileLines : limits.singleFileLines
            guard size <= cap, size <= budget else { continue }
            budget -= size
            wanted.append(index)
        }
        var bodies: [String: DiffParser.Chunk] = [:]
        if !wanted.isEmpty {
            let everything = path == nil && allowedPaths == nil && wanted.count == entries.filter({ !$0.isBinary }).count
            let pathspecs = everything ? [] : ["--"] + wanted.flatMap { index in
                [entries[index].path] + (entries[index].oldPath.map { [$0] } ?? [])
            }.map { ":(literal)\($0)" }
            let patch = try await git.run(Self.diffOptions + ["--unified=3", "--end-of-options", from, to] + pathspecs, in: workspace, readOnly: true)
            var remainingBytes = limits.maxBodyBytes
            for chunk in DiffParser.chunks(patch, lineLength: limits.lineLength) {
                let chunkBytes = Self.chunkByteCount(chunk)
                guard chunkBytes <= remainingBytes else { continue }
                remainingBytes -= chunkBytes
                bodies[chunk.path] = chunk
            }
            // If CommandRunner truncated stdout mid-patch (e.g. a huge minified single-line file),
            // fetch remaining wanted entries individually so subsequent files are not lost.
            if wanted.count > 1 && patch.utf8.count >= (7 << 20) && remainingBytes > 0 {
                for index in wanted {
                    let entry = entries[index]
                    guard bodies[entry.path] == nil else { continue }
                    let singleSpecs = ["--", ":(literal)\(entry.path)"] + (entry.oldPath.map { [":(literal)\($0)"] } ?? [])
                    if let singlePatch = try? await git.run(Self.diffOptions + ["--unified=3", "--end-of-options", from, to] + singleSpecs, in: workspace, readOnly: true) {
                        for chunk in DiffParser.chunks(singlePatch, lineLength: limits.lineLength) {
                            let chunkBytes = Self.chunkByteCount(chunk)
                            guard chunkBytes <= remainingBytes else { continue }
                            remainingBytes -= chunkBytes
                            bodies[chunk.path] = chunk
                        }
                    }
                }
            }
        }

        return entries.map { entry in
            let chunk = bodies[entry.path]
            let kind: DiffChangeKind = entry.oldPath != nil ? .renamed : (kinds[entry.path] ?? chunk?.kind ?? .modified)
            return DiffFile(path: entry.path, oldPath: entry.oldPath, kind: kind, isBinary: entry.isBinary || chunk?.isBinary == true,
                            additions: entry.additions, deletions: entry.deletions,
                            bodyOmitted: !entry.isBinary && chunk == nil && entry.additions + entry.deletions > 0,
                            hunks: chunk?.hunks ?? [])
        }
    }

    private static func chunkByteCount(_ chunk: DiffParser.Chunk) -> Int {
        var bytes = chunk.path.utf8.count
        for hunk in chunk.hunks {
            bytes += hunk.section.utf8.count + 32
            for line in hunk.lines { bytes += line.text.utf8.count + 16 }
        }
        return bytes
    }
}

/// Parsers for git's machine-readable diff output.
enum DiffParser {
    struct Entry: Equatable {
        var path: String
        var oldPath: String?
        var additions: Int
        var deletions: Int
        var isBinary: Bool
    }

    /// `--name-status -z`: `M\0path\0`, `A\0…`, `D\0…`, `R100\0old\0new\0`.
    static func nameStatus(_ output: String) -> [String: DiffChangeKind] {
        var kinds: [String: DiffChangeKind] = [:]
        var fields = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)[...]
        while let status = fields.popFirst(), let letter = status.first {
            switch letter {
            case "R", "C":
                guard fields.popFirst() != nil, let new = fields.popFirst() else { return kinds }
                kinds[new] = letter == "R" ? .renamed : .added
            default:
                guard let path = fields.popFirst() else { return kinds }
                kinds[path] = letter == "A" ? .added : (letter == "D" ? .deleted : .modified)
            }
        }
        return kinds
    }

    /// `--numstat -z`: `A\tD\tpath\0`, or `A\tD\t\0old\0new\0` for renames.
    static func numstat(_ output: String) -> [Entry] {
        var entries: [Entry] = []
        var fields = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)[...]
        while let head = fields.popFirst() {
            let columns = head.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3 else { continue }
            let binary = columns[0] == "-" && columns[1] == "-"
            let additions = Int(columns[0]) ?? 0, deletions = Int(columns[1]) ?? 0
            if columns[2].isEmpty {
                guard let old = fields.popFirst(), let new = fields.popFirst() else { break }
                entries.append(Entry(path: new, oldPath: old, additions: additions, deletions: deletions, isBinary: binary))
            } else {
                entries.append(Entry(path: String(columns[2]), oldPath: nil, additions: additions, deletions: deletions, isBinary: binary))
            }
        }
        return entries
    }

    struct Chunk: Equatable {
        var path: String
        var kind: DiffChangeKind
        var isBinary: Bool
        var hunks: [DiffHunk]
    }

    /// Splits a unified patch into per-file chunks with parsed hunks.
    static func chunks(_ patch: String, lineLength: Int) -> [Chunk] {
        var chunks: [Chunk] = []
        var current: Chunk?
        var hunk: DiffHunk?
        var oldLine = 0, newLine = 0
        var oldRemaining = 0, newRemaining = 0
        var inHeader = false
        var minus: String?, plus: String?, renameTo: String?

        func closeHunk() {
            if let finished = hunk { current?.hunks.append(finished) }
            hunk = nil
        }
        func closeFile() {
            closeHunk()
            if var file = current {
                file.path = renameTo ?? plus ?? minus ?? file.path
                chunks.append(file)
            }
            current = nil
            minus = nil
            plus = nil
            renameTo = nil
        }

        // "\r\n" is a single Character, so split on either form of line end.
        for line in patch.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            if line.hasPrefix("diff --git ") {
                closeFile()
                current = Chunk(path: headerPath(line), kind: .modified, isBinary: false, hunks: [])
                inHeader = true
                continue
            }
            guard current != nil else { continue }
            if line.hasPrefix("@@") {
                closeHunk()
                inHeader = false
                guard let parsed = hunkHeader(line) else { continue }
                hunk = parsed
                oldLine = parsed.oldStart
                newLine = parsed.newStart
                oldRemaining = parsed.oldCount
                newRemaining = parsed.newCount
                continue
            }
            if inHeader {
                if line.hasPrefix("new file mode") { current?.kind = .added }
                else if line.hasPrefix("deleted file mode") { current?.kind = .deleted }
                else if line.hasPrefix("rename to ") { renameTo = unquote(line.dropFirst("rename to ".count)); current?.kind = .renamed }
                else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") { current?.isBinary = true }
                else if line.hasPrefix("--- ") { minus = sidePath(line.dropFirst(4)) }
                else if line.hasPrefix("+++ ") { plus = sidePath(line.dropFirst(4)) }
                continue
            }
            guard hunk != nil else { continue }
            if line.hasPrefix("\\") {
                if let last = hunk?.lines.indices.last { hunk?.lines[last].noNewline = true }
                continue
            }
            // The header's counts bound the body; `diff.suppressBlankEmpty`
            // prints a blank context line as an empty line.
            guard oldRemaining > 0 || newRemaining > 0 else { continue }
            let text = clip(line.dropFirst(), lineLength)
            switch line.first ?? " " {
            case "+":
                hunk?.lines.append(DiffLine(kind: .added, oldNumber: nil, newNumber: newLine, text: text))
                if newLine < Int.max { newLine += 1 }
                if newRemaining > 0 { newRemaining -= 1 }
            case "-":
                hunk?.lines.append(DiffLine(kind: .removed, oldNumber: oldLine, newNumber: nil, text: text))
                if oldLine < Int.max { oldLine += 1 }
                if oldRemaining > 0 { oldRemaining -= 1 }
            default:
                hunk?.lines.append(DiffLine(kind: .context, oldNumber: oldLine, newNumber: newLine, text: text))
                if oldLine < Int.max { oldLine += 1 }
                if newLine < Int.max { newLine += 1 }
                if oldRemaining > 0 { oldRemaining -= 1 }
                if newRemaining > 0 { newRemaining -= 1 }
            }
        }
        closeFile()
        return chunks
    }

    /// `@@ -a,b +c,d @@ section`; counts default to 1 when omitted.
    static func hunkHeader(_ line: Substring) -> DiffHunk? {
        let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "@@", parts[3] == "@@", parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func range(_ text: Substring) -> (Int, Int)? {
            let numbers = text.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard let start = Int(numbers[0]), start >= 0 else { return nil }
            let count = numbers.count > 1 ? (Int(numbers[1]) ?? 1) : 1
            guard count >= 0 else { return nil }
            return (start, count)
        }
        guard let old = range(parts[1]), let new = range(parts[2]) else { return nil }
        return DiffHunk(oldStart: old.0, oldCount: old.1, newStart: new.0, newCount: new.1, section: parts.count > 4 ? String(parts[4]) : "", lines: [])
    }

    /// `--- a/path` or `+++ b/path`; `/dev/null` means the side does not exist.
    /// Git appends a trailing tab when an unquoted path contains spaces.
    static func sidePath(_ text: Substring) -> String? {
        let trimmed = text.last == "\t" ? text.dropLast() : text
        let value = unquote(trimmed)
        guard value != "/dev/null" else { return nil }
        return value.hasPrefix("a/") || value.hasPrefix("b/") ? String(value.dropFirst(2)) : value
    }

    /// The `b/` side of `diff --git a/x b/x`, used only until a better header
    /// arrives (the line is ambiguous when paths contain spaces).
    static func headerPath(_ line: Substring) -> String {
        let rest = line.dropFirst("diff --git ".count)
        if let range = rest.range(of: " b/", options: .backwards) { return String(rest[range.upperBound...]) }
        return String(rest)
    }

    /// Undoes git's C-style quoting (`"a\tb"`, octal escapes for raw bytes).
    static func unquote(_ text: Substring) -> String {
        guard text.count >= 2, text.first == "\"", text.last == "\"" else { return String(text) }
        var bytes: [UInt8] = []
        var iterator = Array(text.dropFirst().dropLast().utf8).makeIterator()
        while let byte = iterator.next() {
            guard byte == UInt8(ascii: "\\"), let escaped = iterator.next() else { bytes.append(byte); continue }
            switch escaped {
            case UInt8(ascii: "n"): bytes.append(0x0A)
            case UInt8(ascii: "t"): bytes.append(0x09)
            case UInt8(ascii: "r"): bytes.append(0x0D)
            case UInt8(ascii: "a"): bytes.append(0x07)
            case UInt8(ascii: "b"): bytes.append(0x08)
            case UInt8(ascii: "f"): bytes.append(0x0C)
            case UInt8(ascii: "v"): bytes.append(0x0B)
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                var value = Int(escaped - UInt8(ascii: "0"))
                for _ in 0..<2 {
                    guard let digit = iterator.next(), digit >= UInt8(ascii: "0"), digit <= UInt8(ascii: "7") else { break }
                    value = value * 8 + Int(digit - UInt8(ascii: "0"))
                }
                bytes.append(UInt8(truncatingIfNeeded: value))
            default: bytes.append(escaped)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func clip(_ text: Substring, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : String(text)
    }
}
