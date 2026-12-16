import Darwin
import Foundation
import os
import ServiceManagement
import VeilTransport

/// Registers `veild` as a login item (HOST-01, §3.1). Only a user action can
/// opt in. An installed app can refresh an already enabled login item. Without an
/// active login item, track the host started for this app session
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

    /// A permission or resource error in the client is insufficient evidence
    /// to unregister a live service, which would interrupt all of its work.
    static func isHostAbsent(at socket: String) -> Bool {
        do {
            let connection = try UnixSocketConnector.connect(path: socket)
            connection.close()
            return false
        } catch TransportError.system("connect", let code) {
            return code == ENOENT || code == ECONNREFUSED
        } catch {
            return false
        }
    }

    @MainActor private static var preparation: Task<Void, Never>?

    private static let pendingUpdate = "VeilPendingHostUpdate"

    static func notePendingUpdate(version: String) {
        guard isStandardEnvironment, isInstalledInApplications, status == .enabled else { return }
        UserDefaults.standard.set(version, forKey: pendingUpdate)
    }

    @MainActor static func prepareOnLaunch() {
        guard isStandardEnvironment, preparation == nil else { return }
        let socket = LocalEndpoint.socketPath()
        let enabled = status == .enabled
        preparation = Task.detached {
            guard enabled else {
                #if DEBUG
                if !Task.isCancelled, status != .enabled { launchSessionHostIfNeeded() }
                #endif
                return
            }
            // Never race launchd for this socket with a temporary child. Its
            // connection would mask a failed login item until the app quits.
            guard isInstalledInApplications else { return }
            do {
                // Only refresh an opted-in agent after Sparkle actually replaced the app.
                if let version = UserDefaults.standard.string(forKey: pendingUpdate),
                   version == Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                   status == .enabled {
                    let agent = SMAppService.agent(plistName: plistName)
                    try await agent.unregister()
                    try agent.register()
                    UserDefaults.standard.removeObject(forKey: pendingUpdate)
                }
                try await recoverLoginItem(
                    enabled: { status == .enabled },
                    absent: { isHostAbsent(at: socket) },
                    refresh: {
                        try await SMAppService.agent(plistName: plistName).unregister()
                        try SMAppService.agent(plistName: plistName).register()
                    }
                )
            } catch is CancellationError {
                return
            } catch {
                log.error("enabled login item repair failed: \(error)")
            }
        }
    }

    /// Replacing a signed app can leave launchd unable to spawn its agent.
    /// Registration may succeed while the new job still fails to start.
    /// Allow a normal startup first, then at most one delayed retry.
    static func recoverLoginItem(
        enabled: () -> Bool, absent: () -> Bool, refresh: () async throws -> Void,
        wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) }
    ) async throws {
        for ticks in [6, 40] {
            for _ in 0..<ticks {
                guard absent() else { return }
                try await wait()
            }
            try Task.checkCancellation()
            guard enabled(), absent() else { return }
            try await refresh()
        }
    }

    /// Marks the app as terminating and returns true if an owned in-coalition
    /// session host must be shut down asynchronously before exit.
    static func beginAppTermination() -> Bool {
        return sessionState.withLock { state in
            state.stopping = true
            if !state.launching, let process = state.process, !process.isRunning {
                state.process = nil
            }
            return state.launching || state.process != nil
        }
    }

    private struct SessionState {
        var launching = false
        var stopping = false
        var process: Process?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private static let sessionState = OSAllocatedUnfairLock(initialState: SessionState())

    private static func launchSessionHostIfNeeded() {
        guard isStandardEnvironment,
              Bundle.main.url(forResource: "veil-host-build", withExtension: nil) != nil,
              let executable = Bundle.main.url(forAuxiliaryExecutable: "veild") else {
            return
        }
        let host = Process()
        host.executableURL = executable
        #if DEBUG
        host.arguments = ["--development"]
        #else
        host.arguments = ["--session"]
        #endif
        host.standardInput = FileHandle.nullDevice
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        host.terminationHandler = { finished in
            let continuations = sessionState.withLock { state -> [CheckedContinuation<Void, Never>] in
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

        let canLaunch = sessionState.withLock { state -> Bool in
            guard !state.stopping, !state.launching else { return false }
            if let existing = state.process, existing.isRunning { return false }
            state.launching = true
            state.process = host
            return true
        }
        guard canLaunch else { return }

        do {
            try host.run()
            let (terminateNow, waiters) = sessionState.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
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
            let waiters = sessionState.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.launching = false
                if state.process === host { state.process = nil }
                let pending = state.waiters
                state.waiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume()
            }
            log.error("session host launch failed: \(error)")
        }
    }

    static func stopSessionHost(forQuit: Bool) async {
        while sessionState.withLock({ state -> Bool in
            if forQuit { state.stopping = true }
            return state.launching
        }) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let target = sessionState.withLock { state -> Process? in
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
            let stillTracked = sessionState.withLock { $0.process === target && target.isRunning }
            if stillTracked, pid > 1 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        defer { escalation.cancel() }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = sessionState.withLock { state -> Bool in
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

    @MainActor private static var registering = false

    /// Only recover a missing listener. A protocol, database or permission
    /// error must never trigger a second host or override a custom endpoint.
    @MainActor static func connectForSession(at socket: String) async throws -> FramedConnection {
        do {
            return try UnixSocketConnector.connect(path: socket)
        } catch TransportError.system("connect", let code) where code == ENOENT || code == ECONNREFUSED {
            guard isStandardEnvironment, socket == LocalEndpoint.socketPath(),
                  !registering, status != .enabled else {
                throw TransportError.system("connect", code)
            }
            #if !DEBUG
            launchSessionHostIfNeeded()
            #endif
            // Stay on the connecting screen while veild creates its socket.
            // A failed launch returns to HostStore's existing bounded backoff.
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(100))
                do {
                    return try UnixSocketConnector.connect(path: socket)
                } catch TransportError.system("connect", let retry) where retry == ENOENT || retry == ECONNREFUSED {
                    continue
                }
            }
            throw TransportError.system("connect", code)
        }
    }

    @MainActor static func register() async throws {
        guard !registering else { return }
        registering = true
        defer { registering = false }
        // A manual request supersedes a pending retry. Let any in-flight
        // unregister/register finish before reading the service status.
        preparation?.cancel()
        await preparation?.value
        let agent = SMAppService.agent(plistName: plistName)
        if agent.status == .requiresApproval { return }
        let socket = LocalEndpoint.socketPath()
        let onDefaultSocket = LocalEndpoint.resolvedSocketPath == socket
        if onDefaultSocket {
            await stopSessionHost(forQuit: false)
        }
        if agent.status == .enabled {
            // A development connection must never restart the regular service.
            guard onDefaultSocket, isHostAbsent(at: socket) else { return }
            try await agent.unregister()
        }
        try agent.register()
    }

    static func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}
