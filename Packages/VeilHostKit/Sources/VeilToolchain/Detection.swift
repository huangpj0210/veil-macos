import Foundation
import VeilSystem

/// Passive detection from the manifest alone (PRV-06): where the CLI is and
/// which version it reports. Runs nothing but the manifest's version command.
public enum ToolchainDetection {
    public struct Finding: Sendable, Equatable {
        public var executablePath: String?
        public var version: SemanticVersion?

        public init(executablePath: String? = nil, version: SemanticVersion? = nil) {
            self.executablePath = executablePath
            self.version = version
        }

        /// Found, but the version command failed or printed no version.
        public var versionUnreadable: Bool { executablePath != nil && version == nil }
    }

    public static func detect(_ entry: ManifestEntry, environment: [String: String], executablePath: String? = nil) async -> Finding {
        guard let path = executablePath
            ?? ExecutableLocator.find(entry.executable, path: environment["PATH"], extraDirectories: entry.defaultDirectories)
        else { return Finding() }
        let output = try? await CommandRunner.run(path, entry.versionArguments, environment: environment, timeout: .seconds(20))
        return Finding(executablePath: path, version: output.flatMap { $0.succeeded ? SemanticVersion($0.stdout) : nil })
    }
}
