import ArgumentParser
import Foundation
import SwiftProtobuf
import VeilClientRuntime
import VeilProtocol
import VeilTransport

/// Localized text from the catalog. Every user-visible string goes through here.
func L(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }

/// Catalog lookup for keys built at runtime (error codes, statuses, check ids).
func L(dynamic key: String, fallback: String? = nil) -> String {
    let value = Bundle.module.localizedString(forKey: key, value: "\u{0}", table: nil)
    return value == "\u{0}" ? (fallback ?? key) : value
}

let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

struct GlobalOptions: ParsableArguments {
    @Option(name: .long, help: ArgumentHelp(L("cli.option.socket")))
    var socket: String?

    @Flag(name: .long, help: ArgumentHelp(L("cli.option.json")))
    var json = false
}

struct CLIFailure: Error, CustomStringConvertible {
    let description: String
}

extension VPRemoteError {
    /// "What happened" in the user's language, plus the raw details.
    var localized: String {
        let message = L(dynamic: "error.\(code)", fallback: L("error.unknown \(code)"))
        let details = error.args.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        var lines = [details.isEmpty ? message : "\(message) (\(details))"]
        for action in error.recovery {
            switch action.kind {
            case let .runSetup(setup): lines.append(L("recovery.run_setup \(setup.driver)"))
            case .retry: lines.append(L("recovery.retry"))
            case .doctorFix: lines.append(L("recovery.doctor"))
            default: break
            }
        }
        return lines.joined(separator: "\n  ")
    }
}

func connect(_ options: GlobalOptions) async throws -> VPClient {
    let path = options.socket ?? LocalEndpoint.resolvedSocketPath
    let transport: FramedConnection
    do {
        transport = try UnixSocketConnector.connect(path: path)
    } catch {
        throw CLIFailure(description: L("cli.host_not_running \(path)"))
    }
    let client = VPClient(transport: transport)
    let hello = try await client.handshake(kind: .cli, appVersion: appVersion)
    if hello.upgradeRequired { printError(L("cli.upgrade_required")) }
    return client
}

func printError(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

func emit(_ message: any Message, _ options: GlobalOptions, human: () -> Void) throws {
    if options.json {
        print(try message.jsonString())
    } else {
        human()
    }
}

/// Runs an async command body and turns VP errors into localized messages.
func run(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let error as VPRemoteError {
        throw CLIFailure(description: error.localized)
    } catch let error as VPClient.Failure {
        switch error {
        case let .handshakeRejected(rejection): throw CLIFailure(description: VPRemoteError(rejection).localized)
        default: throw CLIFailure(description: L("cli.connection_lost"))
        }
    } catch is TransportError, is FrameCodec.Failure {
        throw CLIFailure(description: L("cli.connection_lost"))
    }
}

enum Labels {
    static func status(_ status: VPThreadStatus) -> String {
        switch status {
        case .idle: L("thread.status.idle")
        case .queued: L("thread.status.queued")
        case .preparing: L("thread.status.preparing")
        case .starting: L("thread.status.starting")
        case .running: L("thread.status.running")
        case .waitingApproval: L("thread.status.waiting_approval")
        case .waitingAnswer: L("thread.status.waiting_answer")
        case .waitingGate: L("thread.status.waiting_gate")
        case .needsReview: L("thread.status.needs_review")
        case .failed: L("thread.status.failed")
        case .limited: L("thread.status.limited")
        case .cannotRun: L("thread.status.cannot_run")
        case .waitingHandback: L("thread.status.waiting_handback")
        case .interrupted: L("thread.status.interrupted")
        default: L("thread.status.unknown")
        }
    }

    static func provider(_ state: VPProviderSetupState) -> String {
        switch state {
        case .checking: L("provider.state.checking")
        case .notInstalled: L("provider.state.not_installed")
        case .installing: L("provider.state.installing")
        case .notLoggedIn: L("provider.state.not_logged_in")
        case .loggingIn: L("provider.state.logging_in")
        case .ready: L("provider.state.ready")
        case .updateAvailable: L("provider.state.update_available")
        case .versionTooLow: L("provider.state.version_too_low")
        case .cannotAutoUpdate: L("provider.state.cannot_auto_update")
        case .error: L("provider.state.error")
        case .unsupported: L("provider.state.unsupported")
        default: L("thread.status.unknown")
        }
    }

    static func driver(_ driver: String) -> String { L(dynamic: "driver.\(driver)", fallback: driver) }

    static func instance(_ provider: VPProviderInstance) -> String {
        provider.displayName.isEmpty ? driver(provider.driver) : provider.displayName
    }

    static func risk(_ risk: VPRisk) -> String {
        switch risk {
        case .low: L("risk.low")
        case .medium: L("risk.medium")
        case .high: L("risk.high")
        default: L("risk.high")
        }
    }

    static func check(_ status: VPCheckStatus) -> String {
        switch status {
        case .ok: L("check.status.ok")
        case .warning: L("check.status.warning")
        case .failed: L("check.status.failed")
        default: L("check.status.skipped")
        }
    }

    static func title(_ thread: VPThreadSummary) -> String { thread.title.isEmpty ? L("thread.untitled") : thread.title }
}
