import Foundation
import VeilSystem

/// What the manifest says about one installed version (ONB-07): pure facts,
/// no I/O. The host combines them with the probe's findings into the state.
public struct VersionVerdict: Equatable, Sendable {
    /// Below the manifest's minimum: new sessions are blocked and the user is guided to update.
    public var belowMinimum: Bool
    /// A release with known problems: warned about, still runnable.
    public var knownBad: Bool
    /// The version Veil suggests updating to, when it is newer than installed.
    public var update: SemanticVersion?

    public init(belowMinimum: Bool, knownBad: Bool, update: SemanticVersion?) {
        self.belowMinimum = belowMinimum
        self.knownBad = knownBad
        self.update = update
    }
}

public enum VersionPolicy {
    public static func assess(_ version: SemanticVersion, entry: ManifestEntry) -> VersionVerdict {
        let minimum = SemanticVersion(entry.minimumVersion)
        let knownBad = entry.knownBadVersions.contains { SemanticVersion($0) == version }
        let update = entry.recommendedVersion.flatMap(SemanticVersion.init).flatMap { version < $0 ? $0 : nil }
        return VersionVerdict(belowMinimum: minimum.map { version < $0 } ?? false, knownBad: knownBad, update: update)
    }
}
