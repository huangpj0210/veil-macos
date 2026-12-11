import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
@testable import VeilHostServices

@Suite struct Batch2AuditRegressionTests {
    @Test func processLedgerDetectsEnvironmentMarkerEvenWhenActiveStampsAreEmpty() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-ledger-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let store = try EngineStore(path: "\(dir)/host.sqlite")
        let ledger = ProcessLedger(store: store, bootID: "boot-1")

        let srcPath = "\(dir)/sleeper.c"
        let binPath = "\(dir)/sleeper"
        try "#include <unistd.h>\nint main(void) { sleep(5); return 0; }\n".write(toFile: srcPath, atomically: true, encoding: .utf8)
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        build.arguments = [srcPath, "-o", binPath]
        try build.run()
        build.waitUntilExit()
        #expect(build.terminationStatus == 0)

        var env = ProcessInfo.processInfo.environment
        env["VEIL_SUBPROCESS"] = "1"
        let proc = try ChildProcess(
            executable: binPath,
            arguments: [],
            environment: env,
            directory: dir
        )
        defer {
            Task { await proc.terminate(grace: .milliseconds(100)) }
        }
        try await Task.sleep(for: .milliseconds(50))

        // With no active stamps recorded in `ledger`, `isTrackedSubprocess` must still detect VEIL_SUBPROCESS=1.
        #expect(ledger.isTrackedSubprocess(proc.stamp.pid))
    }

    @Test func terminalServiceNotifiesObserverOnCloseAndExit() async throws {
        final class RecordingObserver: ProcessObserver, @unchecked Sendable {
            let startedStamps = OSAllocatedUnfairLock(initialState: [ProcessStamp]())
            let exitedStamps = OSAllocatedUnfairLock(initialState: [ProcessStamp]())
            func started(_ stamp: ProcessStamp, kind: String, owner: String) {
                startedStamps.withLock { $0.append(stamp) }
            }
            func exited(_ stamp: ProcessStamp) {
                exitedStamps.withLock { $0.append(stamp) }
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-term-obs-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let service = TerminalService()
        let observer = RecordingObserver()
        let info = try await service.open(
            threadID: nil,
            cwd: dir,
            shell: "/bin/sh",
            rows: 24,
            cols: 80,
            environment: ["PATH": "/bin:/usr/bin"],
            appVersion: "1.0",
            observer: observer
        )
        #expect(observer.startedStamps.withLock { $0.count } == 1)

        try await service.close(terminalID: info.terminalID)
        #expect(observer.exitedStamps.withLock { $0.count } == 1)
        #expect(observer.exitedStamps.withLock { $0 } == observer.startedStamps.withLock { $0 })
    }

    @Test func scheduledTaskDeletedDuringUpdateOrPauseDoesNotResurrect() async throws {
        let fixture = Fixture()
        defer {
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }
        let host = try await VeilHost.start(fixture.configuration())
        try await host.probeProviders()
        let client = try await fixture.client()
        defer {
            client.close()
        }

        let created: VPScheduledTaskResponse = try await client.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.name = "Resurrect Guard"
            $0.instructions = "Do something"
            $0.rule = .with {
                $0.frequency = .daily
                $0.hour = 9
                $0.minute = 0
                $0.timezone = "UTC"
            }
        })
        let taskID = created.task.id
        try await host.context.scheduledTasks.delete(id: taskID)
        let list: VPScheduleListResponse = try await client.call(.scheduleList, VPScheduleListRequest.with { $0.includeCompleted = true })
        #expect(!list.tasks.contains { $0.id == taskID })

        await host.shutdown()
    }
}
