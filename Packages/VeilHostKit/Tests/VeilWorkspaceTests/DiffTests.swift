import Foundation
import Testing
@testable import VeilWorkspace

private func repository() async throws -> (WorkspaceService, String) {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-diff-\(UUID().uuidString.prefix(8))").path
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
    let root = PathTools.canonical(base)!
    try await service.git.run(["init", "-q", "-b", "main"], in: root)
    try await service.git.run(["config", "user.email", "test@example.com"], in: root)
    try await service.git.run(["config", "user.name", "Test"], in: root)
    try "one\ntwo\nthree\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
    try "keep me\n".write(toFile: "\(root)/gone.txt", atomically: true, encoding: .utf8)
    try (1...40).map { "line \($0)" }.joined(separator: "\n").appending("\n").write(toFile: "\(root)/old name.txt", atomically: true, encoding: .utf8)
    try "*.log\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
    try await service.git.run(["add", "."], in: root)
    try await service.git.run(["commit", "-q", "-m", "init"], in: root)
    return (service, root)
}

private func commit(_ service: WorkspaceService, _ root: String, _ message: String) async throws {
    try await service.git.run(["add", "-A"], in: root)
    try await service.git.run(["commit", "-q", "-m", message], in: root)
}

@Suite struct DiffTests {
    @Test func uncommittedCoversEditsAddsDeletesRenamesAndUntrackedFiles() async throws {
        let (service, root) = try await repository()
        try "one\nTWO\nthree\nfour".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: "\(root)/gone.txt")
        try FileManager.default.moveItem(atPath: "\(root)/old name.txt", toPath: "\(root)/new name.txt")
        try "fresh\n".write(toFile: "\(root)/新文件.md", atomically: true, encoding: .utf8)
        try "noise\n".write(toFile: "\(root)/debug.log", atomically: true, encoding: .utf8)
        try Data([0, 1, 2, 3, 0, 255]).write(to: URL(fileURLWithPath: "\(root)/blob.bin"))

        let result = try await service.diff(workspace: root, .uncommitted)
        let byPath = Dictionary(uniqueKeysWithValues: result.files.map { ($0.path, $0) })
        #expect(Set(byPath.keys) == ["a.txt", "gone.txt", "new name.txt", "新文件.md", "blob.bin"])

        let edited = try #require(byPath["a.txt"])
        #expect(edited.kind == .modified)
        #expect(edited.additions == 2 && edited.deletions == 1)
        let lines = try #require(edited.hunks.first).lines
        #expect(lines.map(\.kind) == [.context, .removed, .added, .context, .added])
        #expect(lines[1] == DiffLine(kind: .removed, oldNumber: 2, newNumber: nil, text: "two"))
        #expect(lines[2] == DiffLine(kind: .added, oldNumber: nil, newNumber: 2, text: "TWO"))
        #expect(lines[3] == DiffLine(kind: .context, oldNumber: 3, newNumber: 3, text: "three"))
        #expect(lines.last?.noNewline == true)

        #expect(byPath["gone.txt"]?.kind == .deleted)
        #expect(byPath["新文件.md"]?.kind == .added)
        #expect(byPath["新文件.md"]?.hunks.first?.lines.first?.newNumber == 1)
        let renamed = try #require(byPath["new name.txt"])
        #expect(renamed.kind == .renamed && renamed.oldPath == "old name.txt")
        #expect(renamed.additions == 0 && renamed.deletions == 0 && !renamed.bodyOmitted)
        let binary = try #require(byPath["blob.bin"])
        #expect(binary.isBinary && binary.hunks.isEmpty && !binary.bodyOmitted)

        // The user's index is untouched by the snapshot.
        #expect(try await service.git.run(["diff", "--cached", "--name-only"], in: root).isEmpty)
    }

    @Test func revisionsCompareCheckpointsAndTheLiveTree() async throws {
        let (service, root) = try await repository()
        let before = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_d/0001-before", parent: nil)
        try "one\ntwo\nthree\nfour\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        let live = try await service.diff(workspace: root, .revisions(from: before, to: nil))
        #expect(live.files.map(\.path) == ["a.txt"])
        #expect(live.files.first?.hunks.first?.lines.last == DiffLine(kind: .added, oldNumber: nil, newNumber: 4, text: "four"))

        let after = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_d/0001-after", parent: before)
        try "later\n".write(toFile: "\(root)/later.txt", atomically: true, encoding: .utf8)
        let turn = try await service.diff(workspace: root, .revisions(from: before, to: after))
        #expect(turn.files.map(\.path) == ["a.txt"])
    }

    @Test func baseAndCommitsFollowTheBranch() async throws {
        let (service, root) = try await repository()
        try await service.git.run(["checkout", "-q", "-b", "veil/feature"], in: root)
        try "feature\n".write(toFile: "\(root)/feature.txt", atomically: true, encoding: .utf8)
        try await commit(service, root, "Add feature")
        try "one\ntwo\nthree\nmore\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try await commit(service, root, "Extend a")
        try "wip\n".write(toFile: "\(root)/wip.txt", atomically: true, encoding: .utf8)

        let base = try await service.diff(workspace: root, .base(branch: "main"))
        #expect(base.baseRef == "main")
        #expect(Set(base.files.map(\.path)) == ["feature.txt", "a.txt", "wip.txt"])

        let commits = try await service.diff(workspace: root, .commit(nil, branch: "main"))
        #expect(commits.commits.map(\.subject) == ["Extend a", "Add feature"])
        #expect(commits.commit == commits.commits.first?.sha)
        #expect(commits.files.map(\.path) == ["a.txt"])
        let first = try await service.diff(workspace: root, .commit(commits.commits.last?.sha, branch: "main"))
        #expect(first.files.map(\.path) == ["feature.txt"])

        await #expect(throws: GitError.self) { try await service.diff(workspace: root, .commit("--output=/tmp/x", branch: nil)) }
        await #expect(throws: GitError.self) { try await service.diff(workspace: root, .base(branch: "no-such-branch")) }
    }

    @Test func largeBodiesAreOmittedUntilAskedForByPath() async throws {
        let (service, root) = try await repository()
        try (1...50).map { "row \($0)" }.joined(separator: "\n").appending("\n").write(toFile: "\(root)/big.txt", atomically: true, encoding: .utf8)
        try "one\ntwo\nthree\nfour\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        let limits = DiffLimits(fileLines: 10, totalLines: 100, singleFileLines: 1000)

        let listing = try await service.diff(workspace: root, .uncommitted, limits: limits)
        let big = try #require(listing.files.first { $0.path == "big.txt" })
        #expect(big.bodyOmitted && big.hunks.isEmpty && big.additions == 50)
        #expect(listing.files.first { $0.path == "a.txt" }?.hunks.isEmpty == false)

        let single = try await service.diff(workspace: root, .uncommitted, path: "big.txt", limits: limits)
        #expect(single.files.count == 1)
        #expect(single.files.first?.bodyOmitted == false)
        #expect(single.files.first?.hunks.first?.lines.count == 50)
    }

    @Test func emptyRepositoryDiffsAgainstTheEmptyTree() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-diff-empty-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        try await service.git.run(["init", "-q"], in: base)
        try "hello\r\nworld\r\n".write(toFile: "\(base)/crlf.txt", atomically: true, encoding: .utf8)
        let result = try await service.diff(workspace: base, .uncommitted)
        #expect(result.files.map(\.kind) == [.added])
        #expect(result.files.first?.hunks.first?.lines.map(\.text) == ["hello", "world"])
        #expect(try await service.diff(workspace: base, .commit(nil, branch: nil)).commits.isEmpty)
    }

    @Test func parsers() {
        #expect(DiffParser.hunkHeader("@@ -3 +3,2 @@ func f() {") == DiffHunk(oldStart: 3, oldCount: 1, newStart: 3, newCount: 2,
                                                                           section: "func f() {", lines: []))
        #expect(DiffParser.hunkHeader("@@ -0,0 +1 @@")?.newCount == 1)
        #expect(DiffParser.hunkHeader("not a hunk") == nil)
        #expect(DiffParser.unquote("\"tab\\there\"") == "tab\there")
        #expect(DiffParser.unquote("\"\\346\\226\\260.md\"") == "新.md")
        #expect(DiffParser.unquote("plain name") == "plain name")
        #expect(DiffParser.numstat("1\t2\ta.txt\u{0}-\t-\tbin\u{0}0\t0\t\u{0}old\u{0}new\u{0}") == [
            .init(path: "a.txt", oldPath: nil, additions: 1, deletions: 2, isBinary: false),
            .init(path: "bin", oldPath: nil, additions: 0, deletions: 0, isBinary: true),
            .init(path: "new", oldPath: "old", additions: 0, deletions: 0, isBinary: false),
        ])
        #expect(DiffParser.nameStatus("A\u{0}x\u{0}R087\u{0}o\u{0}n\u{0}D\u{0}y\u{0}") == ["x": .added, "n": .renamed, "y": .deleted])
        #expect(WorkspaceService.isObjectName("0a1b2c3d"))
        #expect(!WorkspaceService.isObjectName("HEAD"))
        #expect(!WorkspaceService.isObjectName("--output"))
    }

    @Test func spacedPathKeepsPatchHunksAndMaxBodyBytesOmitsOversizedBodies() async throws {
        let (service, root) = try await repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "base\n".write(toFile: root + "/new file.txt", atomically: true, encoding: .utf8)
        try await commit(service, root, "init")

        let longContent = (0..<20).map { "line \($0) " + String(repeating: "x", count: 20) }.joined(separator: "\n") + "\n"
        try longContent.write(toFile: root + "/new file.txt", atomically: true, encoding: .utf8)

        let normal = try await service.diff(workspace: root, .uncommitted)
        let spaced = try #require(normal.files.first { $0.path == "new file.txt" })
        #expect(!spaced.bodyOmitted)
        #expect(!spaced.hunks.isEmpty)
        #expect(DiffParser.sidePath("b/new file.txt\t") == "new file.txt")

        let capped = try await service.diff(workspace: root, .uncommitted, limits: DiffLimits(maxBodyBytes: 64))
        let cappedFile = try #require(capped.files.first { $0.path == "new file.txt" })
        #expect(cappedFile.bodyOmitted)
        #expect(cappedFile.hunks.isEmpty)
    }

    @Test func rootCommitDiffsAgainstTheEmptyTree() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-diff-root-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        let root = PathTools.canonical(base)!
        try await service.git.run(["init", "-q", "-b", "main"], in: root)
        try await service.git.run(["config", "user.email", "test@example.com"], in: root)
        try await service.git.run(["config", "user.name", "Test"], in: root)
        try "hello\nworld\n".write(toFile: "\(root)/seed.txt", atomically: true, encoding: .utf8)
        try "sub\n".write(toFile: "\(root)/notes.md", atomically: true, encoding: .utf8)
        try await commit(service, root, "root commit")

        let single = try await service.diff(workspace: root, .commit(nil, branch: nil))
        let rootSHA = try #require(single.commit)
        #expect(single.commits.count == 1)
        let byPath = Dictionary(uniqueKeysWithValues: single.files.map { ($0.path, $0) })
        #expect(Set(byPath.keys) == ["seed.txt", "notes.md"])
        #expect(byPath["seed.txt"]?.kind == .added)
        #expect(byPath["seed.txt"]?.hunks.first?.lines.map(\.text) == ["hello", "world"])
        #expect(byPath["notes.md"]?.kind == .added)
        #expect(byPath["notes.md"]?.hunks.first?.lines.map(\.text) == ["sub"])

        try "second\n".write(toFile: "\(root)/second.txt", atomically: true, encoding: .utf8)
        try await commit(service, root, "second commit")
        let explicitRoot = try await service.diff(workspace: root, .commit(rootSHA, branch: nil))
        #expect(Set(explicitRoot.files.map(\.path)) == ["seed.txt", "notes.md"])
        #expect(explicitRoot.files.allSatisfy { $0.kind == .added })

        await #expect(throws: GitError.self) {
            try await service.diff(workspace: root, .commit("deadbeefdeadbeefdeadbeefdeadbeefdeadbeef", branch: nil))
        }
    }

    @Test func allowedPathsFiltersDiffFilesAndOmitsUnattributedWork() async throws {
        let (service, root) = try await repository()
        let before = try await service.captureCheckpoint(workspace: root, ref: "refs/veil/checkpoints/thr_filter/0001-before", parent: nil)
        try "one\nTWO\nthree\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try "mine\n".write(toFile: "\(root)/mine.txt", atomically: true, encoding: .utf8)
        try "theirs\n".write(toFile: "\(root)/theirs.txt", atomically: true, encoding: .utf8)

        let filtered = try await service.diff(workspace: root, .revisions(from: before, to: nil), allowedPaths: ["mine.txt"])
        #expect(filtered.files.map(\.path) == ["mine.txt"])

        let empty = try await service.diff(workspace: root, .revisions(from: before, to: nil), allowedPaths: [])
        #expect(empty.files.isEmpty)
    }
}
