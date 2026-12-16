import Foundation
import VeilProtocol

extension VPProject {
    /// Returns a human-readable display name for this project within `projects`.
    /// Unique project names remain concise; duplicate names append the shortest
    /// distinguishing parent directory suffix (climbing upward as needed),
    /// falling back to the folder's own path components when aliases collide
    /// in the same parent directory. Never leaks internal project IDs.
    func displayName(in projects: [String: VPProject]) -> String {
        let baseName = name
        let normalizedBase = Self.normalizedName(baseName)
        let peers = projects.values.filter { other in
            other.id != id && Self.normalizedName(other.name) == normalizedBase
        }
        guard !peers.isEmpty else { return baseName }

        let ownParents = Self.parentPathComponents(of: rootPath)
        if !ownParents.isEmpty {
            let peerParents = peers.map { Self.parentPathComponents(of: $0.rootPath) }
            if let suffix = Self.shortestUniqueSuffix(for: ownParents, among: peerParents) {
                return "\(baseName) (\(suffix))"
            }
        }

        let ownComponents = Self.pathComponents(of: rootPath)
        if !ownComponents.isEmpty {
            let peerComponents = peers.map { Self.pathComponents(of: $0.rootPath) }
            if let suffix = Self.shortestUniqueSuffix(for: ownComponents, among: peerComponents) {
                return "\(baseName) (\(suffix))"
            }
            return "\(baseName) (\(rootPath))"
        }

        return baseName
    }

    /// Resolves a prompt-link project query against `projects` without
    /// arbitrarily picking among ambiguous matches.
    ///
    /// Priority: exact ID, full path, unique display name, unique project name,
    /// unique folder name. Returns `nil` for empty queries, non-existent paths,
    /// or ambiguity at any matching tier.
    static func resolvePromptProject(_ query: String, in projects: [String: VPProject]) -> VPProject? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let exact = projects[trimmed] {
            return exact
        }
        let idMatches = projects.values.filter { $0.id == trimmed }
        if !idMatches.isEmpty {
            return idMatches.count == 1 ? idMatches[0] : nil
        }

        let isPathQuery = trimmed.hasPrefix("/") || trimmed.hasPrefix("~")
        let pathMatches: [VPProject]
        if isPathQuery {
            let normalizedPath = Self.standardizedPath(trimmed)
            pathMatches = projects.values.filter {
                !$0.rootPath.isEmpty && Self.standardizedPath($0.rootPath) == normalizedPath
            }
        } else {
            pathMatches = projects.values.filter {
                !$0.rootPath.isEmpty && $0.rootPath == trimmed
            }
        }
        if !pathMatches.isEmpty {
            return pathMatches.count == 1 ? pathMatches[0] : nil
        }
        if isPathQuery {
            return nil
        }

        let normalizedQuery = Self.normalizedName(trimmed)

        let displayNameMatches = projects.values.filter {
            Self.normalizedName($0.displayName(in: projects)) == normalizedQuery
        }
        if !displayNameMatches.isEmpty {
            return displayNameMatches.count == 1 ? displayNameMatches[0] : nil
        }

        let nameMatches = projects.values.filter {
            Self.normalizedName($0.name) == normalizedQuery
        }
        if !nameMatches.isEmpty {
            return nameMatches.count == 1 ? nameMatches[0] : nil
        }

        let folderMatches = projects.values.filter { project in
            guard let folder = Self.pathComponents(of: project.rootPath).last else { return false }
            return Self.normalizedName(folder) == normalizedQuery
        }
        if !folderMatches.isEmpty {
            return folderMatches.count == 1 ? folderMatches[0] : nil
        }

        return nil
    }

    private static func normalizedName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func standardizedPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    private static func pathComponents(of path: String) -> [String] {
        guard !path.isEmpty else { return [] }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return standardized.split(separator: "/").map(String.init)
    }

    private static func parentPathComponents(of path: String) -> [String] {
        var components = pathComponents(of: path)
        guard !components.isEmpty else { return [] }
        components.removeLast()
        return components
    }

    private static func shortestUniqueSuffix(for target: [String], among peers: [[String]]) -> String? {
        guard !target.isEmpty else { return nil }
        for depth in 1...target.count {
            let candidate = Array(target.suffix(depth))
            let collides = peers.contains { peer in
                peer.count >= depth && Array(peer.suffix(depth)) == candidate
            }
            if !collides {
                return candidate.joined(separator: "/")
            }
        }
        return nil
    }
}
