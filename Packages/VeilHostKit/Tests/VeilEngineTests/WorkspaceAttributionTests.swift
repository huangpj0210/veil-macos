import Foundation
import Testing
@testable import VeilEngine

@Suite struct WorkspaceAttributionTests {
    @Test func overlapRadarUpdatesBothSidesWithoutBumpingThePeer() throws {
        var h = Harness()
        let project = try h.addProject()
        let (first, firstTurn) = try h.createThread(project: project)
        let (second, secondTurn) = try h.createThread(project: project)
        try h.run(.checkpointCaptured(threadID: first, turnID: firstTurn!, phase: .after, ref: "a", stats: nil,
                                      changedPaths: ["File.txt", "a.swift"]), origin: .system)
        let date = h.thread(first).updatedAt
        try h.run(.checkpointCaptured(threadID: second, turnID: secondTurn!, phase: .after, ref: "b", stats: nil,
                                      changedPaths: ["File.txt"]), origin: .system)
        #expect(h.thread(first).workspaceOverlaps?.first?.peerFirst == true)
        #expect(h.thread(first).workspaceOverlaps?.first?.peer == second)
        #expect(h.thread(second).workspaceOverlaps?.first?.example == "File.txt")
        #expect(h.thread(second).workspaceOverlaps?.first?.peerFirst == false)
        #expect(h.thread(first).updatedAt == date)
        try h.run(.setLifecycle(threadID: second, lifecycle: .done, pinned: nil))
        #expect(h.thread(first).workspaceOverlaps == nil)
        #expect(h.thread(second).workspaceOverlaps == nil)
    }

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
        #expect(WorkspacePathNormalizer.relativePath("/custom-repo/file.swift", workspace: "/private/custom-repo") == nil)
        #expect(WorkspacePathNormalizer.relativePath("/private/custom-repo/file.swift", workspace: "/custom-repo") == nil)
        #expect(WorkspacePathNormalizer.relativePath("/private/var/folders/work/file.swift", workspace: "/var/folders/work") == "file.swift")
        #expect(WorkspacePathNormalizer.relativePath("/private/tmp/my-repo/.git/HEAD", workspace: ws) == nil)
        #expect(WorkspacePathNormalizer.relativePath(".git", workspace: ws) == nil)
        #expect(WorkspacePathNormalizer.relativePath("   ", workspace: ws) == nil)
    }

    @Test func classifiesReadOnlyAndMutatingCommandsAndTools() {
        // Read-only commands
        #expect(!CommandMutationClassifier.mayMutateWorkspace("ls -la && git status -s"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("rg -n foo Sources | head -n 20"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("sed -n '1,20p' README.md"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("sed -n '/write/p' README.md"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("sed -n '/semi;colon/p' README.md"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("sed 's/write/read/' README.md"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("sort -n input.txt | head"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("tree -L 2 ."))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("yq '.a' input.yaml"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("jq '.a' input.json"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("find Sources -name '*.swift'"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("fd swift Sources"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("ag foo Sources"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("ack foo Sources"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("bat Sources/App.swift"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("git -C . diff --stat 2>&1"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("swift test --package-path Packages/VeilKit > /tmp/test.log 2>&1"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo \"a > b\" > /dev/null"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo \"<(touch out.txt)\""))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo hi &> /dev/null"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/sub/../veil-test.log"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("git branch --list"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("git diff -- --output"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("git log --oneline -5"))

        // Mutating commands
        #expect(CommandMutationClassifier.mayMutateWorkspace("diff <(touch out.txt) file.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("cat > >(tee out.txt)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("cat =(touch out.txt)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("cat ${foo::=$(touch out.txt)}; cat ${(e)foo}"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("cat ${(e)foo}"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo \"${(e)foo}\""))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo '${(e)foo}'"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo ${foo}"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ls -d *(e:touch out.txt:)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ls -d x*(e+touch out.txt+)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ls -d x*(+sh)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ls -d x*('e':touch out.txt:)"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo \"(e: still quoted)\""))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo '(e: still quoted)'"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("DYLD_INSERT_LIBRARIES=/tmp/evil.dylib ls"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("BASH_ENV=/tmp/evil ls"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ZSHENV=/tmp/evil ls"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("env DYLD_INSERT_LIBRARIES=/tmp/evil.dylib ls"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=evil git status"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("GIT_CONFIG_GLOBAL=/tmp/evilconfig git status"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("GIT_DIR=/tmp/evilrepo/.git git log"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("LANG=C grep foo Sources"))
        #expect(!CommandMutationClassifier.mayMutateWorkspace("echo \"(e: not a glob inside quotes)\""))
        #expect(CommandMutationClassifier.mayMutateWorkspace("rg --pre cat pattern Sources"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("rg --pre=cat pattern Sources"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("fd swift -x touch {}"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("fd --exec touch {}"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("fd --exec-batch touch {}"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ag --pager pager-command foo Sources"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ag -P pager-command foo Sources"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ack --output output-expression foo Sources"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ack --pager pager-command foo Sources"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ack --regex regex-expression Sources"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("bat --pager pager-command Sources/App.swift"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("git diff --output out.patch"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("git log --output=log.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("git show --output=show.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("git blame --output blame.txt Package.swift"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("git shortlog --output shortlog.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sqlite3 -readonly data.db \"select writefile('out.txt','hi');\""))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sqlite3 -readonly data.db \".output out.txt\""))
        #expect(CommandMutationClassifier.mayMutateWorkspace("python3 -c 'open(\"x.txt\",\"w\").write(\"hi\")'"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed -i '' 's/a/b/' Sources/File.swift"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed 'w out.txt' input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed -n '1w out.txt' input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed -e 's/a/b/w out.txt' input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed '1{w out.txt}' input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed '1{w out.txt\n}' input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed -f script.sed input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed 'e echo hi' input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sed 's/.*/echo hi/e' input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sort -o out.txt input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sort --output=out.txt input.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("tree -o out.txt ."))
        #expect(CommandMutationClassifier.mayMutateWorkspace("yq -i '.a = 1' input.yaml"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("yq eval --inplace '.a = 1' input.yaml"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("jq --in-place '.a = 1' input.json"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("ls -la > out.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/../Users/shared/out.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /private/tmp/../../Users/shared/out.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/$redirect"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/*"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/../{e..e}tc/passwd"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/z1#"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/^z1"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/@(z1)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/+(z1)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/!(z1)"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/zd<1-1>"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > /tmp/zd<1-1>/../tmp/zt"))
        let outside = NSHomeDirectory() + "/Library/Caches/veil-redirection-target-" + UUID().uuidString
        let link = "/tmp/veil-redirection-link-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: outside)
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > \(link)/out.txt"))
        let fileLink = "/tmp/veil-redirection-file-" + UUID().uuidString
        try? FileManager.default.createSymbolicLink(atPath: fileLink, withDestinationPath: outside + "/created.txt")
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > \(fileLink)"))
        let hardLink = "/tmp/veil-redirection-hard-" + UUID().uuidString
        try? "x".write(toFile: outside + "/created.txt", atomically: true, encoding: .utf8)
        try? FileManager.default.linkItem(atPath: outside + "/created.txt", toPath: hardLink)
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > \(hardLink)"))
        let hardLast = hardLink.last!
        let braceHardLink = hardLink.dropLast() + "{\(hardLast)..\(hardLast)}"
        #expect(CommandMutationClassifier.mayMutateWorkspace("echo hi > \(braceHardLink)"))
        try? FileManager.default.removeItem(atPath: hardLink)
        try? FileManager.default.removeItem(atPath: fileLink)
        try? FileManager.default.removeItem(atPath: link)
        try? FileManager.default.removeItem(atPath: outside)
        #expect(CommandMutationClassifier.mayMutateWorkspace("sleep 1 & touch out.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("sleep 1&touch out.txt"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("find . -name '*.tmp' -delete"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("git checkout -b other"))
        #expect(CommandMutationClassifier.mayMutateWorkspace("make proto"))

        // Tools
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Read File"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "grep_search"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: "veil", tool: "veil_browser_snapshot"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Called veil_browser_eval from veil"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "veil_veil_browser_open"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Read shell"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Listed MCP tools for veil"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Fetched https://example.com"))
        #expect(!CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Searched web for test"))
        #expect(CommandMutationClassifier.toolMayMutateWorkspace(server: "veil", tool: "veil_secret_exec"))
        #expect(CommandMutationClassifier.toolMayMutateWorkspace(server: nil, tool: "Called veil_secret_exec from veil"))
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
