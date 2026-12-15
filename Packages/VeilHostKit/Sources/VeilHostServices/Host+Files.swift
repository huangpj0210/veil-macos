import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

extension HostContext {
    // MARK: Workspace Files (THR-04, WS-11)

    func fileFind(_ request: VPFileFindRequest) async throws -> VPFileFindResponse {
        let (_, path) = try readyWorkspacePath(for: request.threadID)
        let limit = Int(request.limit == 0 ? 20 : min(request.limit, 500))
        let paths = await workspace().findFiles(workspace: path, query: request.query, limit: limit)
        return VPFileFindResponse.with {
            $0.paths = paths
            $0.workspace = path
        }
    }

    func fileList(_ request: VPFileListRequest) async throws -> VPFileListResponse {
        let (_, path) = try readyWorkspacePath(for: request.threadID)
        let entries: [WorkspaceFileEntry]
        do {
            entries = try workspace().listDirectory(workspace: path, directory: request.directory)
        } catch let error as WorkspaceFileError {
            throw mapFileError(error, path: request.directory)
        }
        return VPFileListResponse.with {
            $0.directory = request.directory
            $0.workspace = path
            $0.entries = entries.map { entry in
                VPFileEntry.with {
                    $0.name = entry.name
                    $0.path = entry.path
                    $0.isDirectory = entry.isDirectory
                    $0.sizeBytes = entry.sizeBytes
                }
            }
        }
    }

    func fileRead(_ request: VPFileReadRequest) async throws -> VPFileReadResponse {
        let (_, path) = try readyWorkspacePath(for: request.threadID)
        let maxBytes: Int? = request.maxBytes == 0 ? nil : Int(request.maxBytes)
        let result: WorkspaceFileReadResult
        do {
            result = try workspace().readFile(workspace: path, path: request.path, maxBytes: maxBytes)
        } catch let error as WorkspaceFileError {
            throw mapFileError(error, path: request.path)
        }
        return VPFileReadResponse.with {
            $0.path = result.path
            $0.content = result.content
            $0.sha256 = result.sha256
            $0.sizeBytes = result.sizeBytes
            if let modifiedAt = result.modifiedAt {
                $0.modifiedAtMs = VPMap.millis(modifiedAt)
            }
            $0.isBinary = result.isBinary
            $0.tooLarge = result.tooLarge
            $0.readOnly = result.readOnly
            $0.mediaType = result.mediaType
            $0.data = result.data
        }
    }

    func fileWrite(_ request: VPFileWriteRequest) async throws -> VPFileWriteResponse {
        let (threadID, path) = try readyWorkspacePath(for: request.threadID)
        let canonical = PathTools.canonical(path) ?? (path as NSString).standardizingPath
        let rollbackActive = activeRollbacks.withLock { state in
            state.threads.contains(threadID) || state.workspaces.contains(canonical)
        }
        guard !rollbackActive else {
            throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
        }

        let result: WorkspaceFileWriteResult
        do {
            result = try workspace().writeFile(
                workspace: path,
                path: request.path,
                content: request.content,
                expectedSHA256: request.expectedSha256.isEmpty ? nil : request.expectedSha256
            )
        } catch let error as WorkspaceFileError {
            throw mapFileError(error, path: request.path)
        }
        return VPFileWriteResponse.with {
            $0.path = result.path
            $0.sha256 = result.sha256
            $0.sizeBytes = result.sizeBytes
            if let modifiedAt = result.modifiedAt {
                $0.modifiedAtMs = VPMap.millis(modifiedAt)
            }
        }
    }

    func workspaceSkillList(_ request: VPWorkspaceSkillListRequest) throws -> VPWorkspaceSkillListResponse {
        let directory: String?
        if !request.threadID.isEmpty {
            let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
            guard let thread = try store.thread(threadID) else {
                throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue])
            }
            if case let .ready(path, _, _) = thread.workspace {
                directory = path
            } else if let projectID = thread.projectID, let project = try store.project(projectID) {
                directory = project.rootPath
            } else {
                directory = nil
            }
        } else if !request.projectID.isEmpty {
            let projectID: ProjectID = try Self.id(request.projectID, "project_id")
            guard let project = try store.project(projectID) else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
            }
            directory = project.rootPath
        } else {
            directory = nil
        }
        guard let directory else { return VPWorkspaceSkillListResponse() }
        return VPWorkspaceSkillListResponse.with {
            $0.skills = WorkspaceSkills.discover(in: directory)
        }
    }

    private func readyWorkspacePath(for rawThreadID: String) throws -> (ThreadID, String) {
        let threadID: ThreadID = try Self.id(rawThreadID, "thread_id")
        guard let thread = try store.thread(threadID) else {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue])
        }
        guard case let .ready(path, _, _) = thread.workspace else {
            throw DomainError(VPErrorCode.threadWorkspaceNotReady, ["thread": threadID.rawValue])
        }
        return (threadID, path)
    }

    private func mapFileError(_ error: WorkspaceFileError, path: String) -> DomainError {
        switch error {
        case .invalidPath:
            DomainError(VPErrorCode.invalidArgument, ["field": "path"])
        case .outsideWorkspace:
            DomainError(VPErrorCode.workspaceFileOutsideRoot, ["path": path])
        case .notFound:
            DomainError(VPErrorCode.workspaceFileNotFound, ["path": path])
        case .isDirectory:
            DomainError(VPErrorCode.workspaceFileIsDirectory, ["path": path])
        case .notRegularFile:
            DomainError(VPErrorCode.workspaceFileNotRegular, ["path": path])
        case let .tooLarge(size, limit):
            DomainError(VPErrorCode.workspaceFileTooLarge, [
                "path": path,
                "size": String(size),
                "limit": String(limit),
            ])
        case let .conflict(actualSHA256):
            DomainError(VPErrorCode.workspaceFileConflict, [
                "path": path,
                "actual_sha256": actualSHA256,
            ])
        case let .ioFailure(detail):
            DomainError(VPErrorCode.hostInternal, ["detail": detail])
        }
    }
}
