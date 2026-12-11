import Foundation
import Testing
@testable import VeilHostServices

/// Browser kernel packaging (§10.4): the shipped host uses the copy embedded in
/// Veil.app; only development overrides point elsewhere.
@Suite(.serialized) struct BrowserBundleTests {
    @Test func embeddedKernelIsFoundBesideTheBundledHost() throws {
        let fixture = try BrowserBundleFixture()
        defer { fixture.remove() }
        let configuration = fixture.configuration()
        let resolved = VeilHost.browserConfiguration(configuration, hostExecutablePath: fixture.hostExecutable)
        #expect(resolved?.appPath == fixture.embeddedKernel)
    }

    @Test func explicitDevelopmentKernelWinsOverTheEmbeddedCopy() throws {
        let fixture = try BrowserBundleFixture()
        defer { fixture.remove() }
        let override = "\(fixture.root)/override/veil-browser.app"
        try FileManager.default.createDirectory(atPath: override, withIntermediateDirectories: true)
        var configuration = fixture.configuration()
        configuration.browserApp = override
        let resolved = VeilHost.browserConfiguration(configuration, hostExecutablePath: fixture.hostExecutable)
        #expect(resolved?.appPath == override)
    }

    @Test func standaloneHostDoesNotUseDataDirectoryComponents() throws {
        let fixture = try BrowserBundleFixture()
        defer { fixture.remove() }
        let stale = "\(fixture.root)/data/browsers/999.0/veil-browser.app"
        try FileManager.default.createDirectory(atPath: stale, withIntermediateDirectories: true)
        let configuration = fixture.configuration()
        let resolved = VeilHost.browserConfiguration(configuration, hostExecutablePath: "\(fixture.root)/veild")
        #expect(resolved == nil)
    }
}

private struct BrowserBundleFixture {
    let root: String
    let hostExecutable: String
    let embeddedKernel: String

    init() throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("veil-browser-bundle-\(UUID().uuidString.prefix(8))")
        let contents = "\(root)/Veil.app/Contents"
        hostExecutable = "\(contents)/MacOS/veild"
        embeddedKernel = "\(root)/Veil.app"
        try FileManager.default.createDirectory(atPath: (hostExecutable as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: hostExecutable, contents: Data())
        let kernel = "\(contents)/MacOS/veil-browser"
        FileManager.default.createFile(atPath: kernel, contents: Data())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kernel)
    }

    func configuration() -> VeilHost.Configuration {
        VeilHost.Configuration(dataDirectory: "\(root)/data", socketPath: nil, worktreesRoot: "\(root)/worktrees", scratchRoot: "\(root)/scratch",
                               drivers: [], resolveLoginShell: false, appVersion: "test", probeOnStart: false)
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }
}
