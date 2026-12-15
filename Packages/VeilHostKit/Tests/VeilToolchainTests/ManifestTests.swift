import Foundation
import Testing
import VeilSystem
@testable import VeilToolchain

@Suite struct ManifestTests {
    @Test func everyLaunchAgentHasAnOfficialEntry() {
        let drivers = Set(ProviderManifest.builtIn.map(\.driver))
        #expect(drivers == ["claude", "codex", "antigravity", "kiro", "grok", "zcode", "kimi", "pi", "opencode", "devin"])
        for entry in ProviderManifest.builtIn {
            #expect(SemanticVersion(entry.minimumVersion) != nil, "\(entry.driver)")
            #expect(!entry.installCommand.contains("sudo"), "\(entry.driver)")
            if entry.installCommand.hasPrefix("brew install --cask ") {
                // Homebrew casks are the vendor's own distribution channel when one
                // exists (ZCode ships no curl installer); the domains are the cask's
                // download host plus Homebrew's infrastructure.
                #expect(!entry.installDomains.isEmpty, "\(entry.driver)")
            } else {
                #expect(entry.installCommand.hasPrefix("curl -fsSL https://"), "\(entry.driver)")
                let host = URL(string: String(entry.installCommand.split(separator: " ")[2]))?.host
                #expect(host.map(entry.installDomains.contains) == true, "\(entry.driver)")
            }
        }
    }

    @Test func grokIsAskedForItsVersionWithoutSelfUpdating() {
        #expect(ProviderManifest.entry(for: "grok")?.versionArguments == ["--no-auto-update", "--version"])
        #expect(ProviderManifest.entry(for: "kiro")?.versionArguments == ["--version"])
    }

    @Test func detectionRunsOnlyTheVersionCommand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-detect-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let script = "\(directory)/fake"
        try "#!/bin/sh\necho \"$@\" >> \(directory)/calls\necho 'fake 2.4.1 (abc123)'\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let entry = ManifestEntry(driver: "fake", executable: "fake", defaultDirectories: [directory], minimumVersion: "1.0.0", recommendedVersion: nil,
                                  knownBadVersions: [], installCommand: "true", installDomains: [], updateCommand: "fake update", loginCommand: nil,
                                  documentID: "agents.fake", versionArguments: ["--no-auto-update", "--version"])

        // Found in the manifest's default location, off the PATH.
        let found = await ToolchainDetection.detect(entry, environment: ["PATH": "/usr/bin:/bin"])
        #expect(found.executablePath == script)
        #expect(found.version?.description == "2.4.1")
        #expect(!found.versionUnreadable)
        #expect(try String(contentsOfFile: "\(directory)/calls", encoding: .utf8) == "--no-auto-update --version\n")

        try "#!/bin/sh\nexit 3\n".write(toFile: script, atomically: true, encoding: .utf8)
        #expect(await ToolchainDetection.detect(entry, environment: [:]).versionUnreadable)

        var missing = entry
        missing.defaultDirectories = []
        #expect(await ToolchainDetection.detect(missing, environment: ["PATH": "/usr/bin:/bin"]) == ToolchainDetection.Finding())
    }

    @Test func ownershipFollowsTheResolvedPath() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-own-\(UUID().uuidString.prefix(8))").path
        let modules = "\(base)/lib/node_modules/@openai/codex/bin"
        try FileManager.default.createDirectory(atPath: modules, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(modules)/codex.js", contents: Data())
        try FileManager.default.createDirectory(atPath: "\(base)/bin", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: "\(base)/bin/codex", withDestinationPath: "../lib/node_modules/@openai/codex/bin/codex.js")
        guard case let .packageManager(root) = InstallOwnership.detect(executable: "\(base)/bin/codex") else {
            Issue.record("expected packageManager")
            return
        }
        #expect(root.hasSuffix("/lib"))
        #expect(InstallOwnership.detect(executable: "/opt/homebrew/bin/gh").isHomebrewOrUnknown)
        #expect(InstallOwnership.detect(executable: "/usr/bin/git") == .unknown)
    }

    @Test func ownershipFollowsTheWholeSymlinkChain() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-chain-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: "\(base)/lib/node_modules/@x/cli/bin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(base)/realbin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(base)/bin", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(base)/lib/node_modules/@x/cli/bin/cli.js", contents: Data())
        try FileManager.default.createSymbolicLink(atPath: "\(base)/realbin/cli", withDestinationPath: "../lib/node_modules/@x/cli/bin/cli.js")
        try FileManager.default.createSymbolicLink(atPath: "\(base)/bin/cli", withDestinationPath: "../realbin/cli")
        // One level of resolution stops in realbin and misses the owner; the chain does not.
        guard case .packageManager = InstallOwnership.detect(executable: "\(base)/bin/cli") else {
            Issue.record("expected packageManager through the whole chain")
            return
        }
    }

    @Test func versionManagersOwnTheirPins() {
        for path in ["\(NSHomeDirectory())/.local/share/mise/installs/claude/2.1.0/bin/claude",
                     "\(NSHomeDirectory())/.asdf/installs/nodejs/22.0.0/bin/claude",
                     "\(NSHomeDirectory())/.volta/tools/image/packages/claude/bin/claude"] {
            #expect(InstallOwnership.detect(executable: path) == .versionManager, Comment(rawValue: path))
        }
    }

    @Test func ownershipChecksNodeModulesBeforeHomebrewPrefixAndExcludesAppBundles() throws {
        let hbNpm = "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js"
        guard case .packageManager = InstallOwnership.detect(executable: hbNpm) else {
            Issue.record("expected packageManager for /opt/homebrew/lib/node_modules path")
            return
        }
        // Only test literal /opt/homebrew/lib/node_modules only if present, or verify InstallOwnership handles /node_modules/ anywhere,
        // and verify .app bundles under ~/Applications are .unknown rather than .standalone.
        let homeApp = "\(NSHomeDirectory())/Applications/VeilAuditFake.app/Contents/MacOS"
        try FileManager.default.createDirectory(atPath: homeApp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: "\(NSHomeDirectory())/Applications/VeilAuditFake.app") }
        FileManager.default.createFile(atPath: "\(homeApp)/VeilAuditFake", contents: Data())
        #expect(InstallOwnership.detect(executable: "\(homeApp)/VeilAuditFake") == .unknown)
    }
}

extension InstallOwnership {
    var isHomebrewOrUnknown: Bool {
        switch self {
        case .homebrew, .unknown: true
        default: false
        }
    }
}

@Suite struct SetupPlannerTests {
    private let codex = ProviderManifest.entry(for: "codex")!

    @Test func accountLoginCommandsAreAllowlisted() throws {
        let entry = try #require(ProviderManifest.entry(for: "zcode"))
        for family in ["bigmodel", "zai"] {
            let plan = try #require(SetupPlanner.login(entry, target: family))
            #expect(plan.commands == ["zcode login " + family])
            #expect(plan.steps.first?.viaShell == false)
            #expect(plan.steps.first?.arguments == ["login", family])
        }
        #expect(SetupPlanner.login(entry, target: "bigmodel --other") == nil)
        #expect(SetupPlanner.login(codex, target: "bigmodel") == nil)
    }

    @Test func kimiRegionIsExplicitInBothLoginAndInstallPlans() throws {
        let entry = try #require(ProviderManifest.entry(for: "kimi"))
        // Older clients leave the region choice to Kimi's native login.
        #expect(SetupPlanner.plan(entry: entry, need: .notLoggedIn, executablePath: nil)?.commands == ["kimi login"])
        for region in ["mainland-cn", "global"] {
            let login = try #require(SetupPlanner.login(entry, target: region))
            #expect(login.action == .login)
            #expect(login.commands == ["kimi login --region \(region)"])
            #expect(login.steps.first?.executable == "kimi")
            #expect(login.steps.first?.arguments == ["login", "--region", region])
            #expect(login.steps.first?.viaShell == false)
            let install = try #require(SetupPlanner.login(entry, target: region, installFirst: true))
            #expect(install.action == .install)
            #expect(install.commands == [entry.installCommand] + login.commands)
            #expect(install.steps.last == login.steps.first)
            #expect(install.domains == entry.installDomains)
        }
        for target in ["bigmodel", "cn", "global --other"] {
            #expect(SetupPlanner.login(entry, target: target) == nil)
            #expect(SetupPlanner.login(entry, target: target, installFirst: true) == nil)
        }
    }

    @Test(arguments: ProviderManifest.builtIn)
    func packageRoutes(_ entry: ManifestEntry) throws {
        let install = try #require(SetupPlanner.plan(entry: entry, need: .notInstalled, executablePath: nil))
        #expect(install.commands == [entry.installCommand] + [entry.loginCommand].compactMap { $0 })
        #expect(install.domains == entry.installDomains)
        #expect((install.steps.count == 1) == ["pi", "opencode"].contains(entry.driver))
        for (target, command) in entry.loginVariants ?? [:] {
            let selected = try #require(SetupPlanner.login(entry, target: target, installFirst: true))
            #expect(selected.commands == [entry.installCommand, command])
            #expect(selected.steps.last?.acceptsTerminalInput == entry.loginAcceptsTerminalInput)
        }
        let manual = try #require(SetupPlanner.plan(entry: entry, need: .outdated,
                                                   executablePath: "/test/.asdf/installs/agent/bin/\(entry.executable)"))
        #expect(manual.manual && manual.commands == [entry.updateCommand])
        let path = entry.driver == "zcode" ? "/Applications/ZCode.app" : "/opt/homebrew/Cellar/fixture/bin/\(entry.executable)"
        let brew = try #require(SetupPlanner.plan(entry: entry, need: .outdated, executablePath: path))
        #expect(brew.manual == (entry.driver == "zcode"))
        #expect(brew.commands.first == entry.homebrewUpdateCommand)
        if !brew.manual { #expect(brew.domains.contains("ghcr.io")) }

        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".veil-fixture-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        if entry.driver != "zcode" {
            let native = try #require(SetupPlanner.plan(entry: entry, need: .outdated, executablePath: home.appendingPathComponent(entry.executable).path))
            #expect(!native.manual && native.commands == [entry.updateCommand])
            #expect(native.domains == entry.updateDomains)
        }
        let prefix = home.appendingPathComponent("lib/node_modules/fixture")
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        let npm = prefix.appendingPathComponent("npm").path
        FileManager.default.createFile(atPath: npm, contents: Data(), attributes: [.posixPermissions: 0o700])
        let managed = try #require(SetupPlanner.plan(entry: entry, need: .outdated, executablePath: prefix.appendingPathComponent(entry.executable).path))
        if let package = entry.npmPackage {
            #expect(!managed.manual)
            #expect(managed.commands == ["\(npm) install -g \(package)@latest"])
            #expect(managed.domains.contains("registry.npmjs.org"))
        } else { #expect(managed.manual) }
    }

    @Test func installIsFollowedByTheOfficialLogin() throws {
        let plan = try #require(SetupPlanner.plan(entry: codex, need: .notInstalled, executablePath: nil))
        #expect(plan.action == .install)
        #expect(plan.commands == [codex.installCommand, "codex login"])
        #expect(plan.steps.first?.viaShell == true && plan.steps.first?.arguments == ["-c", codex.installCommand])
        #expect(plan.steps.last?.executable == "codex" && plan.steps.last?.arguments == ["login"])
        #expect(plan.domains == codex.installDomains)
        #expect(SetupPlanner.plan(entry: codex, need: .nothing, executablePath: nil) == nil)
    }

    @Test func updatesRunThroughWhoeverProvablyOwnsTheInstall() throws {
        // Standalone: the CLI's own updater (§7.8).
        let standalone = "\(NSHomeDirectory())/.veil-test-\(UUID().uuidString.prefix(6))/bin"
        try FileManager.default.createDirectory(atPath: standalone, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: (standalone as NSString).deletingLastPathComponent) }
        FileManager.default.createFile(atPath: "\(standalone)/codex", contents: Data())
        let own = try #require(SetupPlanner.plan(entry: codex, need: .outdated, executablePath: "\(standalone)/codex"))
        #expect(!own.manual)
        #expect(own.commands == ["codex update"])
        #expect(own.domains == codex.updateDomains)

        // Homebrew: brew upgrade, no proof needed beyond the resolved location.
        let brew = try #require(SetupPlanner.plan(entry: codex, need: .outdated, executablePath: "/opt/homebrew/bin/codex"))
        #expect(!brew.manual)
        #expect(brew.commands == ["brew upgrade --cask codex"])

        // npm: the install's own npm, never whichever one the PATH would give.
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-plan-\(UUID().uuidString.prefix(8))").path
        let modules = "\(base)/lib/node_modules/@openai/codex/bin"
        try FileManager.default.createDirectory(atPath: modules, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(base)/bin", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(modules)/codex.js", contents: Data())
        let npmBinary = "\(base)/bin/npm"
        FileManager.default.createFile(atPath: npmBinary, contents: Data())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npmBinary)
        try FileManager.default.createSymbolicLink(atPath: "\(base)/bin/codex", withDestinationPath: "../lib/node_modules/@openai/codex/bin/codex.js")
        let npm = try #require(SetupPlanner.plan(entry: codex, need: .outdated, executablePath: "\(base)/bin/codex"))
        #expect(!npm.manual)
        #expect(npm.commands == ["\(npmBinary) install -g @openai/codex@latest"])
        #expect(npm.steps.first?.executable == npmBinary)
        #expect(npm.domains.contains("registry.npmjs.org"))

        // Without a npm next to it the ownership is unprovable: manual guidance.
        try FileManager.default.removeItem(atPath: npmBinary)
        #expect(SetupPlanner.plan(entry: codex, need: .outdated, executablePath: "\(base)/bin/codex")?.manual == true)

        // Version managers and unknown installs are never updated by Veil.
        let pinned = "\(NSHomeDirectory())/.local/share/mise/installs/codex/0.147.0/bin/codex"
        #expect(SetupPlanner.plan(entry: codex, need: .outdated, executablePath: pinned)?.manual == true)
        #expect(SetupPlanner.plan(entry: codex, need: .outdated, executablePath: nil)?.manual == true)
    }

    @Test func agentsWithoutAPackageChannelGetNoManagerPlans() throws {
        // grok is not published on npm: even a provable npm install is manual.
        let grok = try #require(ProviderManifest.entry(for: "grok"))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-plan-\(UUID().uuidString.prefix(8))").path
        let modules = "\(base)/lib/node_modules/@xai/grok/bin"
        try FileManager.default.createDirectory(atPath: modules, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(modules)/grok.js", contents: Data())
        let plan = try #require(SetupPlanner.plan(entry: grok, need: .outdated, executablePath: "\(modules)/grok.js"))
        #expect(plan.manual)
        #expect(plan.commands == ["grok update"])
    }

    @Test func piManifestAndNpmUpdatePlan() throws {
        let entry = try #require(ProviderManifest.entry(for: "pi"))
        #expect(entry.executable == "pi")
        #expect(entry.minimumVersion == "1.7.0")
        #expect(entry.npmPackage == "@earendil-works/pi-coding-agent")
        #expect(entry.loginCommand == nil)
        #expect(entry.loginVariants?["openai-codex"] == "pi auth login openai-codex")
        #expect(SetupPlanner.plan(entry: entry, need: .notLoggedIn, executablePath: nil) == nil)
        let installOnly = try #require(SetupPlanner.plan(entry: entry, need: .notInstalled, executablePath: nil))
        #expect(installOnly.steps.map(\.action) == [.install])
        let codexLogin = try #require(SetupPlanner.login(entry, target: "openai-codex"))
        #expect(codexLogin.commands == ["pi auth login openai-codex"])
        #expect(SetupPlanner.login(entry, target: "unknown-provider") == nil)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pi-plan-\(UUID().uuidString.prefix(8))").path
        let modules = "\(base)/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle"
        try FileManager.default.createDirectory(atPath: modules, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(base)/bin", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        FileManager.default.createFile(atPath: "\(modules)/cli.js", contents: Data())
        let npmBinary = "\(base)/bin/npm"
        FileManager.default.createFile(atPath: npmBinary, contents: Data())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npmBinary)
        try FileManager.default.createSymbolicLink(atPath: "\(base)/bin/pi", withDestinationPath: "../lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js")
        let npm = try #require(SetupPlanner.plan(entry: entry, need: .outdated, executablePath: "\(base)/bin/pi"))
        #expect(!npm.manual)
        #expect(npm.commands == ["\(npmBinary) install -g @earendil-works/pi-coding-agent@latest"])
        #expect(npm.steps.first?.executable == npmBinary)
    }

    @Test func devinManifestAndSetupPlans() throws {
        let entry = try #require(ProviderManifest.entry(for: "devin"))
        #expect(entry.executable == "devin")
        #expect(entry.minimumVersion == "3000.16.16")
        #expect(entry.recommendedVersion == "3000.17.16")
        #expect(entry.loginCommand == "devin --process-model in-process auth login")
        #expect(entry.configureArguments == ["--process-model", "in-process"])

        let install = try #require(SetupPlanner.plan(entry: entry, need: .notInstalled, executablePath: nil))
        #expect(install.action == .install)
        #expect(install.commands == [entry.installCommand, "devin --process-model in-process auth login"])
        #expect(install.steps.last?.executable == "devin")
        #expect(install.steps.last?.arguments == ["--process-model", "in-process", "auth", "login"])
        #expect(install.domains == ["cli.devin.ai", "static.devin.ai"])

        let login = try #require(SetupPlanner.plan(entry: entry, need: .notLoggedIn, executablePath: nil))
        #expect(login.action == .login)
        #expect(login.steps.first?.arguments == ["--process-model", "in-process", "auth", "login"])

        // Standalone install under HOME auto-updates via `devin update`.
        let standaloneDir = "\(NSHomeDirectory())/.veil-devin-own-\(UUID().uuidString.prefix(6))/bin"
        try FileManager.default.createDirectory(atPath: standaloneDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: (standaloneDir as NSString).deletingLastPathComponent) }
        FileManager.default.createFile(atPath: "\(standaloneDir)/devin", contents: Data())
        let standaloneUpdate = try #require(SetupPlanner.plan(entry: entry, need: .outdated, executablePath: "\(standaloneDir)/devin"))
        #expect(!standaloneUpdate.manual)
        #expect(standaloneUpdate.commands == ["devin update"])
        #expect(standaloneUpdate.domains == ["static.devin.ai"])

        // Bundled Devin.app executable is `.unknown` ownership -> manual update guidance.
        let appBinary = "/Applications/Devin.app/Contents/Resources/app/extensions/windsurf/devin/bin/devin"
        #expect(InstallOwnership.detect(executable: appBinary) == .unknown)
        let appUpdate = try #require(SetupPlanner.plan(entry: entry, need: .outdated, executablePath: appBinary))
        #expect(appUpdate.manual)
        #expect(appUpdate.commands == ["devin update"])
    }

    @Test func transcriptsKeepTheNewestBytes() {
        var transcript = Transcript(limit: 8)
        transcript.append(Data("hello ".utf8))
        transcript.append(Data("world".utf8))
        #expect(String(decoding: transcript.data, as: UTF8.self) == "lo world")
    }
}

@Suite struct VersionPolicyTests {
    private let codex = ProviderManifest.entry(for: "codex")!

    private func entry(minimum: String = "1.0.0", recommended: String? = nil, bad: [String] = []) -> ManifestEntry {
        var entry = codex
        entry.minimumVersion = minimum
        entry.recommendedVersion = recommended
        entry.knownBadVersions = bad
        return entry
    }

    @Test func belowTheMinimumIsBlocked() {
        let verdict = VersionPolicy.assess(SemanticVersion("0.9.0")!, entry: entry(minimum: "1.0.0"))
        #expect(verdict.belowMinimum)
        #expect(!verdict.knownBad)
    }

    @Test func belowTheRecommendedIsOfferedAnUpdate() {
        let verdict = VersionPolicy.assess(SemanticVersion("1.5.0")!, entry: entry(recommended: "2.0.0"))
        #expect(verdict.update?.description == "2.0.0")
        #expect(!verdict.belowMinimum)
        // At or above the recommendation nothing is offered.
        #expect(VersionPolicy.assess(SemanticVersion("2.0.0")!, entry: entry(recommended: "2.0.0")).update == nil)
        #expect(VersionPolicy.assess(SemanticVersion("2.1.0")!, entry: entry(recommended: "2.0.0")).update == nil)
        // No recommendation, no update.
        #expect(VersionPolicy.assess(SemanticVersion("1.0.0")!, entry: entry()).update == nil)
    }

    @Test func knownBadVersionsWarn() {
        #expect(VersionPolicy.assess(SemanticVersion("1.2.0")!, entry: entry(bad: ["1.2.0"])).knownBad)
        #expect(!VersionPolicy.assess(SemanticVersion("1.2.1")!, entry: entry(bad: ["1.2.0"])).knownBad)
    }

    @Test func builtInRecommendedVersionsParseAndPassTheMinimum() {
        for entry in ProviderManifest.builtIn {
            guard let recommended = entry.recommendedVersion, let parsed = SemanticVersion(recommended) else { continue }
            #expect(parsed >= SemanticVersion(entry.minimumVersion)!, Comment(rawValue: entry.driver))
        }
    }
}
