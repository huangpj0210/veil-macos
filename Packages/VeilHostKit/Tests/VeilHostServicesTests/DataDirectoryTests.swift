import Foundation
import GRDB
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilHostServices

@Suite struct DataDirectoryTests {
    private func makeRoot() throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("veil-data-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ root: String, _ entry: String) throws -> String {
        let path = (root as NSString).appendingPathComponent(entry)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func attach(_ path: String, data: DataDirectory) throws -> [AttachmentRef] {
        try Blobs(root: data.path(DataDirectory.blobs)).resolve([VPAttachment.with { $0.path = path }], dataDirectory: data)
    }

    @Test func hostStateUnderTheDataDirectoryIsNeverAttachable() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let data = DataDirectory(root)
        // Named entries and anything added later are refused alike: default deny.
        for entry in [DataDirectory.database, DataDirectory.webhookSecret, DataDirectory.waitJobs, "\(DataDirectory.agents)/ins_1/home/auth.json",
                      "\(DataDirectory.browserProfiles)/default/Cookies", "\(DataDirectory.database)-wal", "future-state.sqlite"] {
            let path = try write(root, entry)
            #expect(throws: DomainError.self) { try attach(path, data: data) }
        }
    }

    @Test func aRunningHostKeepsAllStateInOneDatabase() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        let entries = try FileManager.default.contentsOfDirectory(atPath: fixture.directory)
        #expect(entries.filter { $0.hasSuffix(".sqlite") } == [DataDirectory.database])
        let tables = try await host.context.store.database.read { db in
            try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        for table in ["thread", "task", "share", "scheduled_task", "team_member", "team_chat"] {
            #expect(tables.contains(table), "\(table)")
        }
    }

    @Test func downloadsAndFilesOutsideTheDataDirectoryAreAttachable() throws {
        let root = try makeRoot()
        let outside = try makeRoot()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: outside)
        }
        let data = DataDirectory(root)
        let download = try write(root, "\(DataDirectory.downloads)/thread-thr_1/report.pdf")
        let elsewhere = try write(outside, "notes.txt")
        #expect(try attach(download, data: data).count == 1)
        #expect(try attach(elsewhere, data: data).count == 1)
    }
}
