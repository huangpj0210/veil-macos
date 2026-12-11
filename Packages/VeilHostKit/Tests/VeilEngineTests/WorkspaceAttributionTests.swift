import Foundation
import Testing
@testable import VeilEngine

@Suite struct WorkspaceAttributionTests {
    @Test func normalizesURIsPercentEncodingRelativePathsAndAliases() {
        let ws = "/private/tmp/my-repo"
        #expect(WorkspacePathNormalizer.relativePath(
            "file:///tmp/my-repo/Packages/VeilHostKit/Service%2BViewers.swift",
            workspace: ws
        ) == "Packages/VeilHostKit/Service+Viewers.swift")
        #expect(WorkspacePathNormalizer.relativePath(
            "/tmp/my-repo/Sources/./A/../B.swift",
            workspace: ws
        ) == "Sources/B.swift")
        #expect(WorkspacePathNormalizer.relativePath(
            "./Sources/./Main.swift",
            workspace: ws
        ) == "Sources/Main.swift")
        #expect(WorkspacePathNormalizer.relativePath("../outside.swift", workspace: ws) == nil)
        #expect(WorkspacePathNormalizer.relativePath("/tmp/other-repo/file.swift", workspace: ws) == nil)
        #expect(WorkspacePathNormalizer.relativePath("/private/tmp/my-repo/.git/HEAD", workspace: ws) == nil)
        #expect(WorkspacePathNormalizer.relativePath(".git", workspace: ws) == nil)
        #expect(WorkspacePathNormalizer.relativePath("   ", workspace: ws) == nil)
    }

    @Test func classifiesReadOnlyAndMutatingCommandsAndTools() {
        // Read-only commands
        #expect(!CommandMutationClassifier.mayMutateWorkspace("ls -la && git status -s"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("rg -n foo Sources | head -n 20"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("sed -n '1,20p' README.md"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("find Sources -name '*.swift'"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("git -C . diff --stat 2>&1"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("swift test --package-path Packages/VeilKit > /tmp/test.log 2>&1"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo \"a > b\" > /dev/null"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("git branch --list"))

        // Mutating commands
        #expect(CommandMutationClassifier.mayMutateWorkspace("python3 -c 'open(\"x.txt\",\"w\").write(\"hi\")'"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed -i '' 's/a/b/' Sources/File.swift"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ls -la > out.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("find . -name '*.tmp' -delete"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("git checkout -b other"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("make proto"))

        // Tools
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Read File"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "grep_search"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: "veil", tool: "veil_browser_snapshot"))
        #expect(CommandMutationClassifier.toolMayMutateWorkspace(server: "veil", tool: "veil_secret_exec"))
        #expect(CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "run_script"))
    }

    @Test func mainCheckoutTracksAttributedPathsAndWorktreeLeavesNil() throws {
        var h = Harness()
        let project = try h.addProject()

        let (mainThread, mainTurnRaw) = try h.createThread(project: project, mode: .main)
        let mainTurn = try #require(mainTurnRaw)
        #expect(h.thread(mainThread).attributedPaths == [])
        #expect(h.turn(mainTurn).attributedPaths == [])

        try h.agent(mainThread, mainTurn, .turnStarted(nativeTurnID: "t1"))

        // In-progress and declined fileChange items are not attributed.
        try h.agent(mainThread, mainTurn, .itemStarted(AgentItem(
            nativeID: "fc0",
            kind: .fileChange,
            status: .inProgress,
            fileChanges: [FileChangeRecord(path: "/Users/me/src/app/pending.swift", kind: .modify)]
        )))
        #expect(h.thread(mainThread).attributedPaths == [])

        try h.agent(mainThread, mainTurn, .itemCompleted(AgentItem(
            nativeID: "fc0",
            kind: .fileChange,
            status: .declined,
            fileChanges: [FileChangeRecord(path: "/Users/me/src/app/pending.swift", kind: .modify)]
        )))
        #expect(h.thread(mainThread).attributedPaths == [])

        // Completed fileChange normalizes file:// URI and %2B encoding.
        try h.agent(mainThread, mainTurn, .itemCompleted(AgentItem(
            nativeID: "fc1",
            kind: .fileChange,
            status: .completed,
            fileChanges: [FileChangeRecord(path: "file:///Users/me/src/app/Sources/Service%2BViewers.swift", kind: .modify)]
        )))
        #expect(h.thread(mainThread).attributedPaths == ["Sources/Service+Viewers.swift"])
        #expect(h.turn(mainTurn).attributedPaths == ["Sources/Service+Viewers.swift"])

        // Attribute via command during active turn, and again while settling.
        try h.run(.attributeChangedPaths(threadID: mainThread, turnID: mainTurn, paths: ["Sources/Gen.swift", "/other/outside.swift"]), origin: .system)
        #expect(h.thread(mainThread).attributedPaths == ["Sources/Gen.swift", "Sources/Service+Viewers.swift"])

        try h.agent(mainThread, mainTurn, .turnCompleted(.completed))
        #expect(h.thread(mainThread).settlingTurnID == mainTurn)
        try h.run(.attributeChangedPaths(threadID: mainThread, turnID: mainTurn, paths: ["Sources/Flushed.swift"]), origin: .system)
        #expect(h.thread(mainThread).attributedPaths == ["Sources/Flushed.swift", "Sources/Gen.swift", "Sources/Service+Viewers.swift"])

        // Once settled, further attributions for that turn are ignored.
        try h.run(.checkpointCaptured(threadID: mainThread, turnID: mainTurn, phase: .after, ref: "after-1",
                                      stats: ChangeStats(files: 3, additions: 3, deletions: 0),
                                      turnStats: ChangeStats(files: 3, additions: 3, deletions: 0)), origin: .system)
        try h.run(.attributeChangedPaths(threadID: mainThread, turnID: mainTurn, paths: ["Sources/Late.swift"]), origin: .system)
        #expect(h.thread(mainThread).attributedPaths == ["Sources/Flushed.swift", "Sources/Gen.swift", "Sources/Service+Viewers.swift"])

        // Worktree threads keep attributedPaths == nil.
        _ = h.takeOutbox()
        let (wtThread, wtTurnRaw) = try h.createThread(project: project, mode: .worktree)
        let wtTurn = try #require(wtTurnRaw)
        guard case let .prepareWorkspace(prep) = h.takeOutbox().first else { Issue.record("expected prepareWorkspace"); return }
        try h.run(.workspacePrepared(threadID: wtThread, result: .success(PreparedWorkspace(
            path: prep.path!, branch: prep.branch, isGit: true, baseCheckpoint: "wt-base"
        ))), origin: .system)
        #expect(h.thread(wtThread).attributedPaths == nil)
        #expect(h.turn(wtTurn).attributedPaths == nil)
    }
}
