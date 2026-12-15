import Foundation
import Testing
@testable import VeilEngine

@Suite struct ThreadPagingTests {
    private func thread(_ index: Int, updated: Date) -> ThreadRecord {
        ThreadRecord(id: .make(), lifecycle: .active, pinned: false, workMode: .direct, workspaceMode: .scratch, workspace: .preparing,
                     selection: ModelSelection(instance: .make()), runtimeMode: .supervised,
                     createdAt: updated, updatedAt: updated.addingTimeInterval(Double(index)))
    }

    @Test func pagesNeitherRepeatNorSkipWhenTheListChangesBetweenPages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("veil-paging-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let records = (0..<5).map { thread($0, updated: base) }
        try store.pool.write { db in for record in records { try EngineStore.project(.thread(record), into: db) } }

        let first = try store.threads(group: nil, projectID: nil, limit: 2)
        #expect(first.map(\.id) == [records[4].id, records[3].id])
        // The oldest thread becomes the newest between pages; an offset would now repeat records[3].
        var bumped = records[0]
        bumped.updatedAt = base.addingTimeInterval(100)
        try store.pool.write { db in try EngineStore.project(.thread(bumped), into: db) }

        let cursor = try #require(first.last.map(EngineStore.ThreadCursor.init(after:)))
        let token = try #require(EngineStore.ThreadCursor(token: cursor.token))
        #expect(token == cursor)
        let rest = try store.threads(group: nil, projectID: nil, limit: 10, after: token)
        #expect(rest.map(\.id) == [records[2].id, records[1].id])
        #expect(EngineStore.ThreadCursor(token: "not-a-token") == nil)
    }
}
