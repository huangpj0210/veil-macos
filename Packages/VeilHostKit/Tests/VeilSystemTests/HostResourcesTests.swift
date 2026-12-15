import Foundation
import os
import Testing
@testable import VeilSystem

private final class FakePowerBackend: PowerAssertionBackend, @unchecked Sendable {
    struct State {
        var nextID: UInt32 = 1
        var acquired: [UInt32] = []
        var released: [UInt32] = []
        var active: Set<UInt32> = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func acquire(reason: String) -> UInt32? {
        state.withLock {
            let id = $0.nextID
            $0.nextID += 1
            $0.acquired.append(id)
            $0.active.insert(id)
            return id
        }
    }

    func release(_ id: UInt32) {
        state.withLock {
            $0.released.append(id)
            $0.active.remove(id)
        }
    }
}

@Suite struct HostResourcesTests {
    @Test func samplerReturnsValidHostSnapshot() {
        let snapshot = HostResourceSampler.sample()
        #expect(snapshot.activeCores >= 1)
        #expect(snapshot.memoryTotalBytes > 0)
        #expect(snapshot.diskFreeBytes > 0)
        #expect(["nominal", "fair", "serious", "critical"].contains(snapshot.thermalState))
    }

    @Test func childProcessSpawnsWithUtilityAndBackgroundQoS() async throws {
        for qos in [ProcessQoS.normal, .utility, .background] {
            let proc = try ChildProcess(
                executable: "/bin/echo",
                arguments: ["ok-\(qos.rawValue)"],
                environment: [:],
                directory: "/tmp",
                pipeStdin: false,
                qos: qos
            )
            let status = await proc.wait()
            #expect(status == 0)
        }
    }

    @Test func keepAwakeHoldsAcrossGracePeriodAndReleasesOnStop() async throws {
        let backend = FakePowerBackend()
        let controller = KeepAwakeController(backend: backend, grace: .milliseconds(80))

        await controller.setActive(true)
        #expect(await controller.isHoldingAssertion)
        #expect(backend.state.withLock { $0.active.count } == 1)

        // Deactivating starts the grace timer; reactivating within grace keeps the same assertion.
        await controller.setActive(false)
        try await Task.sleep(for: .milliseconds(25))
        await controller.setActive(true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(await controller.isHoldingAssertion)
        #expect(backend.state.withLock { $0.acquired.count } == 1)

        // Waiting past grace releases cleanly.
        await controller.setActive(false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!(await controller.isHoldingAssertion))
        #expect(backend.state.withLock { $0.active.isEmpty && $0.released.count == 1 })

        // Disabling the sleep policy also bypasses grace, without permanently stopping.
        await controller.setActive(true)
        await controller.setActive(false)
        await controller.setActive(false, allowGrace: false)
        #expect(!(await controller.isHoldingAssertion))

        // stop() releases immediately.
        await controller.setActive(true)
        #expect(await controller.isHoldingAssertion)
        await controller.stop()
        #expect(!(await controller.isHoldingAssertion))
        #expect(backend.state.withLock { $0.active.isEmpty })
    }
}
