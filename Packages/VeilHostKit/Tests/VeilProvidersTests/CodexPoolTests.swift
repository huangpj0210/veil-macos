import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

/// ONB-06: servers are keyed by instance and the executable's stamp, so an
/// updated CLI serves new sessions from the new binary while sessions on the
/// old one finish undisturbed.
@Suite(.serialized) struct CodexPoolTests {
    /// A python executable speaking just enough newline-delimited JSON-RPC to
    /// survive initialize: every request gets an empty result.
    private func makeFakeCodex(at path: String) throws {
        let script = """
        #!/usr/bin/env python3
        import sys, json
        if len(sys.argv) > 1 and sys.argv[1] == "app-server":
            for line in sys.stdin:
                line = line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except Exception:
                    continue
                if "id" in msg and "method" in msg:
                    sys.stdout.write(json.dumps({"id": msg["id"], "result": {}}) + "\\n")
                    sys.stdout.flush()
        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private func request(_ executable: String, instance: String = "pin_x") -> SessionRequest {
        SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: InstanceID(instance),
                       workspacePath: "/tmp", selection: ModelSelection(instance: InstanceID(instance)), runtimeMode: .supervised,
                       environment: ["PATH": "/usr/bin:/bin"], executablePath: executable)
    }

    @Test func anUpdateInPlaceSpawnsAFreshServerWhileTheOldOneLivesOn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pool-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let executable = "\(directory)/codex"
        try makeFakeCodex(at: executable)
        let pool = CodexServerPool()

        let first = try await pool.server(for: request(executable))
        // An untouched binary keeps serving the same connection.
        let same = try await pool.server(for: request(executable))
        #expect(same === first)

        var updated = request(executable)
        updated.environmentRevision = 1
        let reconfigured = try await pool.server(for: updated)
        #expect(reconfigured !== first)
        #expect(try await pool.server(for: updated) === reconfigured)
        #expect(!first.isClosed)

        // The update replaces the binary in place: the stamp changes and the
        // next session gets a server running the new one.
        try makeFakeCodex(at: executable)
        let fresh = try await pool.server(for: request(executable))
        #expect(fresh !== first)
        // The old server is left alone: its sessions finish on the old version.
        #expect(!first.isClosed)
    }

    @Test func instancesNeverShareServers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pool-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let executable = "\(directory)/codex"
        try makeFakeCodex(at: executable)
        let pool = CodexServerPool()
        let one = try await pool.server(for: request(executable, instance: "pin_one"))
        let other = try await pool.server(for: request(executable, instance: "pin_two"))
        #expect(one !== other)
        #expect(try await pool.server(for: request(executable, instance: "pin_one")) === one)
    }

    @Test func closeInstanceClosesOnlyMatchingInstanceServers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-pool-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let executable = "\(directory)/codex"
        try makeFakeCodex(at: executable)
        let pool = CodexServerPool()
        let first = try await pool.server(for: request(executable, instance: "pin_one"))
        let second = try await pool.server(for: request(executable, instance: "pin_two"))
        #expect(!first.isClosed)
        #expect(!second.isClosed)

        await pool.close(instance: InstanceID("pin_one"))
        #expect(first.isClosed)
        #expect(!second.isClosed)

        let reopened = try await pool.server(for: request(executable, instance: "pin_one"))
        #expect(reopened !== first)
        #expect(!reopened.isClosed)
        #expect(try await pool.server(for: request(executable, instance: "pin_two")) === second)

        await pool.close(instance: InstanceID("pin_one"))
        await pool.close(instance: InstanceID("pin_two"))
    }
}
