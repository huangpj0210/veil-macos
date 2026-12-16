import Foundation
import VeilClientRuntime
import VeilProtocol
import VeilTransport

@main
struct HostLaunchCheck {
    @MainActor static func main() async throws {
        let home = CommandLine.arguments[1]
        let socket = LocalEndpoint.socketPath()
        precondition(socket.hasPrefix(home + "/") && LocalEndpoint.resolvedSocketPath == socket)
        precondition(HostLauncher.status != .enabled)
        precondition(HostLauncher.isHostAbsent(at: socket))
        HostLauncher.prepareOnLaunch()

        func handshake() async throws -> VPHostInfo {
            let connection = try await HostLauncher.connectForSession(at: socket)
            let client = VPClient(transport: connection)
            defer { client.close() }
            _ = try await client.handshake(kind: .macApp, appVersion: CommandLine.arguments[2])
            return try await client.call(.hostInfo)
        }

        let first = try await handshake()
        precondition(first.appVersion == CommandLine.arguments[2])
        let second = try await handshake()
        precondition(first.startedAtMs == second.startedAtMs)
        await HostLauncher.stopSessionHost(forQuit: false)
        precondition(HostLauncher.isHostAbsent(at: socket))
        let replacement = try await handshake()
        precondition(replacement.startedAtMs != first.startedAtMs)
        precondition(HostLauncher.beginAppTermination())
        await HostLauncher.stopSessionHost(forQuit: true)
        precondition(HostLauncher.isHostAbsent(at: socket))
        precondition(HostLauncher.status != .enabled)
        print("Session host \(first.appVersion): connected, reused, restarted and stopped")
    }
}
