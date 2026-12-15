import Foundation

extension WorkspaceService {
    /// MA-30. Only the child delta relative to the parent's dispatch snapshot
    /// is eligible. Do not commit, switch branches or change the user's index.
    public func applyDelegation(in parent: String, base: String, reviewed: String,
                                recoveryRef: String) async throws -> String {
        guard [base, reviewed].allSatisfy({ [40, 64].contains($0.utf8.count) && $0.allSatisfy(\.isHexDigit) }),
              recoveryRef.hasPrefix("refs/veil/checkpoints/"), base != reviewed else {
            throw GitError(step: "review", exitCode: 1, detail: "invalid checkpoint")
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("veil-apply-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tmp) }
        let patch = tmp.appendingPathComponent("diff").path
        let options = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color"]
        try await git.run(options + ["--binary", "--full-index", "--src-prefix=a/", "--dst-prefix=b/",
                                     "--output=" + patch, base, reviewed, "--"], in: parent, readOnly: true)
        let head = await currentHead(workspace: parent)
        let recovery = try await captureCheckpoint(workspace: parent, ref: recoveryRef, parent: head)
        // A textual patch could cleanly apply to a different occurrence.
        // Require unchanged preimages for every affected path, including deletions.
        let names = tmp.appendingPathComponent("paths")
        try await git.run(options + ["--name-only", "-z", "--output=" + names.path, base, reviewed, "--"],
                          in: parent, readOnly: true)
        let raw = try Data(contentsOf: names)
        let paths = raw.split(separator: 0).compactMap { String(data: $0, encoding: .utf8) }
        guard !paths.isEmpty, paths.count == raw.filter({ $0 == 0 }).count else {
            throw GitError(step: "review", exitCode: 1, detail: "invalid paths")
        }
        for start in stride(from: 0, to: paths.count, by: 64) {
            let group = Array(paths[start..<min(paths.count, start + 64)])
            do {
                try await git.run(["--literal-pathspecs"] + options + ["--quiet", base, recovery, "--"] + group,
                                  in: parent, readOnly: true)
            } catch let error as GitError where error.exitCode == 1 {
                throw GitError(step: "conflict", exitCode: 1, detail: "parent changed")
            }
        }
        let args = ["apply", "--whitespace=nowarn"]
        try await git.run(args + ["--check", "--", patch], in: parent, readOnly: true)
        // Recheck immediately before the only working-tree write. Git's default
        // apply mode also rejects the entire patch when any hunk fails.
        let expected = try await git.run(["rev-parse", "--verify", recovery + "^{tree}"], in: parent, readOnly: true)
        guard try await snapshotTree(workspace: parent) == expected.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw GitError(step: "conflict", exitCode: 1, detail: "parent changed")
        }
        try await git.run(args + ["--", patch], in: parent)
        return recovery
    }
}
