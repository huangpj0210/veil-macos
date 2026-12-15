import Foundation
import VeilProtocol

/// One per window (WS-11, MAC-01). Restoring a panel claims its draft so
/// a delayed save or cleanup in the previous panel cannot erase a newer edit.
@MainActor
public final class FileEditDraftStore {
    public struct Snapshot {
        public let path: String
        public let file: VPFileReadResponse
        public let draft: String
        public let isEditing: Bool
        public let svgSourceMode: Bool

        public init(path: String, file: VPFileReadResponse, draft: String, isEditing: Bool, svgSourceMode: Bool) {
            self.path = path
            self.file = file
            self.draft = draft
            self.isEditing = isEditing
            self.svgSourceMode = svgSourceMode
        }
    }

    private struct Entry {
        var owner: UUID
        var snapshot: Snapshot
    }

    private var drafts: [String: [Entry]] = [:]

    public init() {}

    public func claim(threadID: String, path: String? = nil, owner: UUID) -> Snapshot? {
        guard var entries = drafts[threadID],
              let index = entries.lastIndex(where: { path == nil || $0.snapshot.path == path }) else { return nil }
        var entry = entries.remove(at: index)
        entry.owner = owner
        entries.append(entry)
        drafts[threadID] = entries
        return entry.snapshot
    }

    public func park(threadID: String, owner: UUID, snapshot: Snapshot) {
        var entries = drafts[threadID] ?? []
        if let index = entries.firstIndex(where: { $0.snapshot.path == snapshot.path }) {
            guard entries[index].owner == owner else { return }
            entries.remove(at: index)
        }
        entries.append(Entry(owner: owner, snapshot: snapshot))
        drafts[threadID] = entries
    }

    public func clear(threadID: String, path: String, owner: UUID) {
        drafts[threadID]?.removeAll { $0.snapshot.path == path && $0.owner == owner }
        if drafts[threadID]?.isEmpty == true { drafts[threadID] = nil }
    }
}
