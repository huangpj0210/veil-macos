import Foundation

/// OPS-03. Only a distributor-specified public GitHub repository can be
/// queried. Project configuration, release notes and payload URLs are ignored.
public struct ReleaseCheck: Sendable {
    public enum Outcome: Equatable, Sendable {
        case current
        case available(version: String, page: URL)
    }

    public let repository: String
    private let installed: [Int]

    public init?(repository: String, installed: String) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count <= 39, parts[1].count <= 100,
              !parts[0].hasPrefix("-"), !parts[0].hasSuffix("-"),
              parts[0].utf8.allSatisfy({ Self.alphanumeric($0) || $0 == 45 }),
              parts[1].utf8.allSatisfy({ Self.alphanumeric($0) || [45, 46, 95].contains($0) }),
              !parts[0].isEmpty, !parts[1].isEmpty, parts[1] != ".", parts[1] != "..",
              let installed = Self.version(installed) else { return nil }
        self.repository = repository
        self.installed = installed
    }

    private static func alphanumeric(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
    }

    private static func version(_ string: String) -> [Int]? {
        guard string.utf8.count <= 36 else { return nil }
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            !part.isEmpty && part.count <= 10 && (part == "0" || part.first != "0") &&
                part.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        return parts.compactMap { Int($0) }
    }

    private struct Metadata: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    func result(_ payload: Data) throws -> Outcome {
        let metadata = try JSONDecoder().decode(Metadata.self, from: payload)
        let tag = metadata.tag_name
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard !metadata.draft, !metadata.prerelease, let latest = Self.version(version),
              let page = URL(string: "https://github.com/\(repository)/releases/tag/\(tag)") else {
            throw URLError(.cannotParseResponse)
        }
        return installed.lexicographicallyPrecedes(latest) ? .available(version: version, page: page) : .current
    }

    public func check() async throws -> Outcome {
        guard let endpoint = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Veil", forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request, delegate: NoReleaseRedirects())
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url == endpoint else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1_048_576 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return try result(data)
    }
}

private final class NoReleaseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
