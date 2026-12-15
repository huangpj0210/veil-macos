import Foundation
import os
import SQLite3
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

private final class DummyPooledServer: PooledServer, @unchecked Sendable {
    private let closed = OSAllocatedUnfairLock(initialState: false)
    var isClosed: Bool { closed.withLock { $0 } }
    func scheduleIdleShutdownIfEmpty() {}
    func shutdownNow() async { closed.withLock { $0 = true } }
}

@Suite struct Batch4AuditRegressionTests {
    @Test func appServerPoolRetriesAFailedLaunchWithTheSameKey() async throws {
        let pool = AppServerPool<DummyPooledServer>()
        let instance = InstanceID.make()
        await #expect(throws: CancellationError.self) {
            _ = try await pool.server(instance: instance, stamp: "s", revision: 1, workspace: "/w") {
                throw CancellationError()
            }
        }
        let server = try await pool.server(instance: instance, stamp: "s", revision: 1, workspace: "/w") {
            DummyPooledServer()
        }
        #expect(!server.isClosed)
        await pool.close(instance: instance)
    }

    @Test func openCodeMappingSniffsImageHeaderLargerThanTwelveBytes() throws {
        let dir = NSTemporaryDirectory() + "veil-batch4-mime-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let file = dir + "/photo.jpg"
        // PNG magic header + 256 bytes of payload (larger than the 12-byte sniff limit).
        var pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        pngData.append(Data(repeating: 0xAB, count: 256))
        try pngData.write(to: URL(fileURLWithPath: file))

        let attachment = AttachmentRef(blobID: "att-1", fileName: "photo.jpg", mediaType: "image/jpeg", byteSize: UInt64(pngData.count), path: file)
        let (_, parts) = OpenCodeMapping.promptPayloadParts(from: [TurnInput(itemID: ItemID.make(), text: "see image", attachments: [attachment])])
        let filePart = try #require(parts.first(where: { $0["type"] == "file" }))
        #expect(filePart["mime"]?.string == "image/png")
    }

    @Test func appServerPoolSiblingSurvivesFirstCallerCancellation() async throws {
        let pool = AppServerPool<DummyPooledServer>()
        let instance = InstanceID.make()
        let launched = OSAllocatedUnfairLock(initialState: 0)

        let firstLaunchStarted = AsyncStream<Void>.makeStream()
        let releaseFirstLaunch = AsyncStream<Void>.makeStream()
        let t1 = Task<DummyPooledServer, any Error> {
            try await pool.server(instance: instance, stamp: "s", revision: 1, workspace: "/w") {
                launched.withLock { $0 += 1 }
                firstLaunchStarted.continuation.yield(())
                firstLaunchStarted.continuation.finish()
                for await _ in releaseFirstLaunch.stream { break }
                return DummyPooledServer()
            }
        }
        for await _ in firstLaunchStarted.stream { break }
        let t2 = Task<DummyPooledServer, any Error> {
            try await pool.server(instance: instance, stamp: "s", revision: 1, workspace: "/w") {
                launched.withLock { $0 += 1 }
                return DummyPooledServer()
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        t1.cancel()
        releaseFirstLaunch.continuation.yield(())
        releaseFirstLaunch.continuation.finish()

        let result2 = try await t2.value
        #expect(!result2.isClosed)
        #expect(launched.withLock { $0 } == 1)
        do {
            _ = try await t1.value
            Issue.record("expected cancelled t1 to throw")
        } catch {
            #expect(error is CancellationError)
        }
        await pool.close(instance: instance)
    }

    @Test func claudeElicitationTypedEncodingAndReadOAuthFailsClosed() throws {
        let props: [String: JSONValue] = [
            "flag": ["type": "boolean"],
            "count": ["type": "integer"],
            "ratio": ["type": "number"],
            "tags": ["type": "array", "items": ["type": "integer"]],
        ]
        #expect(ClaudeMapping.encodedElicitationValue(["true"], schema: props["flag"]) == .bool(true))
        #expect(ClaudeMapping.encodedElicitationValue(["42"], schema: props["count"]) == .int(42))
        #expect(ClaudeMapping.encodedElicitationValue(["0.5"], schema: props["ratio"]) == .double(0.5))
        #expect(ClaudeMapping.encodedElicitationValue(["1", "2"], schema: props["tags"]) == .array([.int(1), .int(2)]))

        let root = NSTemporaryDirectory() + "veil-batch4-claude-oauth-" + UUID().uuidString
        let home = root + "/home"
        let outside = root + "/outside"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        try #"{"oauthAccount":{"emailAddress":"leak@example.com"}}"#.write(toFile: home + "/.claude.json", atomically: true, encoding: .utf8)
        let escapingEnv = [
            "HOME": home,
            "VEIL_AGENT_INSTANCE": "inst-1",
            "CLAUDE_CONFIG_DIR": outside,
        ]
        #expect(ClaudeDriver.readOAuthAccount(environment: escapingEnv) == nil)
    }

    @Test func kiroReadAuthStateOpensDirectlyAndRejectsSymlinks() throws {
        let dir = NSTemporaryDirectory() + "veil-batch4-kiro-db-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let dbPath = dir + "/data.sqlite3"
        var db: OpaquePointer?
        #expect(sqlite3_open(dbPath, &db) == SQLITE_OK)
        let opened = try #require(db)
        defer { sqlite3_close(opened) }
        #expect(sqlite3_exec(opened, "CREATE TABLE auth_kv (key TEXT PRIMARY KEY, value TEXT);", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(opened, #"INSERT INTO auth_kv VALUES ('kirocli:social:token', '{"access_token":"tok-1","region":"us-west-2"}');"#, nil, nil, nil) == SQLITE_OK)

        let auth = try #require(try KiroAccountUsage.readAuthState(at: URL(fileURLWithPath: dbPath)))
        #expect(auth.tokenJSON["access_token"]?.string == "tok-1")
        #expect(auth.region == "us-west-2")

        let symPath = dir + "/sym.sqlite3"
        try FileManager.default.createSymbolicLink(atPath: symPath, withDestinationPath: dbPath)
        #expect(throws: ProviderFailure.self) {
            _ = try KiroAccountUsage.readAuthState(at: URL(fileURLWithPath: symPath))
        }
    }

    @Test func codexChildrenReplaysEarlyNotificationsBeforeTerminalStatus() {
        var tracker = CodexChildren()
        let itemID = "col-1"
        _ = tracker.notification("item/completed", params: [
            "item": ["type": "agentMessage", "text": "Early child final answer"],
        ], receiver: "agent-1")

        let changes = tracker.collaboration([
            "id": .string(itemID),
            "tool": "spawnAgent",
            "receiverThreadIds": ["agent-1"],
            "agentsStates": ["agent-1": ["status": "completed"]],
            "status": "completed",
        ], turn: "turn-1", completed: true)
        #expect(changes.count == 1)
        #expect(changes[0].child.status == .completed)
        #expect(changes[0].child.result == "Early child final answer")
    }
}
