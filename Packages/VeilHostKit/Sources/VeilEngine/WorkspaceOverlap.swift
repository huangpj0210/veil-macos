import Foundation

public struct WorkspaceOverlap: Codable, Equatable, Sendable {
    public var peer: ThreadID
    public var paths: Int
    public var example: String
    public var peerFirst: Bool
}

extension DecisionContext {
    /// WS-10. Index files first so unrelated threads cost no pairwise scan.
    /// Prefer the narrower patch, breaking ties deterministically by creation.
    mutating func updateOverlaps(_ project: ProjectID) {
        let rows = state.threads.values.filter { $0.projectID == project }.sorted {
            ($0.checkpointPaths?.count ?? 0, $0.createdAt, $0.id) < ($1.checkpointPaths?.count ?? 0, $1.createdAt, $1.id)
        }
        var owners: [String: [Int]] = [:]
        for (index, row) in rows.enumerated() where row.lifecycle == .active {
            for path in row.checkpointPaths ?? [] { owners[path, default: []].append(index) }
        }
        for (index, row) in rows.enumerated() {
            var peers: [Int: WorkspaceOverlap] = [:]
            if row.lifecycle == .active {
                for path in row.checkpointPaths ?? [] {
                    for peer in owners[path] ?? [] where index != peer {
                        if peers[peer] == nil {
                            peers[peer] = WorkspaceOverlap(peer: rows[peer].id, paths: 0, example: path, peerFirst: peer < index)
                        }
                        peers[peer]?.paths += 1
                    }
                }
            }
            let values = peers.keys.sorted().prefix(16).compactMap { peers[$0] }
            if (row.workspaceOverlaps ?? []) != values {
                var changed = row
                changed.workspaceOverlaps = values.isEmpty ? nil : values
                put(changed, bump: false)
            }
        }
    }
}
