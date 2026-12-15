import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilToolchain
import VeilWorkspace

extension HostContext {
    /// Routes for files, diffs, Git and worktrees.
    static func registerWorkspace(_ routes: inout HostRouter.Builder) {
        routes.on(.diffRead) { host, request, call in try await host.handleDiffRead(request, call) }
        routes.on(.gitWhy) { host, request, call in try await host.handleGitWhy(request, call) }
        routes.on(.gitStatus) { host, request, call in try await host.handleGitStatus(request, call) }
        routes.on(.gitBranches) { host, request, call in try await host.handleGitBranches(request, call) }
        routes.on(.gitCommit) { host, request, call in try await host.handleGitCommit(request, call) }
        routes.on(.gitPush) { host, request, call in try await host.handleGitPush(request, call) }
        routes.on(.gitPRCreate) { host, request, call in try await host.handleGitPRCreate(request, call) }
        routes.on(.workspaceIntegrate) { host, request, call in try await host.handleWorkspaceIntegrate(request, call) }
        routes.on(.workspaceWorktrees) { host, request, call in try await host.handleWorkspaceWorktrees(request, call) }
        routes.on(.workspaceCleanup) { host, request, call in try await host.handleWorkspaceCleanup(request, call) }
        routes.on(.fileFind) { host, request, call in try await host.handleFileFind(request, call) }
        routes.on(.fileList) { host, request, call in try await host.handleFileList(request, call) }
        routes.on(.fileRead) { host, request, call in try await host.handleFileRead(request, call) }
        routes.on(.fileWrite) { host, request, call in try await host.handleFileWrite(request, call) }
        routes.on(.skillWorkspaceList) { host, request, call in try await host.handleSkillWorkspaceList(request, call) }
    }

    func handleFileFind(_ request: VPFileFindRequest, _ call: CallContext) async throws -> VPFileFindResponse {
        return try await fileFind(request)
    }

    func handleFileList(_ request: VPFileListRequest, _ call: CallContext) async throws -> VPFileListResponse {
        return try await fileList(request)
    }

    func handleFileRead(_ request: VPFileReadRequest, _ call: CallContext) async throws -> VPFileReadResponse {
        return try await fileRead(request)
    }

    func handleFileWrite(_ request: VPFileWriteRequest, _ call: CallContext) async throws -> VPFileWriteResponse {
        return try await fileWrite(request)
    }

    func handleDiffRead(_ request: VPDiffReadRequest, _ call: CallContext) async throws -> VPDiffReadResponse {
        return try await readDiff(request)
    }

    func handleGitWhy(_ request: VPGitWhyRequest, _ call: CallContext) async throws -> VPGitWhyResponse {
        return try await gitWhy(request, origin: .local)
    }

    func handleGitStatus(_ request: VPGitStatusRequest, _ call: CallContext) async throws -> VPGitStatusResponse {
        return try await gitStatus(request)
    }

    func handleGitBranches(_ request: VPGitBranchesRequest, _ call: CallContext) async throws -> VPGitBranchesResponse {
        let projectID: ProjectID = try Self.id(request.projectID, "project_id")
        guard let project = try store.project(projectID) else {
            throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
        }
        let listing = await workspace().listBranches(in: project.rootPath)
        return VPGitBranchesResponse.with {
            $0.branches = listing.branches
            $0.currentBranch = listing.current ?? ""
            $0.defaultBranch = listing.defaultBranch ?? ""
        }
    }

    func handleGitCommit(_ request: VPGitCommitRequest, _ call: CallContext) async throws -> VPGitCommitResponse {
        return try await gitCommit(request)
    }

    func handleGitPush(_ request: VPGitPushRequest, _ call: CallContext) async throws -> VPGitPushResponse {
        return try await gitPush(request)
    }

    func handleGitPRCreate(_ request: VPGitPRCreateRequest, _ call: CallContext) async throws -> VPGitPRCreateResponse {
        return try await gitCreatePR(request)
    }

    func handleWorkspaceIntegrate(_ request: VPWorkspaceIntegrateRequest, _ call: CallContext) async throws -> VPWorkspaceIntegrateResponse {
        return try await integrate(request)
    }

    func handleWorkspaceWorktrees(_ request: VPWorkspaceWorktreesRequest, _ call: CallContext) async throws -> VPWorkspaceWorktreesResponse {
        return try await workspaceWorktrees(request, origin: .local)
    }

    func handleWorkspaceCleanup(_ request: VPWorkspaceCleanupRequest, _ call: CallContext) async throws -> VPWorkspaceCleanupResponse {
        return try await workspaceCleanup(request,
                                                   commandID: call.commandID, origin: .local)
    }

    func handleSkillWorkspaceList(_ request: VPWorkspaceSkillListRequest, _ call: CallContext) async throws -> VPWorkspaceSkillListResponse {
        return try workspaceSkillList(request)
    }
}
