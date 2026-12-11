import Foundation
import Testing
@testable import VeilWorkspace

@Suite struct CheckpointRestoreTests {
    @Test func restoreCheckpointRestoresTreeAndPreservesIgnoredAndStagingIndex() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-restore-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        let root = PathTools.canonical(base)!
        try await service.git.run(["init", "-q", "-b", "main"], in: root)
        try await service.git.run(["config", "user.email", "test@example.com"], in: root)
        try await service.git.run(["config", "user.name", "Test"], in: root)
        try "v1\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try "keep\n".write(toFile: "\(root)/keep.txt", atomically: true, encoding: .utf8)
        try "secret.log\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "."], in: root)
        try await service.git.run(["commit", "-q", "-m", "init"], in: root)

        // Stage something to prove staging area stays untouched.
        try "staged-v1\n".write(toFile: "\(root)/staged.txt", atomically: true, encoding: .utf8)
        try await service.git.run(["add", "staged.txt"], in: root)
        let stagedBefore = try await service.git.run(["diff", "--cached", "--name-only"], in: root)
        let headBefore = try await service.git.run(["rev-parse", "HEAD"], in: root)

        let targetRef = "refs/veil/checkpoints/thr_1/0001-before"
        _ = try await service.captureCheckpoint(workspace: root, ref: targetRef, parent: nil)

        // Mutate workspace: modify, delete, add nested new file, add ignored file.
        try "v2-dirty\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: "\(root)/keep.txt")
        try FileManager.default.createDirectory(atPath: "\(root)/nested/dir", withIntermediateDirectories: true)
        try "extra\n".write(toFile: "\(root)/nested/dir/new.txt", atomically: true, encoding: .utf8)
        try "local-ignored\n".write(toFile: "\(root)/secret.log", atomically: true, encoding: .utf8)

        let undoRef = "refs/veil/checkpoints/thr_1/pre-restore-1"
        let safety = try await service.restoreCheckpoint(workspace: root, targetRef: targetRef, undoRef: undoRef)
        #expect(safety.count == 40)

        #expect(try String(contentsOfFile: "\(root)/a.txt", encoding: .utf8) == "v1\n")
        #expect(try String(contentsOfFile: "\(root)/keep.txt", encoding: .utf8) == "keep\n")
        #expect(!FileManager.default.fileExists(atPath: "\(root)/nested/dir/new.txt"))
        #expect(!FileManager.default.fileExists(atPath: "\(root)/nested"))
        #expect(try String(contentsOfFile: "\(root)/secret.log", encoding: .utf8) == "local-ignored\n")
        #expect(try await service.git.run(["diff", "--cached", "--name-only"], in: root) == stagedBefore)
        #expect(try await service.git.run(["rev-parse", "HEAD"], in: root) == headBefore)

        // Undo ref preserves the pre-restore state.
        let undoFiles = try await service.git.run(["ls-tree", "-r", "--name-only", undoRef], in: root)
        #expect(undoFiles.contains("nested/dir/new.txt"))
    }

    private func makeRepo() async throws -> (WorkspaceService, String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-restore-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        let root = PathTools.canonical(base)!
        try await service.git.run(["init", "-q", "-b", "main"], in: root)
        try await service.git.run(["config", "user.email", "test@example.com"], in: root)
        try await service.git.run(["config", "user.name", "Test"], in: root)
        try "*.log\nignored-file\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
        try await service.git.run(["add", ".gitignore"], in: root)
        try await service.git.run(["commit", "-q", "-m", "init"], in: root)
        return (service, root)
    }

    @Test func restoreSwapsManagedFileAndDirectoryWithoutDeletingRestoredFiles() async throws {
        let (service, root) = try await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }

        // 1. Target has directory `foo/bar.txt`; current workspace replaced `foo` with a file.
        try FileManager.default.createDirectory(atPath: "\(root)/foo", withIntermediateDirectories: true)
        try "restored-bar\n".write(toFile: "\(root)/foo/bar.txt", atomically: true, encoding: .utf8)
        let dirTargetRef = "refs/veil/checkpoints/thr_swap/dir-target"
        _ = try await service.captureCheckpoint(workspace: root, ref: dirTargetRef, parent: nil)

        try FileManager.default.removeItem(atPath: "\(root)/foo")
        try "dirty-file\n".write(toFile: "\(root)/foo", atomically: true, encoding: .utf8)

        let undo1 = "refs/veil/checkpoints/thr_swap/undo-1"
        _ = try await service.restoreCheckpoint(workspace: root, targetRef: dirTargetRef, undoRef: undo1)
        #expect(try String(contentsOfFile: "\(root)/foo/bar.txt", encoding: .utf8) == "restored-bar\n")
        let undo1Tree = try await service.git.run(["ls-tree", "-r", "-z", "--name-only", undo1], in: root)
        #expect(undo1Tree.split(separator: "\0").map(String.init).contains("foo"))

        // 2. Target has file `foo`; current workspace replaced `foo` with nested dir + empty subdir.
        try FileManager.default.removeItem(atPath: "\(root)/foo")
        try "restored-file\n".write(toFile: "\(root)/foo", atomically: true, encoding: .utf8)
        let fileTargetRef = "refs/veil/checkpoints/thr_swap/file-target"
        _ = try await service.captureCheckpoint(workspace: root, ref: fileTargetRef, parent: nil)

        try FileManager.default.removeItem(atPath: "\(root)/foo")
        try FileManager.default.createDirectory(atPath: "\(root)/foo/sub", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/foo/empty", withIntermediateDirectories: true)
        try "nested-managed\n".write(toFile: "\(root)/foo/sub/a.txt", atomically: true, encoding: .utf8)

        let undo2 = "refs/veil/checkpoints/thr_swap/undo-2"
        _ = try await service.restoreCheckpoint(workspace: root, targetRef: fileTargetRef, undoRef: undo2)
        #expect(try String(contentsOfFile: "\(root)/foo", encoding: .utf8) == "restored-file\n")
        let undo2Tree = try await service.git.run(["ls-tree", "-r", "-z", "--name-only", undo2], in: root)
        #expect(undo2Tree.split(separator: "\0").map(String.init).contains("foo/sub/a.txt"))
    }

    @Test func restoreAbortsBeforeTouchingFilesOrUndoRefOnIgnoredPathConflicts() async throws {
        let (service, root) = try await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }

        // Case A: target wants file `foo`, disk has dir `foo` containing ignored `foo/secret.log` and managed `foo/a.txt`.
        try "target-foo\n".write(toFile: "\(root)/foo", atomically: true, encoding: .utf8)
        let fileTargetRef = "refs/veil/checkpoints/thr_conflict/file-target"
        _ = try await service.captureCheckpoint(workspace: root, ref: fileTargetRef, parent: nil)

        try FileManager.default.removeItem(atPath: "\(root)/foo")
        try FileManager.default.createDirectory(atPath: "\(root)/foo", withIntermediateDirectories: true)
        try "managed\n".write(toFile: "\(root)/foo/a.txt", atomically: true, encoding: .utf8)
        try "keep-secret\n".write(toFile: "\(root)/foo/secret.log", atomically: true, encoding: .utf8)

        let undoA = "refs/veil/checkpoints/thr_conflict/undo-a"
        await #expect(throws: GitError.self) {
            try await service.restoreCheckpoint(workspace: root, targetRef: fileTargetRef, undoRef: undoA)
        }
        #expect(try String(contentsOfFile: "\(root)/foo/secret.log", encoding: .utf8) == "keep-secret\n")
        #expect(try String(contentsOfFile: "\(root)/foo/a.txt", encoding: .utf8) == "managed\n")
        #expect(await service.git.value(["rev-parse", "--verify", "--quiet", undoA], in: root) == nil)

        // Case B: target wants dir `ignored-file/bar.txt`, disk has ignored file `ignored-file`.
        try FileManager.default.removeItem(atPath: "\(root)/foo")
        try "*.log\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: "\(root)/ignored-file", withIntermediateDirectories: true)
        try "dir-bar\n".write(toFile: "\(root)/ignored-file/bar.txt", atomically: true, encoding: .utf8)
        let dirTargetRef = "refs/veil/checkpoints/thr_conflict/dir-target"
        _ = try await service.captureCheckpoint(workspace: root, ref: dirTargetRef, parent: nil)
        let dirTargetFiles = try await service.git.run(["ls-tree", "-r", "-z", "--name-only", dirTargetRef], in: root)
        #expect(dirTargetFiles.split(separator: "\0").map(String.init).contains("ignored-file/bar.txt"))

        try "*.log\nignored-file\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: "\(root)/ignored-file")
        try "keep-ignored\n".write(toFile: "\(root)/ignored-file", atomically: true, encoding: .utf8)
        let undoB = "refs/veil/checkpoints/thr_conflict/undo-b"
        await #expect(throws: GitError.self) {
            try await service.restoreCheckpoint(workspace: root, targetRef: dirTargetRef, undoRef: undoB)
        }
        #expect(try String(contentsOfFile: "\(root)/ignored-file", encoding: .utf8) == "keep-ignored\n")
        #expect(await service.git.value(["rev-parse", "--verify", "--quiet", undoB], in: root) == nil)

        // Case C: target wants file `ignored-file`, disk has ignored file `ignored-file`.
        try FileManager.default.removeItem(atPath: "\(root)/ignored-file")
        try "tracked-ignored\n".write(toFile: "\(root)/ignored-file", atomically: true, encoding: .utf8)
        let sameFileRef = "refs/veil/checkpoints/thr_conflict/same-file"
        // Force-add or capture via removing ignore momentarily: simulate target checkpoint containing `ignored-file`.
        try "*.log\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
        _ = try await service.captureCheckpoint(workspace: root, ref: sameFileRef, parent: nil)
        try "*.log\nignored-file\n".write(toFile: "\(root)/.gitignore", atomically: true, encoding: .utf8)
        try "local-secret-value\n".write(toFile: "\(root)/ignored-file", atomically: true, encoding: .utf8)
        let undoC = "refs/veil/checkpoints/thr_conflict/undo-c"
        await #expect(throws: GitError.self) {
            try await service.restoreCheckpoint(workspace: root, targetRef: sameFileRef, undoRef: undoC)
        }
        #expect(try String(contentsOfFile: "\(root)/ignored-file", encoding: .utf8) == "local-secret-value\n")
        #expect(await service.git.value(["rev-parse", "--verify", "--quiet", undoC], in: root) == nil)
    }

    @Test func restoreHandlesNonASCIIAndSpacedPaths() async throws {
        let (service, root) = try await makeRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try FileManager.default.createDirectory(atPath: "\(root)/dir with space", withIntermediateDirectories: true)
        try "hello\n".write(toFile: "\(root)/新文件.md", atomically: true, encoding: .utf8)
        try "note\n".write(toFile: "\(root)/dir with space/note.txt", atomically: true, encoding: .utf8)
        let ref1 = "refs/veil/checkpoints/thr_unicode/1"
        _ = try await service.captureCheckpoint(workspace: root, ref: ref1, parent: nil)

        try "changed\n".write(toFile: "\(root)/新文件.md", atomically: true, encoding: .utf8)
        try "extra\n".write(toFile: "\(root)/多余 文件.txt", atomically: true, encoding: .utf8)
        _ = try await service.restoreCheckpoint(workspace: root, targetRef: ref1, undoRef: "refs/veil/checkpoints/thr_unicode/undo")

        #expect(try String(contentsOfFile: "\(root)/新文件.md", encoding: .utf8) == "hello\n")
        #expect(try String(contentsOfFile: "\(root)/dir with space/note.txt", encoding: .utf8) == "note\n")
        #expect(!FileManager.default.fileExists(atPath: "\(root)/多余 文件.txt"))
    }
}
