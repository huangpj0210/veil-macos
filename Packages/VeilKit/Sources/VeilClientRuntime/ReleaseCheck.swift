import Foundation

/// Only signed, architecture-specific feeds in the distributor's repository.
public struct ReleaseCheck: Sendable {
    public let repository: String
    public let version: String
    public let feed: URL

    public init?(repository: String, installed: String, architecture: String) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count <= 39, parts[1].count <= 100,
              !parts[0].hasPrefix("-"), !parts[0].hasSuffix("-"),
              parts[0].utf8.allSatisfy({ Self.alphanumeric($0) || $0 == 45 }),
              parts[1].utf8.allSatisfy({ Self.alphanumeric($0) || [45, 46, 95].contains($0) }),
              !parts[0].isEmpty, !parts[1].isEmpty, parts[1] != ".", parts[1] != "..",
              Self.version(installed) != nil, ["arm64", "x86_64"].contains(architecture),
              let feed = URL(string: "https://github.com/\(repository)/releases/latest/download/appcast-\(architecture).xml") else { return nil }
        self.repository = repository
        self.version = installed
        self.feed = feed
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
}
