import Foundation
import Testing
@testable import VeilWorkspace

@Suite struct WorkspaceFilesTests {
    private func makeWorkspace() throws -> (WorkspaceService, String, String) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("veil-ws-files-\(UUID().uuidString.prefix(8))").path
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("veil-ws-outside-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(base)/.git", withIntermediateDirectories: true)
        try "[core]\n".write(toFile: "\(base)/.git/config", atomically: true, encoding: .utf8)
        try "SECRET=1\n".write(toFile: "\(base)/.env", atomically: true, encoding: .utf8)
        try "hello\n".write(toFile: "\(base)/alpha.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: "\(base)/src", withIntermediateDirectories: true)
        try "print(1)\n".write(toFile: "\(base)/src/main.swift", atomically: true, encoding: .utf8)
        try "outside\n".write(toFile: "\(outside)/secret.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: "\(base)/escape.txt", withDestinationPath: "\(outside)/secret.txt")
        let service = WorkspaceService(git: GitClient(environment: ProcessInfo.processInfo.environment))
        let canonical = PathTools.canonical(base)!
        return (service, canonical, outside)
    }

    @Test func listDirectorySortsFoldersFirstSkipsGitAndEscapingSymlinks() throws {
        let (service, root, outside) = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }

        let entries = try service.listDirectory(workspace: root, directory: "")
        #expect(entries.map(\.name) == ["src", ".env", "alpha.txt"])
        #expect(entries[0].isDirectory == true)
        #expect(entries[1].isDirectory == false)
        #expect(entries.contains { $0.name == ".git" } == false)
        #expect(entries.contains { $0.name == "escape.txt" } == false)

        let nested = try service.listDirectory(workspace: root, directory: "src")
        #expect(nested.map(\.path) == ["src/main.swift"])
        #expect(nested.first?.isDirectory == false)
    }

    @Test func readFileHandlesTextBinaryOversizedAndSecurityGuards() throws {
        let (service, root, outside) = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }

        let text = try service.readFile(workspace: root, path: "src/main.swift")
        #expect(text.path == "src/main.swift")
        #expect(text.content == "print(1)\n")
        #expect(!text.sha256.isEmpty)
        #expect(text.isBinary == false)
        #expect(text.tooLarge == false)

        let binaryData = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01])
        try binaryData.write(to: URL(fileURLWithPath: "\(root)/icon.png"))
        let binary = try service.readFile(workspace: root, path: "icon.png")
        #expect(binary.isBinary == true)
        #expect(binary.content.isEmpty)

        let huge = String(repeating: "a", count: 4096)
        try huge.write(toFile: "\(root)/big.txt", atomically: true, encoding: .utf8)
        let tooLarge = try service.readFile(workspace: root, path: "big.txt", maxBytes: 1024)
        #expect(tooLarge.tooLarge == true)
        #expect(tooLarge.content.isEmpty)
        #expect(tooLarge.sizeBytes == 4096)

        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.readFile(workspace: root, path: "../secret.txt")
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.readFile(workspace: root, path: "/etc/passwd")
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.readFile(workspace: root, path: ".git/config")
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.readFile(workspace: root, path: "escape.txt")
        }
        #expect(throws: WorkspaceFileError.isDirectory) {
            _ = try service.readFile(workspace: root, path: "src")
        }
    }

    @Test func readFileReturnsImageBytesForRasterFormatsAndTextForSVG() throws {
        let (service, root, outside) = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }

        // Valid PNG magic header + body larger than defaultReadMaxBytes (512 KiB) up to imageReadMaxBytes (6 MiB).
        var largePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        largePNG.append(Data(repeating: 0x00, count: 600 * 1024))
        try largePNG.write(to: URL(fileURLWithPath: "\(root)/screenshot.png"))
        let pngResult = try service.readFile(workspace: root, path: "screenshot.png")
        #expect(pngResult.isBinary == true)
        #expect(pngResult.tooLarge == false)
        #expect(pngResult.mediaType == "image/png")
        #expect(pngResult.data == largePNG)
        #expect(pngResult.content.isEmpty)

        // Extensionless PNG > 512 KiB is detected via magic-byte peek.
        try largePNG.write(to: URL(fileURLWithPath: "\(root)/raw_capture"))
        let magicPNG = try service.readFile(workspace: root, path: "raw_capture")
        #expect(magicPNG.isBinary == true)
        #expect(magicPNG.tooLarge == false)
        #expect(magicPNG.mediaType == "image/png")
        #expect(magicPNG.data.count == largePNG.count)

        // Oversized image preserves mediaType while omitting raw bytes.
        let oversizedPNG = try service.readFile(workspace: root, path: "screenshot.png", maxBytes: 1024)
        #expect(oversizedPNG.tooLarge == true)
        #expect(oversizedPNG.mediaType == "image/png")
        #expect(oversizedPNG.data.isEmpty)

        // SVG remains UTF-8 text (`isBinary == false`) while advertising `image/svg+xml`.
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle cx="8" cy="8" r="6"/></svg>"#
        try svg.write(toFile: "\(root)/logo.svg", atomically: true, encoding: .utf8)
        let svgResult = try service.readFile(workspace: root, path: "logo.svg")
        #expect(svgResult.isBinary == false)
        #expect(svgResult.mediaType == "image/svg+xml")
        #expect(svgResult.content == svg)
        #expect(svgResult.data.isEmpty)

        // Arbitrary non-image binary files do not ship raw bytes over VP.
        let zipLike = Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x01, 0x02])
        try zipLike.write(to: URL(fileURLWithPath: "\(root)/archive.zip"))
        let nonImageBinary = try service.readFile(workspace: root, path: "archive.zip")
        #expect(nonImageBinary.isBinary == true)
        #expect(nonImageBinary.mediaType.isEmpty)
        #expect(nonImageBinary.data.isEmpty)

        // Plain UTF-8 text starting with "BM" must never be misclassified as a BMP image.
        let bmText = "BM25 ranking overview and notes for search indexing.\n"
        try bmText.write(toFile: "\(root)/notes.md", atomically: true, encoding: .utf8)
        let bmRead = try service.readFile(workspace: root, path: "notes.md")
        #expect(bmRead.isBinary == false)
        #expect(bmRead.mediaType.isEmpty)
        #expect(bmRead.content == bmText)
    }

    @Test func writeFileChecksOptimisticSHA256AndBounds() throws {
        let (service, root, outside) = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }

        let initial = try service.readFile(workspace: root, path: "alpha.txt")
        let saved = try service.writeFile(
            workspace: root,
            path: "alpha.txt",
            content: "updated\n",
            expectedSHA256: initial.sha256
        )
        #expect(saved.path == "alpha.txt")
        #expect(saved.sha256 != initial.sha256)
        #expect(try String(contentsOfFile: "\(root)/alpha.txt", encoding: .utf8) == "updated\n")

        // Stale SHA-256 must fail with conflict and leave file untouched.
        do {
            _ = try service.writeFile(
                workspace: root,
                path: "alpha.txt",
                content: "stale write\n",
                expectedSHA256: initial.sha256
            )
            Issue.record("expected conflict error")
        } catch let error as WorkspaceFileError {
            guard case let .conflict(actual) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(actual == saved.sha256)
        }
        #expect(try String(contentsOfFile: "\(root)/alpha.txt", encoding: .utf8) == "updated\n")

        // Empty expectedSHA256 acts as explicit overwrite.
        let overwritten = try service.writeFile(
            workspace: root,
            path: "alpha.txt",
            content: "forced\n",
            expectedSHA256: nil
        )
        #expect(overwritten.sizeBytes == 7)
        #expect(try String(contentsOfFile: "\(root)/alpha.txt", encoding: .utf8) == "forced\n")

        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.writeFile(workspace: root, path: "escape.txt", content: "hack", expectedSHA256: nil)
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.writeFile(workspace: root, path: ".git/config", content: "hack", expectedSHA256: nil)
        }
    }

    @Test func readAndWriteRejectFIFOsInsteadOfBlocking() throws {
        let (service, root, outside) = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let fifo = "\(root)/pipe"
        #expect(mkfifo(fifo, 0o600) == 0)

        // A writer parked on the FIFO: a blocking reader would consume the byte
        // and fail these expectations by returning instead of throwing.
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/bin/sh")
        writer.arguments = ["-c", "printf x > '\(fifo)'"]
        try writer.run()
        defer {
            writer.terminate()
            writer.waitUntilExit()
        }

        #expect(throws: WorkspaceFileError.notRegularFile) {
            _ = try service.readFile(workspace: root, path: "pipe")
        }
        #expect(throws: WorkspaceFileError.notRegularFile) {
            _ = try service.writeFile(workspace: root, path: "pipe", content: "x", expectedSHA256: nil)
        }
    }

    @Test func gitProtectionBlocksCaseVariantsAndInWorkspaceSymlinks() throws {
        let (service, root, outside) = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }

        // Symlink inside workspace pointing to .git/config must be blocked on all filesystems.
        try FileManager.default.createDirectory(atPath: "\(root)/.git/hooks", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: "\(root)/git-config-link", withDestinationPath: "\(root)/.git/config")
        try FileManager.default.createSymbolicLink(atPath: "\(root)/git-dir-link", withDestinationPath: "\(root)/.git")

        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.readFile(workspace: root, path: ".GIT/config")
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.listDirectory(workspace: root, directory: ".GIT")
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.writeFile(workspace: root, path: ".GIT/config", content: "[core]\n", expectedSHA256: nil)
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.readFile(workspace: root, path: "git-config-link")
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.writeFile(workspace: root, path: "git-config-link", content: "[core]\n", expectedSHA256: nil)
        }
        #expect(throws: WorkspaceFileError.outsideWorkspace) {
            _ = try service.writeFile(workspace: root, path: "git-dir-link/hooks/pre-commit", content: "#!/bin/sh\n", expectedSHA256: nil)
        }
        let entries = try service.listDirectory(workspace: root, directory: "")
        #expect(!entries.contains { $0.name == "git-dir-link" || $0.name == "git-config-link" })
    }
}
