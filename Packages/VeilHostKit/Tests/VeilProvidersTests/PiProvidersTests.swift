import Foundation
import Testing
import VeilEngine
import VeilSystem
import VeilToolchain
@testable import VeilProviders

@Suite struct PiProvidersTests {
    @Test func definitionsAreConsistentWithManifestAndCapabilities() throws {
        let options = PiProviders.options
        let ids = options.map(\.id)
        #expect(!ids.isEmpty)
        #expect(Set(ids).count == ids.count)

        let entry = try #require(ProviderManifest.entry(for: "pi"))
        #expect(entry.loginCommand == nil)
        let variants = try #require(entry.loginVariants)

        let subscriptionIDs = Set(options.filter(\.accountLogin).map(\.id))
        #expect(subscriptionIDs == Set(variants.keys))
        for id in subscriptionIDs {
            #expect(variants[id] == "pi auth login \(id)")
        }

        let envRegex = /^[A-Z][A-Z0-9_]*$/
        for option in options {
            if let envVar = option.apiKeyEnvVar {
                #expect(envVar.wholeMatch(of: envRegex) != nil)
            }
        }

        let caps = PiDriver.capabilities
        #expect(caps.loginTargetKind == .modelProvider)
        #expect(caps.modelProviders == options)
        #expect(caps.accountLoginTargets == PiProviders.accountLoginTargets)

        let descriptor = PiDriver.descriptor
        #expect(!descriptor.supportsPassiveLoginCheck)
        #expect(descriptor.additiveLogin)
        #expect(descriptor.apiKeySupport == .modelProviders(
            environmentVariables: PiProviders.environmentVariables,
            logoutArguments: PiProviders.logoutArguments
        ))
    }

    @Test func localPiCLIMatchesProviderDefinitions() async throws {
        let inheritedPath = ProcessInfo.processInfo.environment["PATH"]
        guard let executable = ExecutableLocator.find("pi", path: inheritedPath, extraDirectories: PiDriver.defaultDirectories),
              let versionOut = try? await CommandRunner.run(executable, ["--version"], environment: PiDriver.offlineEnvironment(["PATH": inheritedPath ?? ""]), timeout: .seconds(15)),
              versionOut.succeeded,
              SemanticVersion(versionOut.stdout)?.description == "1.7.0" else {
            return
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("veil-pi-providers-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let agentDir = root.appendingPathComponent(".pi/agent")
        try fm.createDirectory(at: agentDir, withIntermediateDirectories: true)

        let baseEnv = PiDriver.offlineEnvironment([
            "PATH": inheritedPath ?? "/usr/bin:/bin",
            "HOME": root.path,
            "TMPDIR": root.path,
            "PI_CODING_AGENT_DIR": agentDir.path,
        ])

        // 1) `pi auth login zzz` prints every login provider supported by Pi 1.7.0.
        let authProbe = try await CommandRunner.run(executable, ["auth", "login", "zzz"], environment: baseEnv, timeout: .seconds(15))
        let combined = authProbe.stdout + "\n" + authProbe.stderr
        let providersLine = try #require(combined.split(separator: "\n").first { $0.contains("Providers:") })
        let listedAuthProviders = Set(
            providersLine
                .replacingOccurrences(of: "Providers:", with: "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
        for option in PiProviders.options {
            #expect(listedAuthProviders.contains(option.id), "Expected pi auth providers list to include \(option.id)")
        }

        // 2) Setting every configured API key env var makes every corresponding provider appear in `pi --list-models`.
        var allEnv = baseEnv
        for (_, envVar) in PiProviders.environmentVariables {
            allEnv[envVar] = "test-key"
        }
        let modelsOut = try await CommandRunner.run(executable, ["--list-models", "--no-approve", "--no-mcp"], environment: allEnv, timeout: .seconds(20))
        #expect(modelsOut.succeeded)
        let listedModelProviders = Set(
            modelsOut.stdout
                .split(separator: "\n")
                .dropFirst()
                .compactMap { line -> String? in
                    line.split(whereSeparator: \.isWhitespace).first.map(String.init)
                }
        )
        for providerID in PiProviders.environmentVariables.keys {
            #expect(listedModelProviders.contains(providerID), "Expected --list-models to include \(providerID) when env key is set")
        }

        // 3) `pi auth logout google` exits cleanly without needing a TTY.
        let logoutOut = try await CommandRunner.run(executable, ["auth", "logout", "google"], environment: baseEnv, timeout: .seconds(15))
        #expect(logoutOut.succeeded)
    }
}
