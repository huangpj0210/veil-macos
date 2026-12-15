import CryptoKit
import Foundation
import VeilEngine
import VeilProtocol
import VeilToolchain

extension HostContext {
    private static let allowedManifestHosts: Set<String> = [
        "github.com",
        "raw.githubusercontent.com",
        "objects.githubusercontent.com",
    ]

    func refreshManifest(_ request: VPProviderManifestRefreshRequest) async throws -> VPProviderManifestRefreshResponse {
        let manifestStore = ManifestStore(directory: dataDirectory)
        let rawURL = request.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let envURL = ProcessInfo.processInfo.environment["VEIL_MANIFEST_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetString = !rawURL.isEmpty ? rawURL : envURL

        guard !targetString.isEmpty else {
            if let existing = manifestStore.loadVerified() {
                return VPProviderManifestRefreshResponse.with {
                    $0.updated = false
                    $0.generatedAt = existing.generatedAt
                    $0.entryCount = UInt32(manifest.count)
                    $0.source = "signed_cache"
                }
            }
            return VPProviderManifestRefreshResponse.with {
                $0.updated = false
                $0.generatedAt = ""
                $0.entryCount = UInt32(manifest.count)
                $0.source = "builtin"
            }
        }

        guard let url = URL(string: targetString),
              let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host?.lowercased(),
              Self.allowedManifestHosts.contains(host) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "url"])
        }

        return try await refreshManifest(from: url)
    }

    func refreshManifest(
        from url: URL,
        publicKeys: [Curve25519.Signing.PublicKey] = ManifestVerifier.pinnedPublicKeys,
        fetcher: @Sendable (URL) async throws -> (Data, URLResponse) = { url in
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            return try await URLSession.shared.data(for: req)
        }
    ) async throws -> VPProviderManifestRefreshResponse {
        let (data, response) = try await fetcher(url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DomainError(VPErrorCode.connectionClosed, ["status": "\(http.statusCode)"])
        }
        guard data.count <= 1 << 20 else {
            throw DomainError(VPErrorCode.protocolWrongShape)
        }
        let envelope: SignedManifestEnvelope
        let verified: ManifestPayload
        do {
            envelope = try JSONDecoder().decode(SignedManifestEnvelope.self, from: data)
            verified = try ManifestStore(directory: dataDirectory).save(envelope, publicKeys: publicKeys)
        } catch {
            throw DomainError(VPErrorCode.protocolWrongShape)
        }

        let merged = ManifestVerifier.merge(verified: verified.entries, into: ProviderManifest.builtIn)
        replaceManifest(merged)
        await environment.refresh()
        try? await probe()
        return VPProviderManifestRefreshResponse.with {
            $0.updated = true
            $0.generatedAt = verified.generatedAt
            $0.entryCount = UInt32(merged.count)
            $0.source = "remote_signed"
        }
    }
}
