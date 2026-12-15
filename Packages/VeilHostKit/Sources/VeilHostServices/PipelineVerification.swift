import Foundation
import VeilEngine
import VeilProtocol

extension HostContext {
    /// Execute only the exact project action previewed for this run. A changed
    /// command, a stopped pipeline or a lost PTY cannot produce a passing check.
    func verifyPipeline(_ id: ThreadID, attempt: ItemID) async -> Command {
        let failure = Command.pipelineVerified(id, attempt, nil)
        guard let root = await processor.read({ $0.threads[id] }), let project = root.projectID,
              let run = root.pipeline, run.status == .running, run.commandAttempt == attempt,
              let digest = run.verifyDigest, root.workspaceMode == .worktree, let path = root.workspace.path,
              let config = try? automation(project),
              let action = config.actions.first(where: { $0.id == "verify" && $0.digest == digest }),
              !Task.isCancelled else { return failure }
        let info: VPTerminalSessionInfo
        do {
            info = try await terminals.open(threadID: id.rawValue, cwd: path, shell: nil, action: action,
                                            rows: 30, cols: 100, environment: environment.current,
                                            appVersion: appVersion, observer: observer)
        } catch { return failure }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(run.maxSeconds))
        do {
            try await processor.submit(.pipelineTerminal(id, attempt, info.terminalID))
            while clock.now < deadline, !Task.isCancelled {
                guard await processor.read({ $0.threads[id]?.pipeline?.commandAttempt == attempt }) else { break }
                let list = await terminals.list(threadID: id.rawValue)
                guard let current = list.first(where: { $0.terminalID == info.terminalID }) else { break }
                if !current.running { return .pipelineVerified(id, attempt, current.exitCode) }
                try await Task.sleep(for: .milliseconds(150))
            }
        } catch { /* cancellation or a lost host connection */ }
        try? await terminals.close(terminalID: info.terminalID)
        return failure
    }
}
