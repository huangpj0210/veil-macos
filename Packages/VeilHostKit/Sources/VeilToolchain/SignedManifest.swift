import CryptoKit
import Foundation
import VeilSystem

/// Verified manifest payload distributed for on-demand toolchain refreshes (PRV-12).
public struct ManifestPayload: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var generatedAt: String
    public var entries: [ManifestEntry]

    public init(schemaVersion: Int = 1, generatedAt: String, entries: [ManifestEntry]) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.entries = entries
    }
}

/// Detached Ed25519 signature over UTF-8 JSON `payload` (PRV-12, SEC-07).
public struct SignedManifestEnvelope: Codable, Sendable, Equatable {
    public var payload: String
    public var signature: String

    public init(payload: String, signature: String) {
        self.payload = payload
        self.signature = signature
    }
}

public enum ManifestVerificationError: Error, Sendable, Equatable {
    case invalidPublicKey
    case invalidSignatureEncoding
    case signatureRejected
    case invalidPayloadEncoding
    case unsupportedSchema(Int)
    case emptyEntries
    case invalidEntry(driver: String)
    case insecureURL(driver: String, url: String)
    case disallowedDomain(driver: String, domain: String)
}

/// Verifies Ed25519-signed agent manifests and enforces SEC-07 download-domain allowlists.
public enum ManifestVerifier {
    public static let pinnedPublicKeyBase64 = "kyvBGkI6xvkz5ZHeyQ42Ze3AMHr5IR1L1Ff/BE4z84s="

    public static var pinnedPublicKeys: [Curve25519.Signing.PublicKey] {
        guard let raw = Data(base64Encoded: pinnedPublicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            return []
        }
        return [key]
    }

    public static func sign(
        _ payload: ManifestPayload,
        with privateKey: Curve25519.Signing.PrivateKey
    ) throws -> SignedManifestEnvelope {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)
        let signature = try privateKey.signature(for: payloadData)
        return SignedManifestEnvelope(
            payload: String(decoding: payloadData, as: UTF8.self),
            signature: signature.base64EncodedString()
        )
    }

    public static func verify(
        _ envelope: SignedManifestEnvelope,
        publicKeys: [Curve25519.Signing.PublicKey] = pinnedPublicKeys
    ) throws -> ManifestPayload {
        guard !publicKeys.isEmpty else {
            throw ManifestVerificationError.invalidPublicKey
        }
        guard let sigData = Data(base64Encoded: envelope.signature) else {
            throw ManifestVerificationError.invalidSignatureEncoding
        }
        let payloadData = Data(envelope.payload.utf8)
        guard publicKeys.contains(where: { $0.isValidSignature(sigData, for: payloadData) }) else {
            throw ManifestVerificationError.signatureRejected
        }
        let decoded: ManifestPayload
        do {
            decoded = try JSONDecoder().decode(ManifestPayload.self, from: payloadData)
        } catch {
            throw ManifestVerificationError.invalidPayloadEncoding
        }
        guard decoded.schemaVersion == 1 else {
            throw ManifestVerificationError.unsupportedSchema(decoded.schemaVersion)
        }
        guard !decoded.entries.isEmpty else {
            throw ManifestVerificationError.emptyEntries
        }
        for entry in decoded.entries {
            try validate(entry)
        }
        return decoded
    }

    public static func validate(_ entry: ManifestEntry) throws {
        guard !entry.driver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !entry.executable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              SemanticVersion(entry.minimumVersion) != nil else {
            throw ManifestVerificationError.invalidEntry(driver: entry.driver)
        }
        try validateCommandURLs(entry.installCommand, allowedDomains: entry.installDomains, driver: entry.driver)
        let updateDomains = entry.updateDomains.isEmpty ? entry.installDomains : entry.updateDomains
        try validateCommandURLs(entry.updateCommand, allowedDomains: updateDomains, driver: entry.driver)
    }

    public static func merge(
        verified: [ManifestEntry],
        into base: [ManifestEntry] = ProviderManifest.builtIn
    ) -> [ManifestEntry] {
        let byDriver = Dictionary(verified.map { ($0.driver, $0) }, uniquingKeysWith: { _, latest in latest })
        var merged = base.map { byDriver[$0.driver] ?? $0 }
        let existingDrivers = Set(base.map(\.driver))
        for entry in verified where !existingDrivers.contains(entry.driver) {
            merged.append(entry)
        }
        return merged
    }

    private static func validateCommandURLs(
        _ command: String,
        allowedDomains: [String],
        driver: String
    ) throws {
        let normalizedDomains = allowedDomains
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        for token in extractURLTokens(from: command) {
            guard let components = URLComponents(string: token),
                  let scheme = components.scheme?.lowercased() else {
                throw ManifestVerificationError.insecureURL(driver: driver, url: token)
            }
            guard scheme == "https" else {
                throw ManifestVerificationError.insecureURL(driver: driver, url: token)
            }
            guard let host = components.host?.lowercased(), !host.isEmpty else {
                throw ManifestVerificationError.insecureURL(driver: driver, url: token)
            }
            let permitted = normalizedDomains.contains { domain in
                host == domain || host.hasSuffix("." + domain)
            }
            guard permitted else {
                throw ManifestVerificationError.disallowedDomain(driver: driver, domain: host)
            }
        }
    }

    private static func extractURLTokens(from command: String) -> [String] {
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'();|&<>`"))
        return command
            .components(separatedBy: delimiters)
            .filter { $0.contains("://") }
    }
}

/// Persists verified signed manifest updates on disk and re-verifies on every load (PRV-12).
public struct ManifestStore: Sendable {
    public let fileURL: URL

    public init(directory: String) {
        self.fileURL = URL(fileURLWithPath: directory).appendingPathComponent("manifest-verified.json")
    }

    public func loadVerified(
        publicKeys: [Curve25519.Signing.PublicKey] = ManifestVerifier.pinnedPublicKeys
    ) -> ManifestPayload? {
        guard let data = try? Data(contentsOf: fileURL),
              let envelope = try? JSONDecoder().decode(SignedManifestEnvelope.self, from: data),
              let verified = try? ManifestVerifier.verify(envelope, publicKeys: publicKeys) else {
            return nil
        }
        return verified
    }

    public func loadEntries(
        fallback: [ManifestEntry] = ProviderManifest.builtIn,
        publicKeys: [Curve25519.Signing.PublicKey] = ManifestVerifier.pinnedPublicKeys
    ) -> [ManifestEntry] {
        guard let verified = loadVerified(publicKeys: publicKeys) else {
            return fallback
        }
        return ManifestVerifier.merge(verified: verified.entries, into: fallback)
    }

    @discardableResult
    public func save(
        _ envelope: SignedManifestEnvelope,
        publicKeys: [Curve25519.Signing.PublicKey] = ManifestVerifier.pinnedPublicKeys
    ) throws -> ManifestPayload {
        let verified = try ManifestVerifier.verify(envelope, publicKeys: publicKeys)
        let encoded = try JSONEncoder().encode(envelope)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try encoded.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return verified
    }
}
