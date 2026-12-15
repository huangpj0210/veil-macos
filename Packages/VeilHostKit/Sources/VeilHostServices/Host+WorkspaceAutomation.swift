import CryptoKit
import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilWorkspace

extension HostContext {
    static func workspaceDigest(_ source: String) -> String {
        SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func setupKey(_ path: String) -> String {
        "worktree.trusted_setup." + workspaceDigest(PathTools.canonical(path) ?? path)
    }

    static func setupTrusted(_ root: String, _ digest: String, store: EngineStore) -> Bool {
        guard !digest.isEmpty, let stored = try? store.setting(setupKey(root), as: String.self) else { return false }
        return stored == digest
    }

    /// The same exact bytes that matched the user's digest go into a visible
    /// host-owned PTY. Never reopen the config between checking and execution.
    func runTrustedSetup(root: String, path: String, threadID: ThreadID) async throws {
        guard let script = ProjectConfig.load(projectRoot: root)?.worktree?.setupScript?
            .trimmingCharacters(in: .whitespacesAndNewlines), !script.isEmpty,
              script.utf8.count <= 65_536, !script.contains("\0"),
              Self.setupTrusted(root, Self.workspaceDigest(script), store: store) else { return }
        let action = VPProjectAction.with {
            $0.id = "setup"
            $0.name = "worktree.setupScript"
            $0.command = script
        }
        let info = try await terminals.open(threadID: threadID.rawValue, cwd: path, shell: nil, action: action,
                                            rows: 30, cols: 100, environment: environment.current,
                                            appVersion: appVersion, observer: observer)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(120))
        do {
            while clock.now < deadline {
                let sessions = await terminals.list(threadID: threadID.rawValue)
                guard let session = sessions.first(where: { $0.terminalID == info.terminalID }) else { break }
                if !session.running {
                    if session.exitCode == 0 { return }
                    throw DomainError(VPErrorCode.workspaceWorktreeFailed, ["step": "setup", "exit_code": String(session.exitCode)])
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch is CancellationError {
            try? await terminals.close(terminalID: info.terminalID)
            throw CancellationError()
        }
        try? await terminals.close(terminalID: info.terminalID)
        throw DomainError(VPErrorCode.workspaceWorktreeFailed, ["step": "setup"])
    }

    func automation(_ id: ProjectID) throws -> VPProjectAutomation { try Self.automation(id, store: store) }

    static func automation(_ id: ProjectID, store: EngineStore) throws -> VPProjectAutomation {
        guard let project = try store.project(id) else { throw DomainError(VPErrorCode.projectNotFound) }
        guard let file = ProjectConfig.load(projectRoot: project.rootPath) else { return VPProjectAutomation() }
        var result = VPProjectAutomation()
        if let script = file.worktree?.setupScript?.trimmingCharacters(in: .whitespacesAndNewlines),
           !script.isEmpty, script.utf8.count <= 65536, !script.contains("\0") {
            result.setupScript = script
            result.setupDigest = Self.workspaceDigest(script)
            result.setupTrusted = Self.setupTrusted(project.rootPath, result.setupDigest, store: store)
        }
        var actions = file.actions ?? []
        if let verify = file.verify, !actions.contains(where: { $0.id == "verify" }) {
            actions.append(.init(id: "verify", name: "verify", command: verify))
        }
        let counts = Dictionary(grouping: actions, by: \.id)
        for action in actions.prefix(64) {
            guard !action.id.isEmpty, !action.name.isEmpty, counts[action.id]?.count == 1,
                  !action.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !action.command.contains("\0"), action.command.utf8.count <= 65536 else { continue }
            result.actions.append(.with {
                $0.id = action.id
                $0.name = action.name
                $0.command = action.command
                $0.digest = Self.workspaceDigest(action.command)
            })
        }
        return result
    }
}

/// The VP calls of one feature, with exactly the host services they use.
struct WorkspaceAutomationRoutes {
    let activeRollbacks: OSAllocatedUnfairLock<(threads: Set<ThreadID>, workspaces: Set<String>)>
    let appVersion: String
    let environment: EnvironmentBox
    let observer: any ProcessObserver
    let processor: CommandProcessor
    let store: EngineStore
    let terminals: TerminalService

    init(_ host: HostContext) {
        activeRollbacks = host.activeRollbacks
        appVersion = host.appVersion
        environment = host.environment
        observer = host.observer
        processor = host.processor
        store = host.store
        terminals = host.terminals
    }

    /// Routes for localServices, projectAutomation, projectRun, projectSetupTrust.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.projectAutomation) { host, request, call in try await Self(host).handleProjectAutomation(request, call) }
        routes.on(.projectSetupTrust) { host, request, call in try await Self(host).handleProjectSetupTrust(request, call) }
        routes.on(.projectRun) { host, request, call in try await Self(host).handleProjectRun(request, call) }
        routes.on(.localServices) { host, request, call in try await Self(host).handleLocalServices(request, call) }
    }

    func handleProjectAutomation(_ input: VPProjectAutomationRequest, _ call: CallContext) async throws -> VPProjectAutomation {
        try HostContext.automation(HostContext.id(input.projectID, "project_id"), store: store)
    }

    func handleProjectSetupTrust(_ input: VPProjectSetupTrust, _ call: CallContext) async throws -> VPEmpty {
        let id: ProjectID = try HostContext.id(input.projectID, "project_id")
        guard let project = try store.project(id) else { throw DomainError(VPErrorCode.projectNotFound) }
        if input.trusted {
            let current = try HostContext.automation(id, store: store)
            guard !current.setupDigest.isEmpty, current.setupDigest == input.digest else {
                throw DomainError(VPErrorCode.workspaceFileConflict)
            }
        }
        try store.setSetting(HostContext.setupKey(project.rootPath), input.trusted ? input.digest : "")
        return VPEmpty()
    }

    func handleProjectRun(_ input: VPProjectRunRequest, _ call: CallContext) async throws -> VPTerminalOpenResponse {
        let id: ThreadID = try HostContext.id(input.threadID, "thread_id")
        guard let thread = try store.thread(id), let projectID = thread.projectID, let path = thread.workspace.path else {
            throw DomainError(VPErrorCode.threadWorkspaceNotReady)
        }
        let actualPath = PathTools.canonical(path) ?? path
        guard !activeRollbacks.withLock({ $0.workspaces.contains(actualPath) }) else { throw DomainError(VPErrorCode.threadBusy) }
        let current = try HostContext.automation(projectID, store: store)
        guard let action = current.actions.first(where: { $0.id == input.actionID && $0.digest == input.digest }) else {
            throw DomainError(VPErrorCode.workspaceFileConflict)
        }
        let info = try await terminals.open(threadID: id.rawValue, cwd: path, shell: nil, action: action,
                                            rows: 30, cols: 100, environment: environment.current,
                                            appVersion: appVersion, observer: observer)
        return VPTerminalOpenResponse.with { $0.terminal = info }
    }

    func handleLocalServices(_ input: VPLocalServiceListRequest, _ call: CallContext) async throws -> VPLocalServiceList {
        let id: ThreadID = try HostContext.id(input.threadID, "thread_id")
        guard let ledger = observer as? ProcessLedger, try store.thread(id) != nil else {
            throw DomainError(VPErrorCode.threadNotFound)
        }
        let sessions = await processor.read { state in
            state.sessions.values.filter { $0.threadID == id }.map { $0.id.rawValue }
        }
        let terminalIDs = await terminals.list(threadID: id.rawValue).filter(\.running).map(\.terminalID)
        // A shared process owned by a whole instance cannot be attributed
        // to a single thread and is deliberately left out.
        let owners = Set(sessions + terminalIDs + [id.rawValue])
        let ports = await LocalServices.listeners(roots: ledger.roots(ownedBy: owners))
        return VPLocalServiceList.with {
            $0.services = ports.map { port in .with { $0.port = UInt32(port.port); $0.ipv6 = port.ipv6 } }
        }
    }
}
