import Darwin
import Foundation
import os
import VeilEngine
import VeilHostServices
import VeilProviders

// veild: the host daemon (§3.1). It has no user interface and prints no
// user-facing text; clients render everything from codes (§19.1).

// A stdio-only agent can always launch the embedded host by absolute path.
// Never enter daemon startup, claim a data directory or probe CLIs in this mode.
if CommandLine.arguments.dropFirst().elementsEqual(["--mcp-bridge"]) {
    signal(SIGPIPE, SIG_IGN)
    Task.detached {
        do { try await MCPStdioBridge.run(); exit(0) }
        catch { exit(1) }
    }
    dispatchMain()
}

if CommandLine.arguments.dropFirst().first == "--inbound-mcp" {
    signal(SIGPIPE, SIG_IGN)
    var bridgeArgs = ArraySlice(CommandLine.arguments.dropFirst(2))
    var bridgeDataDir: String?
    while let arg = bridgeArgs.popFirst() {
        if arg == "--data-dir", let value = bridgeArgs.popFirst(), !value.isEmpty {
            bridgeDataDir = value
        } else {
            exit(64)
        }
    }
    let resolvedDir = bridgeDataDir
    Task.detached {
        do { try await MCPStdioBridge.runInbound(dataDirectory: resolvedDir); exit(0) }
        catch { exit(1) }
    }
    dispatchMain()
}

let log = Logger(subsystem: "com.veildawn.veil.veild", category: "main")
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

var arguments = ArraySlice(CommandLine.arguments.dropFirst())
var dataDirectory: String?
var socketOverride: String?
var resolveLoginShell = true
var trace = false
var sessionParent: pid_t?
#if DEBUG
var development = false
#endif
var replayScript: ReplayScript?
var replayPace: Duration = .milliseconds(25)
var replayAgents = 1
var browserApp: String?
while let argument = arguments.popFirst() {
    switch argument {
    case "--data-dir":
        guard let value = arguments.popFirst(), !value.isEmpty else {
            FileHandle.standardError.write(Data("veild: --data-dir requires a path\n".utf8))
            exit(64)
        }
        dataDirectory = value
    case "--socket":
        guard let value = arguments.popFirst(), !value.isEmpty else {
            FileHandle.standardError.write(Data("veild: --socket requires a path\n".utf8))
            exit(64)
        }
        socketOverride = value
    case "--no-login-shell": resolveLoginShell = false
    case "--trace": trace = true
    case "--session": sessionParent = getppid()
    #if DEBUG
    case "--development": development = true
    #endif
    // Development: the browser kernel built by `make browser` instead of the installed component.
    case "--browser":
        guard let value = arguments.popFirst(), !value.isEmpty else {
            FileHandle.standardError.write(Data("veild: --browser requires a path\n".utf8))
            exit(64)
        }
        browserApp = value
    // Development: further replay agents ("replay2", "replay3", …), so a team can
    // be filled and shown without any subscription. Each plays the same script.
    case "--replay-agents":
        guard let value = arguments.popFirst(), let count = Int(value), (1...8).contains(count) else {
            FileHandle.standardError.write(Data("veild: --replay-agents needs a count from 1 to 8\n".utf8))
            exit(64)
        }
        replayAgents = count
    // Development: the replay agent plays this JSON script instead of its default turn.
    case "--replay-script":
        guard let path = arguments.popFirst(), let data = FileManager.default.contents(atPath: path),
              let script = try? JSONDecoder().decode(ReplayScript.self, from: data)
        else {
            FileHandle.standardError.write(Data("veild: --replay-script needs a readable ReplayScript JSON file\n".utf8))
            exit(64)
        }
        replayScript = script
    case "--replay-pace-ms":
        guard let value = arguments.popFirst(), let ms = Int(value), ms >= 0 else {
            FileHandle.standardError.write(Data("usage: veild [--data-dir PATH] [--socket PATH] [--no-login-shell] [--trace] [--replay-script PATH] [--replay-pace-ms N] [--replay-agents N] [--browser PATH]\n".utf8))
            exit(64)
        }
        replayPace = .milliseconds(ms)
    case "--version":
        print(appVersion)
        exit(0)
    default:
        FileHandle.standardError.write(Data("usage: veild [--data-dir PATH] [--socket PATH] [--no-login-shell] [--trace] [--replay-script PATH] [--replay-pace-ms N] [--replay-agents N] [--browser PATH]\n".utf8))
        exit(64)
    }
}

var configuration = VeilHost.Configuration.standard(appVersion: appVersion, drivers: DriverRegistry.builtInDrivers()
    + (0..<replayAgents).map { ReplayDriver(script: replayScript, pace: replayPace, kind: $0 == 0 ? "replay" : "replay\($0 + 1)") })
if let dataDirectory {
    // A separate data directory is a fully separate host: keep its worktrees
    // and scratch folders inside it, away from the real `~/.veil`.
    let root = (dataDirectory as NSString).expandingTildeInPath as NSString
    configuration = VeilHost.Configuration.standard(appVersion: appVersion, drivers: configuration.drivers, dataDirectory: root as String)
    configuration.worktreesRoot = root.appendingPathComponent("worktrees")
    configuration.scratchRoot = root.appendingPathComponent("scratch")
}
if let socketOverride { configuration.socketPath = (socketOverride as NSString).expandingTildeInPath }
configuration.resolveLoginShell = resolveLoginShell
configuration.traceProtocol = trace
if let browserApp {
    // Absolute: the kernel starts with its profile root as working directory.
    configuration.browserApp = URL(fileURLWithPath: (browserApp as NSString).expandingTildeInPath).standardizedFileURL.path
}

signal(SIGPIPE, SIG_IGN)
let signals = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
    signal(number, SIG_IGN)
    return DispatchSource.makeSignalSource(signal: number, queue: .main)
}

struct ShutdownState {
    var host: VeilHost?
    var startupTask: Task<Void, Never>?
    var earlyExitTimer: Task<Void, Never>?
    var stopRequested = false
    var shuttingDown = false
}

let shutdownBox = OSAllocatedUnfairLock(initialState: ShutdownState())

@Sendable func triggerShutdown() {
    let action = shutdownBox.withLock { state -> (host: VeilHost?, cancelStartup: Task<Void, Never>?)? in
        guard !state.shuttingDown else { return nil }
        state.stopRequested = true
        if let host = state.host {
            state.shuttingDown = true
            state.earlyExitTimer?.cancel()
            state.earlyExitTimer = nil
            return (host, nil)
        }
        return (nil, state.startupTask)
    }
    guard let action else { return }
    if let host = action.host {
        Task {
            log.notice("shutting down")
            await host.shutdown()
            exit(0)
        }
    } else {
        action.cancelStartup?.cancel()
        let timer = Task.detached {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            exit(0)
        }
        let shouldCancel = shutdownBox.withLock { state -> Bool in
            if state.host != nil { return true }
            state.earlyExitTimer?.cancel()
            state.earlyExitTimer = timer
            return false
        }
        if shouldCancel { timer.cancel() }
    }
}

for source in signals {
    // Install signal handlers before startup so an early SIGTERM/SIGINT shuts down cleanly.
    source.setEventHandler { @Sendable in triggerShutdown() }
    source.resume()
}

// The app normally sends SIGTERM on quit. Also retire an in-session host
// if its owning GUI crashes, without affecting launchd or standalone hosts.
var sessionWatcher: DispatchSourceProcess?
if let parent = sessionParent {
    guard parent > 1 else { exit(0) }
    let watcher = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    watcher.setEventHandler { @Sendable in triggerShutdown() }
    watcher.resume()
    sessionWatcher = watcher
    guard getppid() == parent else { exit(0) }
}

let startup = Task {
    do {
        var startedHost: VeilHost?
        while startedHost == nil {
            do {
                #if DEBUG
                if development {
                    let build = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
                        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/veil-host-build")
                    guard let elected = try await DevelopmentHost.start(configuration, buildFile: build, onRetired: { exit(0) }) else { exit(0) }
                    startedHost = elected
                } else {
                    startedHost = try await VeilHost.start(configuration)
                }
                #else
                startedHost = try await VeilHost.start(configuration)
                #endif
            } catch let formatError as DatabaseFormatError {
                guard let socketPath = configuration.socketPath else { throw formatError }
                log.warning("incompatible database format (found \(formatError.found), expected \(formatError.expected)); awaiting user confirmation")
                _ = try await IncompatibleDatabaseGate.serveUntilArchived(
                    error: formatError,
                    dataDirectory: configuration.dataDirectory,
                    socketPath: socketPath,
                    appVersion: configuration.appVersion
                )
            }
        }
        guard let host = startedHost else { exit(0) }
        let (stopNow, timerToCancel) = shutdownBox.withLock { state -> (Bool, Task<Void, Never>?) in
            state.host = host
            let timer = state.earlyExitTimer
            state.earlyExitTimer = nil
            if state.stopRequested && !state.shuttingDown {
                state.shuttingDown = true
                return (true, timer)
            }
            return (false, timer)
        }
        timerToCancel?.cancel()
        if stopNow {
            log.notice("shutting down")
            await host.shutdown()
            exit(0)
        }
        log.notice("veild \(appVersion, privacy: .public) serving host \(host.hostID, privacy: .public)")
    } catch {
        if shutdownBox.withLock({ $0.stopRequested }) { exit(0) }
        log.fault("startup failed: \(String(describing: error), privacy: .public)")
        FileHandle.standardError.write(Data("veild: startup failed: \(error)\n".utf8))
        exit(1)
    }
}
shutdownBox.withLock { $0.startupTask = startup }
dispatchMain()
