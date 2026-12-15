import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilToolchain
@testable import VeilHostServices

struct AgentReleasesTests {
    @Test func sourcesAndFailureIsolation() async throws {
        let drivers = Set(ProviderManifest.builtIn.map(\.driver))
        #expect(drivers == Set(ReleaseSource.sources.keys))
        let releases = AgentReleases()
        let failures = await releases.refresh(Set(drivers.compactMap { AgentReleases.Target($0) })) { url in
            if url.host == "x.ai" { return Data("1.2.3\n".utf8) }
            if url.host == "cdn.kimi.com" { throw URLError(.timedOut) }
            return Data(#"{"version":"1.2.3","command":"ignored"}"#.utf8)
        }
        #expect(failures == ["kimi"])
        #expect(releases.latest("grok")?.description == "1.2.3")
        #expect(releases.latest("codex")?.description == "1.2.3")
        let codex = try #require(AgentReleases.Target("codex"))
        let retry = await releases.refresh([codex]) { _ in Data(#"{"version":"1.2.4-beta"}"#.utf8) }
        #expect(retry == ["codex"])
        #expect(releases.latest("codex")?.description == "1.2.3")
        #expect(AgentReleases.parse(Data("<html>1.2.3</html>".utf8), format: .text) == nil)
    }

    @Test func loginAndVersionPolicyRemainIndependent() {
        let record = InstanceRecord(id: InstanceID("pin_test"), driver: "codex", authMode: .vendorCLI,
                                    state: .ready, capabilities: Capabilities(), models: [])
        func probe(_ state: ProviderSetupState, version: String = "0.175.0") -> InstanceRecord {
            HostContext.applying(ProbeResult(state: state, version: version, capabilities: Capabilities()),
                                 to: record, entry: ProviderManifest.entry(for: "codex"), latest: SemanticVersion("0.180.0"))
        }
        #expect(probe(.notLoggedIn).state == .notLoggedIn)
        #expect(probe(.notLoggedIn).availableVersion == "0.180.0")
        #expect(probe(.ready).state == .cannotAutoUpdate)
        #expect(probe(.ready, version: "0.181.0").availableVersion == nil)
        #expect(probe(.ready, version: "0.100.0").state == .versionTooLow)
    }

    @Test func versionSourceIsIndependentOfCompatibilityAndRecommendation() throws {
        let record = InstanceRecord(id: InstanceID("codex_test"), driver: "codex", authMode: .vendorCLI,
                                    state: .versionTooLow, capabilities: Capabilities(), models: [])
        var entry = try #require(ProviderManifest.entry(for: "codex"))
        entry.recommendedVersion = "0.175.0"
        let probe = ProbeResult(state: .versionTooLow, version: "0.174.0", capabilities: Capabilities(),
                                error: DomainError(VPErrorCode.isolationUnsupported, ["minimum": "0.175.0"]))
        let recommended = HostContext.applying(probe, to: record, entry: entry)
        #expect(recommended.availableVersion == "0.175.0")
        #expect(!VPMap.instance(recommended).availableVersionChecked)
        let confirmed = HostContext.applying(probe, to: recommended, entry: entry, latest: SemanticVersion("0.175.0"))
        let wire = try VPProviderInstance(serializedBytes: VPMap.instance(confirmed).serializedData())
        #expect(wire.availableVersionChecked)
        #expect(wire.availableVersion == wire.error.args["minimum"])
        let newer = VPMap.instance(HostContext.applying(probe, to: confirmed, entry: entry, latest: SemanticVersion("0.180.0")))
        #expect(newer.availableVersionChecked)
        #expect(newer.availableVersion == "0.180.0")
        #expect(newer.error.args["minimum"] == "0.175.0")
        entry.recommendedVersion = nil
        let minimumOnly = VPMap.instance(HostContext.applying(probe, to: confirmed, entry: entry))
        #expect(minimumOnly.availableVersion.isEmpty)
        #expect(!minimumOnly.availableVersionChecked)
        #expect(minimumOnly.error.args["minimum"] == "0.175.0")
    }

    @Test func bundleVersionIsSeparateFromCLI() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "4.2.0", "CFBundleIdentifier": "dev.zcode.app"], format: .binary, options: 0)
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        #expect(AgentReleases.appVersion(app.path, bundleID: "different.app") == nil)
        let record = InstanceRecord(id: InstanceID("pin_z"), driver: "zcode", authMode: .vendorCLI,
                                    state: .ready, capabilities: Capabilities(), models: [])
        let result = ProbeResult(state: .ready, version: "0.18.4", executablePath: app.path, capabilities: Capabilities())
        func check(_ latest: String) -> InstanceRecord {
            HostContext.applying(result, to: record, entry: ProviderManifest.entry(for: "zcode"), latest: SemanticVersion(latest))
        }
        #expect(check("4.2.0").availableVersion == nil)
        #expect(check("4.2.1").availableVersion == "4.2.1")
        #expect(check("4.2.1").version == "0.18.4")
        #expect(VPMap.instance(check("4.2.1")).availableVersionChecked)
    }

    @Test func desktopReleasePrefersStableManifestAndFallsBackToCask() async throws {
        let target = try #require(AgentReleases.Target("zcode"))
        let releases = AgentReleases()
        let primary = await releases.refresh([target]) { url in
            #expect(url.host == "zcode.z.ai")
            #expect(url.query?.hasSuffix("&channel=1") == true)
            return Data("version: 4.2.1\nreleaseNotes: |-\n    version: 9.9.9".utf8)
        }
        #expect(primary.isEmpty)
        #expect(releases.latest("zcode")?.description == "4.2.1")
        for malformed in ["version: 4.3.0-beta", "releaseNotes: |-\n  version: 4.4.0", "version: 4.3.0\nversion: 4.4.0"] {
            let backup = await releases.refresh([target]) { url in
                if url.host == "zcode.z.ai" { return Data(malformed.utf8) }
                #expect(url.absoluteString == "https://formulae.brew.sh/api/cask/zcode.json")
                return Data(#"{"version":"4.2.0"}"#.utf8)
            }
            #expect(backup.isEmpty)
            #expect(releases.latest("zcode")?.description == "4.2.0")
        }
    }

    @Test func packageChannelsAreIndependent() async throws {
        let brewPath = "/opt/homebrew/Cellar/kimi-code/2.9.1/bin/kimi"
        let npmPath = "/opt/homebrew/lib/node_modules/@moonshot-ai/kimi-code/bin/kimi.js"
        let brew = try #require(AgentReleases.Target("kimi", path: brewPath))
        let npm = try #require(AgentReleases.Target("kimi", path: npmPath))
        #expect(brew.source.endpoint == "https://formulae.brew.sh/api/formula/kimi-code.json")
        #expect(npm.source.endpoint == "https://registry.npmjs.org/@moonshot-ai/kimi-code/latest")
        let releases = AgentReleases()
        let failures = await releases.refresh([brew, npm]) { url in
            if url.host == "formulae.brew.sh" { return Data(#"{"versions":{"stable":"2.9.2"}}"#.utf8) }
            return Data(#"{"version":"2.10.0"}"#.utf8)
        }
        #expect(failures.isEmpty)
        #expect(releases.latest("kimi", path: brewPath)?.description == "2.9.2")
        #expect(releases.latest("kimi", path: npmPath)?.description == "2.10.0")
        #expect(releases.latest("kimi") == nil)
        #expect(AgentReleases.parse(Data(#"{"version":"1.5.30,1234"}"#.utf8), format: .cask)?.description == "1.5.30")
        #expect(ReleaseSource.resolve("zcode", ownership: .homebrew(prefix: "/opt/homebrew"))?.bundleID == "dev.zcode.app")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_RELEASES_LIVE"] == "1"))
    func liveSources() async throws {
        let releases = AgentReleases()
        var targets = Set<AgentReleases.Target>()
        for entry in ProviderManifest.builtIn {
            targets.insert(try #require(AgentReleases.Target(entry.driver)))
            targets.insert(try #require(AgentReleases.Target(entry.driver, path: "/opt/homebrew/Cellar/test/bin/tool")))
            if let package = entry.npmPackage {
                targets.insert(try #require(AgentReleases.Target(entry.driver, path: "/opt/homebrew/lib/node_modules/\(package)/bin/tool")))
            }
        }
        let failures = await releases.refresh(targets)
        #expect(failures == [])
    }
}
