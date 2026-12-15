import VeilEngine
import VeilProtocol
import VeilWorkspace

extension WorkspaceAccess {
    /// Carries only a stable error code and path. The client supplies the copy.
    func failure(path: String) -> DomainError? {
        switch self {
        case .allowed: return nil
        case .denied:
            return DomainError(VPErrorCode.workspaceFolderDenied, ["path": path], recovery: [.retry, .openSettings(section: "files_and_folders")])
        case .timedOut:
            return DomainError(VPErrorCode.workspaceFolderTimeout, ["path": path], recovery: [.retry, .openSettings(section: "files_and_folders")])
        case .missing:
            return DomainError(VPErrorCode.projectPathNotFound, ["path": path])
        case .unavailable:
            return DomainError(VPErrorCode.workspaceFolderUnavailable, ["path": path], recovery: [.retry])
        }
    }
}
