import Darwin
import Foundation
import os
import ServiceManagement
import VeilTransport

/// Registers `veild` as a login item (HOST-01, §3.1). Only ever registers on an
/// explicit user action; the user can turn it off in System Settings. In Debug
/// builds without an active login item, tracks the in-session development host
/// so quitting Veil.app never leaves orphaned processes in the app's coalition.
enum HostLauncher {
    static let plistName = "com.veildawn.veil.veild.plist"
    private static let log = Logger(subsystem: "com.veildawn.veil", category: "launch")

    static var isBundled: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)").path)
    }

    static var status: SMAppService.Status { SMAppService.agent(plistName: plistName).status }

    private static var isStandardEnvironment: Bool {
        let process = ProcessInfo.processInfo
        return process.environment["VEIL_SOCKET"] == nil
            && process.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1"
            && !process.arguments.contains("-VeilSnapshot")
            && LocalEndpoint.resolvedSocketPath == LocalEndpoint.socketPath()
    }

    private static var isInstalledInApplications: Bool {
        let parent = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent().path
        let userApplications = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Applications"))
            .resolvingSymlinksInPath().standardizedFileURL.path
        return parent == "/Applications" || parent == userApplications
    }

    private static func isHostReachable(at socket: String) -> Bool {
        guard let connection = try? UnixSocketConnector.connect(path: socket) else { return false }
        connection.close()
        return true
    }

    static func prepareOnLaunch() {
        guard isStandardEnvironment else { return }
        let socket = LocalEndpoint.socketPath()
        let agent = SMAppService.agent(plistName: plistName)
        if agent.status == .enabled {
            if isHostReachable(at: socket) { return }
            Task.detached {
                // Allow a concurrently booting launchd login item to bind its socket first.
                for _ in 0..<6 {
                    try? await Task.sleep(for: .milliseconds(250))
                    if isHostReachable(at: socket) { return }
                }
                guard SMAppService.agent(plistName: plistName).status == .enabled,
                      !isHostReachable(at: socket) else { return }
                if isInstalledInApplications {
                    // Updating an installed bundle changes its cdhash and leaves an
                    // already-enabled login item failing in launchd (EX_CONFIG 78).
                    do {
                        let service = SMAppService.agent(plistName: plistName)
                        try await service.unregister()
                        try service.register()
                        for _ in 0..<8 {
                            try? await Task.sleep(for: .milliseconds(250))
                            if isHostReachable(at: socket) { return }
                        }
                    } catch {
                        log.error("enabled login item repair failed: \(error)")
                    }
                }
                #if DEBUG
                if !isHostReachable(at: socket) {
                    launchDevelopmentHostIfNeeded()
                }
                #endif
            }
            return
        }
        #if DEBUG
        Task.detached {
            launchDevelopmentHostIfNeeded()
        }
        #endif
    }

    /// Marks the app as terminating and returns true if an owned in-coalition
    /// development host must be shut down asynchronously before exit.
    static func beginAppTermination() -> Bool {
        #if DEBUG
        return developmentState.withLock { state in
            state.stopping = true
            if !state.launching, let process = state.process, !process.isRunning {
                state.process = nil
            }
            return state.launching || state.process != nil
        }
        #else
        return false
        #endif
    }

    #if DEBUG
    private struct DevelopmentState {
        var launching = false
        var stopping = false
        var process: Process?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private static let developmentState = OSAllocatedUnfairLock(initialState: DevelopmentState())

    private static func launchDevelopmentHostIfNeeded() {
        guard isStandardEnvironment,
              Bundle.main.url(forResource: "veil-host-build", withExtension: nil) != nil,
              let executable = Bundle.main.url(forAuxiliaryExecutable: "veild") else {
            return
        }
        let host = Process()
        host.executableURL = executable
        host.arguments = ["--development"]
        host.standardInput = FileHandle.nullDevice
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        host.terminationHandler = { finished in
            let continuations = developmentState.withLock { state -> [CheckedContinuation<Void, Never>] in
                guard state.process === finished else { return [] }
                state.process = nil
                let waiters = state.waiters
                state.waiters.removeAll()
                return waiters
            }
            for continuation in continuations {
                continuation.resume()
            }
        }

        let canLaunch = developmentState.withLock { state -> Bool in
            guard !state.stopping, !state.launching else { return false }
            if let existing = state.process, existing.isRunning { return false }
            state.launching = true
            state.process = host
            return true
        }
        guard canLaunch else { return }

        do {
            try host.run()
            let (terminateNow, waiters) = developmentState.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                state.launching = false
                if state.process == nil {
                    let pending = state.waiters
                    state.waiters.removeAll()
                    return (false, pending)
                }
                return (state.stopping, [])
            }
            for waiter in waiters {
                waiter.resume()
            }
            if terminateNow, host.isRunning {
                host.terminate()
            }
        } catch {
            let waiters = developmentState.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.launching = false
                if state.process === host { state.process = nil }
                let pending = state.waiters
                state.waiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume()
            }
            log.error("development host launch failed: \(error)")
        }
    }

    static func stopDevelopmentHost(forQuit: Bool) async {
        while developmentState.withLock({ state -> Bool in
            if forQuit { state.stopping = true }
            return state.launching
        }) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let target = developmentState.withLock { state -> Process? in
            if forQuit { state.stopping = true }
            guard let process = state.process else { return nil }
            if !process.isRunning {
                state.process = nil
                return nil
            }
            return process
        }
        guard let target else { return }

        if target.isRunning {
            target.terminate()
        }

        let pid = target.processIdentifier
        let escalation = Task.detached {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            let stillTracked = developmentState.withLock { $0.process === target && target.isRunning }
            if stillTracked, pid > 1 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        defer { escalation.cancel() }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = developmentState.withLock { state -> Bool in
                guard state.process === target, target.isRunning else {
                    if state.process === target { state.process = nil }
                    return true
                }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }
    #endif

    static func register() async throws {
        let agent = SMAppService.agent(plistName: plistName)
        if agent.status == .requiresApproval { return }
        let socket = LocalEndpoint.socketPath()
        let onDefaultSocket = LocalEndpoint.resolvedSocketPath == socket
        #if DEBUG
        if onDefaultSocket {
            await stopDevelopmentHost(forQuit: false)
        }
        #endif
        if agent.status == .enabled {
            // HOST-01. A replaced executable can leave an enabled login item
            // pinned to its previous signature. Only repair it on a user click
            // and only when the default host has no socket. A development
            // connection must never restart the user's regular service.
            guard onDefaultSocket else { return }
            if isHostReachable(at: socket) { return }
            try await agent.unregister()
        }
        try agent.register()
    }

    static func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}
