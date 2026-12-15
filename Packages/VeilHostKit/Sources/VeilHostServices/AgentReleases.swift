import Foundation
import os
import VeilSystem
import VeilToolchain

/// ONB-05. Only version numbers cross this boundary. Commands and installation
/// policy always come from the verified manifest.
final class AgentReleases: Sendable {
    struct Target: Hashable, Sendable {
        let driver: String
        let source: ReleaseSource

        init?(_ driver: String, path: String? = nil) {
            let ownership = path.map { InstallOwnership.detect(executable: $0) }
            guard let source = ReleaseSource.resolve(driver, ownership: ownership) else { return nil }
            self.driver = driver
            self.source = source
        }
    }

    private let versions = OSAllocatedUnfairLock(initialState: [ReleaseSource: SemanticVersion]())
    func latest(_ driver: String, path: String? = nil) -> SemanticVersion? {
        guard let target = Target(driver, path: path) else { return nil }
        return versions.withLock { $0[target.source] }
    }

    static func parse(_ data: Data, format: ReleaseSource.Format) -> SemanticVersion? {
        struct Release: Decodable { let version: String }
        struct Formula: Decodable {
            struct Versions: Decodable { let stable: String }
            let versions: Versions
        }
        let value: String?
        switch format {
        case .text:
            value = String(data: data, encoding: .utf8)
        case .formula:
            value = try? JSONDecoder().decode(Formula.self, from: data).versions.stable
        case .appBundleYAML:
            // Only consume the top-level version scalar, never release notes or download URLs.
            guard let yaml = String(data: data, encoding: .utf8) else { return nil }
            let fields = yaml.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("version:") }
            guard fields.count == 1 else { return nil }
            value = String(fields[0].dropFirst("version:".count))
        case .cask:
            // Some casks append a build identifier after the display version.
            let raw = try? JSONDecoder().decode(Release.self, from: data).version
            value = raw?.components(separatedBy: ",").first
        case .json:
            value = try? JSONDecoder().decode(Release.self, from: data).version
        }
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.wholeMatch(of: /v?[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}/) != nil else { return nil }
        return SemanticVersion(text)
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    static func fetch(_ url: URL) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.url?.host == url.host else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 512 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    func refresh(_ targets: Set<Target>, fetch: @Sendable @escaping (URL) async throws -> Data = AgentReleases.fetch) async -> [String] {
        await withTaskGroup(of: (Target, SemanticVersion?).self) { group in
            for target in targets {
                group.addTask {
                    guard let url = URL(string: target.source.endpoint) else { return (target, nil) }
                    let data = try? await fetch(url)
                    if let data, let version = Self.parse(data, format: target.source.format) {
                        return (target, version)
                    }
                    guard !Task.isCancelled, case let .appBundleYAML(_, fallback) = target.source.format,
                          let cask = URL(string: fallback), let backup = try? await fetch(cask) else { return (target, nil) }
                    return (target, Self.parse(backup, format: .cask))
                }
            }
            var failures = [String]()
            for await (target, version) in group {
                if let version { versions.withLock { $0[target.source] = version } }
                else { failures.append(target.driver) }
            }
            return failures.sorted()
        }
    }

    static func appVersion(_ path: String?, bundleID: String) -> SemanticVersion? {
        guard let path, path.hasSuffix(".app"),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == bundleID,
              let version = plist["CFBundleShortVersionString"] as? String else { return nil }
        return SemanticVersion(version)
    }
}
