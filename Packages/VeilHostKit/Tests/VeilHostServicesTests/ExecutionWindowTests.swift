import Foundation
import Testing
@testable import VeilHostServices

@Suite struct ExecutionWindowTests {
    @Test func heavyWindowCapsConcurrencyAndRejectsNonWaitingWhenBusy() async throws {
        let coordinator = ExecutionWindowCoordinator(maxHeavySlots: 1)

        let first = Task {
            await coordinator.run(
                kind: .heavy,
                command: "sleep 0.25 && echo first",
                cwd: "/tmp",
                environment: ProcessInfo.processInfo.environment,
                label: "build-1",
                threadID: "thr_1",
                wait: true
            )
        }

        // Wait until first is running.
        for _ in 0..<40 {
            let snap = await coordinator.status()
            if !snap.activeHeavy.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Non-waiting heavy call immediately returns busy (exit 75).
        let busyOutcome = await coordinator.run(
            kind: .heavy,
            command: "echo should-not-run",
            cwd: "/tmp",
            environment: ProcessInfo.processInfo.environment,
            label: "build-2",
            threadID: "thr_2",
            wait: false
        )
        #expect(busyOutcome.busy)
        #expect(busyOutcome.exitCode == 75)

        // Waiting heavy call queues and succeeds after first finishes.
        let queuedOutcome = await coordinator.run(
            kind: .heavy,
            command: "echo second",
            cwd: "/tmp",
            environment: ProcessInfo.processInfo.environment,
            label: "build-3",
            threadID: "thr_3",
            wait: true
        )
        let firstOutcome = await first.value
        #expect(!firstOutcome.busy && firstOutcome.exitCode == 0)
        #expect(firstOutcome.output.contains("first"))
        #expect(!queuedOutcome.busy && queuedOutcome.exitCode == 0)
        #expect(queuedOutcome.output.contains("second"))
    }

    @Test func quietWindowDrainsHeavyBeforeRunningExclusively() async throws {
        let coordinator = ExecutionWindowCoordinator(maxHeavySlots: 2)
        let orderFile = FileManager.default.temporaryDirectory.appendingPathComponent("veil-win-\(UUID().uuidString.prefix(8)).txt").path
        defer { try? FileManager.default.removeItem(atPath: orderFile) }

        let heavy = Task {
            await coordinator.run(
                kind: .heavy,
                command: "sleep 0.2 && echo heavy >> '\(orderFile)'",
                cwd: "/tmp",
                environment: ProcessInfo.processInfo.environment,
                label: "heavy",
                threadID: "thr_h",
                wait: true
            )
        }
        for _ in 0..<40 {
            if !(await coordinator.status().activeHeavy.isEmpty) { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let quiet = Task {
            await coordinator.run(
                kind: .quiet,
                command: "echo quiet >> '\(orderFile)'",
                cwd: "/tmp",
                environment: ProcessInfo.processInfo.environment,
                label: "bench",
                threadID: "thr_q",
                wait: true
            )
        }

        let heavyResult = await heavy.value
        let quietResult = await quiet.value
        #expect(heavyResult.exitCode == 0)
        #expect(quietResult.exitCode == 0)
        let lines = try String(contentsOfFile: orderFile, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        #expect(lines == ["heavy", "quiet"])
    }
}
