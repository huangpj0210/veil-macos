import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilProviders
import VeilToolchain
import VeilTransport
@testable import VeilHostServices

/// Manifest agents without an adapter (ONB-02): listed with what passive
/// detection finds, never set up and never picked for a thread.
@Suite(.serialized) struct UnsupportedAgentTests {
    @Test func manifestAgentsWithoutAnAdapterAreListedButNeverRun() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-unsupported-\(UUID().uuidString.prefix(8))").path
        let socket = "/tmp/veil-unsupported-\(UUID().uuidString.prefix(8)).sock"
        let bin = "\(directory)/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\necho 'later 3.2.1'\n".write(toFile: "\(bin)/later", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(bin)/later")
        func entry(_ driver: String, directories: [String]) -> ManifestEntry {
            ManifestEntry(driver: driver, executable: driver, defaultDirectories: directories, minimumVersion: "1.0.0", recommendedVersion: nil,
                          knownBadVersions: [], installCommand: "echo install", installDomains: ["example.com"], updateCommand: "\(driver) update",
                          loginCommand: "\(driver) login", documentID: "agents.\(driver)")
        }
        var configuration = VeilHost.Configuration(dataDirectory: "\(directory)/data", socketPath: socket, worktreesRoot: "\(directory)/w",
                                                   scratchRoot: "\(directory)/s", drivers: [ReplayDriver()], resolveLoginShell: false,
                                                   appVersion: "test", probeOnStart: false)
        configuration.manifest = [entry("later", directories: [bin]), entry("absent", directories: [])]
        configuration.listsUnsupportedAgents = true
        let host = try await VeilHost.start(configuration)
        defer { Task { await host.shutdown() } }
        try await host.probeProviders()
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socket))
        _ = try await client.handshake(kind: .cli, appVersion: "test")

        let list: VPProviderListResponse = try await client.call(.providerList)
        let later = try #require(list.providers.first { $0.driver == "later" })
        #expect(later.state == .unsupported)
        #expect(later.version == "3.2.1")
        #expect(later.executablePath == "\(bin)/later")
        // Outside the home folder, so Veil cannot prove who owns it.
        #expect(later.installSource == .unknown)
        #expect(later.capabilities.permissionModes.isEmpty)
        let absent = try #require(list.providers.first { $0.driver == "absent" })
        #expect(absent.state == .unsupported)
        #expect(absent.executablePath.isEmpty && absent.version.isEmpty)
        #expect(list.providers.contains { $0.driver == "replay" && $0.state == .ready })

        // Nothing to set up.
        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with { $0.instanceID = absent.id })
        #expect(!plan.hasPlan)
        do {
            let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with { $0.instanceID = absent.id; $0.action = .install })
            Issue.record("setup started for an unsupported agent")
        } catch let error as VPRemoteError {
            #expect(error.code == VPErrorCode.setupNothingToDo)
        }

        // No thread can pick it.
        do {
            let _: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
                $0.workspaceMode = .scratch
                $0.workMode = .direct
                $0.runtimeMode = .supervised
                $0.selection = .with { $0.instanceID = later.id }
                $0.initialMessage = .with { $0.text = "Hello"; $0.clientMessageID = "local-1" }
            })
            Issue.record("a thread picked an unsupported agent")
        } catch let error as VPRemoteError {
            #expect(error.code == VPErrorCode.providerUnsupported)
            #expect(error.error.args["driver"] == "later")
        }

        let report: VPDoctorRunResponse = try await client.call(.doctorRun)
        #expect(report.checks.first { $0.id == "provider.later" }?.status == .skipped)
        client.close()
    }

    @Test func anAdapterReplacesItsPlaceholder() {
        let kinds = ManifestOnlyDriver.placeholders(for: ProviderManifest.builtIn, besides: [CodexDriver(), ZCodeDriver(), ReplayDriver()]).map(\.kind)
        #expect(kinds == ["claude", "antigravity", "kiro", "grok", "kimi", "pi", "opencode", "devin"])
    }

    @Test func onlyTheRealHostListsThem() {
        #expect(VeilHost.Configuration.standard(appVersion: "test", drivers: []).listsUnsupportedAgents)
        #expect(!VeilHost.Configuration(dataDirectory: "/tmp/x", socketPath: nil, worktreesRoot: "/tmp/w", scratchRoot: "/tmp/s", drivers: [],
                                        appVersion: "test").listsUnsupportedAgents)
    }
}
