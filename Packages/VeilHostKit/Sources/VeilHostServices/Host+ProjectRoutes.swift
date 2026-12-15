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
    /// Routes for projects.
    static func registerProjects(_ routes: inout HostRouter.Builder) {
        routes.on(.projectAdd) { host, request, call in try await host.handleProjectAdd(request, call) }
        routes.on(.projectList) { host, request, call in try await host.handleProjectList(request, call) }
        routes.on(.projectUpdate) { host, request, call in try await host.handleProjectUpdate(request, call) }
        routes.on(.projectDelete) { host, request, call in try await host.handleProjectDelete(request, call) }
    }

    func handleProjectAdd(_ request: VPProjectAddRequest, _ call: CallContext) async throws -> VPProjectAddResponse {
        let candidate = (request.path as NSString).expandingTildeInPath
        if let failure = await WorkspaceAccess.check(candidate).failure(path: candidate) { throw failure }
        guard let path = PathTools.canonical(request.path) else {
            throw DomainError(VPErrorCode.projectPathNotFound, ["path": request.path])
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DomainError(VPErrorCode.projectNotDirectory, ["path": path])
        }
        let info = await workspace().inspect(path)
        let name = request.name.isEmpty ? (path as NSString).lastPathComponent : request.name
        let git = GitInfo(isRepository: info.isRepository, defaultBranch: info.defaultBranch, currentBranch: info.currentBranch, remoteURL: info.remoteURL)
        let guardrails = GuardrailLoader.load(fileAt: GuardrailLoader.projectPath(projectRoot: path)).policy
        let defaults = VPMap.projectDefaults(ProjectConfig.load(projectRoot: path)?.defaults)
        let receipt = try await submit(.addProject(rootPath: path, name: name, git: git, guardrails: guardrails, defaults: defaults), commandID: call.commandID, origin: .local)
        guard case let .project(id, existed) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPProjectAddResponse.with { $0.projectID = id.rawValue; $0.alreadyExisted = existed }
    }

    func handleProjectList(_ _: VPEmpty, _ call: CallContext) async throws -> VPProjectListResponse {
        return VPProjectListResponse.with { $0.projects = (try? store.projects())?.map(VPMap.project) ?? [] }
    }

    func handleProjectUpdate(_ request: VPProjectUpdateRequest, _ call: CallContext) async throws -> VPProjectUpdateResponse {
        let id: ProjectID = try Self.id(request.projectID, "project_id")
        let name: String? = request.hasName ? request.name : nil
        _ = try await submit(.updateProject(id: id, name: name), commandID: call.commandID, origin: .local)
        guard let updated = await processor.read({ $0.projects[id] }) else {
            throw DomainError(VPErrorCode.projectNotFound, ["project": id.rawValue])
        }
        return VPProjectUpdateResponse.with { $0.project = VPMap.project(updated) }
    }

    func handleProjectDelete(_ request: VPProjectDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        let id: ProjectID = try Self.id(request.projectID, "project_id")
        let projectThreadIDs = await processor.read { $0.threads.values.filter { $0.projectID == id }.map(\.id) }
        let rollingBack = activeRollbacks.withLock { state in
            projectThreadIDs.contains { state.threads.contains($0) }
        }
        guard !rollingBack else { throw DomainError(VPErrorCode.projectInUse, ["project": id.rawValue]) }
        _ = try await submit(.deleteProject(id: id), commandID: call.commandID, origin: .local)
        browser?.accessStore.revokeScope(SurfaceAccessStore.scope(projectID: id, workspacePath: nil))
        try? await library.removeProject(id)
        let records = Array(await instanceMap().values)
        _ = try? await processor.submit(.environmentRevisions(await library.revisions(records)))
        return VPEmpty()
    }
}
