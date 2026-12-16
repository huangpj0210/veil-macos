import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct ThreadWorkspacePlanTests {
    private let project = VPProject.with {
        $0.id = "app"
        $0.isGitRepo = true
        $0.rootPath = "/app"
    }

    private func thread(_ mode: VPWorkspaceMode, path: String = "/app") -> VPThreadSummary {
        .with {
            $0.id = "root"
            $0.projectID = mode == .scratch ? "" : "app"
            $0.workspaceMode = mode
            $0.workspacePath = path
            $0.status = .idle
        }
    }

    @Test func branchNameDoesNotDecideWorkspaceKind() {
        var main = thread(.main)
        main.branch = "feature/login"
        #expect(ThreadWorkspacePlan(thread: main, project: project).kind == .main)
        let tree = thread(.worktree, path: "/trees/feature")
        #expect(ThreadWorkspacePlan(thread: tree, project: project).kind == .worktree)
        #expect(!main.canPromoteWorkspace)
        #expect(!tree.canPromoteWorkspace)
    }

    @Test func delegatedStagesKeepTheActualCheckout() {
        let parent = thread(.worktree, path: "/trees/run")
        var stage = thread(.main, path: parent.workspacePath)
        stage.id = "stage"
        stage.parentThreadID = parent.id
        stage.roleID = "review"
        let shared = ThreadWorkspacePlan(thread: stage, project: nil, parent: parent)
        #expect(shared.sharesParent)
        #expect(shared.kind == .worktree)
        #expect(ThreadWorkspacePlan(thread: stage, project: project).kind == .worktree)

        stage.workspacePath = project.rootPath
        #expect(ThreadWorkspacePlan(thread: stage, project: project).kind == .main)
        stage.workspaceMode = .worktree
        stage.workspacePath = "/trees/isolated"
        #expect(!ThreadWorkspacePlan(thread: stage, project: project, parent: parent).sharesParent)
    }

    @Test func sharedScratchDoesNotOwnItsParentsFolder() {
        let parent = thread(.scratch, path: "/scratch/one")
        var child = parent
        child.id = "child"
        child.parentThreadID = parent.id
        child.workspaceMode = .main
        let plan = ThreadWorkspacePlan(thread: child, project: nil, parent: parent)
        #expect(plan.sharesParent)
        #expect(plan.kind == .scratch)
        #expect(!child.canPromoteWorkspace)
    }

    @Test func onlyOrdinaryScratchThreadsWithAPathCanBePromoted() {
        var scratch = thread(.scratch, path: "")
        #expect(!scratch.canPromoteWorkspace)
        scratch.workspacePath = "/scratch"
        #expect(scratch.canPromoteWorkspace)
        scratch.taskID = "task"
        #expect(!scratch.canPromoteWorkspace)
        scratch.taskID = ""
        scratch.chatKind = .direct
        #expect(!scratch.canPromoteWorkspace)
    }

    @Test func preparingAndFailedWorktreesAreDistinct() {
        var tree = thread(.worktree, path: "")
        tree.status = .preparing
        let plan = ThreadWorkspacePlan(thread: tree, project: project)
        #expect(plan.kind == .worktree)
        #expect(plan.availability == .preparing)
        tree.status = .failed
        #expect(ThreadWorkspacePlan(thread: tree, project: project).availability == .unavailable)
    }

    @Test func onlyWorkspaceFailuresOverrideTheLocationIcon() {
        var main = thread(.main)
        main.status = .failed
        main.statusError.code = VPErrorCode.threadCannotRun
        #expect(ThreadWorkspacePlan(thread: main, project: project).availability == .available)
        #expect(ThreadWorkspacePlan(thread: main, project: project, directoryMissing: true).availability == .unavailable)
        var offline = project
        offline.status = .unavailable
        #expect(ThreadWorkspacePlan(thread: main, project: offline).availability == .unavailable)
        main.statusError.code = VPErrorCode.workspaceFolderDenied
        #expect(ThreadWorkspacePlan(thread: main, project: project).availability == .unavailable)
    }
}
