import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilToolchain

/// A first-release agent from the manifest that this host build has no
/// adapter for yet. It is listed so that every agent has a card (ONB-02), but
/// it only reports what passive detection finds: whether the CLI is installed,
/// where, and which version. It stays `unsupported`, so it offers no setup
/// and no thread can pick it; it never starts a session.
public struct ManifestOnlyDriver: ProviderDriver {
    public let entry: ManifestEntry
    public var kind: String { entry.driver }
    public var descriptor: DriverDescriptor {
        DriverDescriptor(isPlaceholder: true, versionArguments: entry.versionArguments)
    }

    public init(_ entry: ManifestEntry) { self.entry = entry }

    public func probe(_ context: ProbeContext) async -> ProbeResult {
        let finding = await ToolchainDetection.detect(entry, environment: context.environment, executablePath: context.executablePath)
        return ProbeResult(state: .unsupported, version: finding.version?.description, executablePath: finding.executablePath,
                           capabilities: Capabilities(permissionModes: []),
                           error: finding.versionUnreadable ? DomainError("provider.probe_failed", ["driver": kind, "step": "version"]) : nil)
    }

    public func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        throw ProviderFailure(VPErrorCode.providerUnsupported, ["driver": kind])
    }

    /// One for each manifest agent that none of `drivers` handles.
    public static func placeholders(for manifest: [ManifestEntry], besides drivers: [any ProviderDriver]) -> [ManifestOnlyDriver] {
        let handled = Set(drivers.map(\.kind))
        return manifest.filter { !handled.contains($0.driver) }.map(ManifestOnlyDriver.init)
    }
}
