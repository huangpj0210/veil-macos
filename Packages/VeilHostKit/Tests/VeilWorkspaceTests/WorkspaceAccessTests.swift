import Darwin
import Foundation
import Testing
@testable import VeilWorkspace

@Suite struct WorkspaceAccessTests {
    @Test func accessibleAndMissingFoldersAreDistinguished() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await WorkspaceAccess.check(directory.path) == .allowed)
        #expect(await WorkspaceAccess.check(directory.appendingPathComponent("missing").path) == .missing)
    }

    @Test func deniedFoldersAndSlowPermissionChecksReturnAnActionableResult() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            _ = chmod(directory.path, 0o700)
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(chmod(directory.path, 0o000) == 0)
        #expect(await WorkspaceAccess.check(directory.path) == .denied)
        #expect(chmod(directory.path, 0o700) == 0)
        let script = directory.appendingPathComponent("slow")
        try "#!/bin/sh\nsleep 10\n".write(to: script, atomically: true, encoding: .utf8)
        #expect(chmod(script.path, 0o700) == 0)
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await WorkspaceAccess.check(directory.path, timeout: .milliseconds(100), executable: script.path) == .timedOut)
        #expect(start.duration(to: clock.now) < .seconds(3))
    }
}
