import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
import VeilClientRuntime
import VeilSurfaces
@testable import VeilHostServices

/// DEV-01, DEV-05. Use a disposable device owned exclusively by this test.
/// No existing simulator or physical device is selected for capture.
@Suite(.serialized) struct MobileLiveTests {
    private func checkAgentControl(_ client: VPClient, host: VeilHost, viewer: String, id: String,
                                   frame: String, android: Bool) async throws {
        let list: VPProviderListResponse = try await client.call(.providerList)
        let provider = try #require(list.providers.first { $0.driver == "replay" })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = provider.id
            $0.runtimeMode = .supervised
        })
        let thread = try #require(ThreadID(validating: created.threadID))
        let caller = MobilePermission(thread: thread, instance: try #require(InstanceID(validating: provider.id)))
        let mobile = host.context.mobiles
        #expect(await mobile.accessible(caller).isEmpty)
        func control(_ op: VPMobileOperation) async throws {
            let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
                $0.id = id; $0.viewer = viewer; $0.operation = op; $0.frameID = frame; $0.threadID = created.threadID
            })
        }
        try await control(.grant)
        #expect(await mobile.accessible(caller).count == 1)
        #expect(await mobile.accessible(.init(thread: thread, instance: .make())).isEmpty)
        let (token, screenshot) = try await mobile.agentCall(caller, id: id, tool: "veil_device_screenshot", arguments: [:])
        #expect(screenshot.image?.isEmpty == false)
        if android {
            let frameID = try #require(screenshot.json["frame_id"]?.string)
            _ = try await mobile.agentCall(caller, id: id, tool: "veil_device_input",
                                           arguments: ["frame_id": JSON(frameID), "action": "home"])
            let (_, nodes) = try await mobile.agentCall(caller, id: id, tool: "veil_device_snapshot", arguments: [:])
            #expect(nodes.json["untrusted_nodes"]?.array != nil)
        }
        try await control(.takeover)
        #expect(!(await mobile.current(id: id, token: token, caller: caller)))
        await #expect(throws: DomainError.self) {
            _ = try await mobile.agentCall(caller, id: id, tool: "veil_device_screenshot", arguments: [:])
        }
    }

    /// Only the AVD created under a caller-provided temporary SDK home is eligible.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_AVD_LIVE"] == "1"))
    func isolatedAndroidCaptureAndGesture() async throws {
        let env = ProcessInfo.processInfo.environment
        let name = try #require(env["VEIL_TEST_AVD"])
        try #require(name.hasPrefix("Veil_Test_") && UUID(uuidString: String(name.dropFirst(10))) != nil)
        try #require(env["ANDROID_AVD_HOME"]?.contains("veil-avd-test-") == true)
        let f = Fixture()
        defer { try? FileManager.default.removeItem(atPath: f.directory) }
        let host = try await f.start()
        do {
            let client = try await f.client()
            defer { client.close() }
            let viewer = UUID().uuidString
            func perform(_ op: VPMobileOperation, device: String, frame: String = "", argument: String = "") async throws {
                let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
                    $0.id = device; $0.viewer = viewer; $0.operation = op; $0.frameID = frame; $0.argument = argument
                    $0.x = 150; $0.y = 250; $0.endX = 150; $0.endY = 120; $0.durationMs = 150
                })
            }
            func targets() async throws -> [VPMobileDevice] {
                let list: VPMobileInventory = try await client.call(.mobileList)
                return list.devices.filter { $0.name == name }
            }
            let initial = try #require(try await targets().first { $0.kind == .avd && !$0.owned })
            try await perform(.boot, device: initial.id)
            var found: VPMobileDevice?
            for _ in 0..<60 {
                try await Task.sleep(for: .seconds(2))
                let rows = try await targets()
                found = rows.first { $0.kind == .emulator && $0.state == "ready" && $0.owned }
                if found != nil { break }
                if !rows.contains(where: \.owned) { break }
            }
            let device = try #require(found)
            let image: VPMobileFrame = try await client.call(.mobilePreview, VPMobileWatch.with {
                $0.id = device.id; $0.viewer = viewer
            })
            try #require(image.width > 0 && image.height > 0 && image.controller)
            try await perform(.rotation, device: device.id, frame: image.frameID, argument: "0")
            try await perform(.rotation, device: device.id, frame: image.frameID, argument: "free")
            try await perform(.fontSize, device: device.id, frame: image.frameID, argument: "normal")
            try await perform(.home, device: device.id, frame: image.frameID)
            try await perform(.swipe, device: device.id, frame: image.frameID)
            try await checkAgentControl(client, host: host, viewer: viewer, id: device.id, frame: image.frameID, android: true)
            try await perform(.shutdown, device: device.id)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_SIM_LIVE"] == "1"))
    func publicSimulatorPreviewAndOwnedShutdown() async throws {
        let env = ProcessInfo.processInfo.environment
        let name = "Veil-Test-" + UUID().uuidString
        let create = try await CommandRunner.run("/usr/bin/xcrun", [
            "simctl", "create", name, "com.apple.CoreSimulator.SimDeviceType.iPhone-16",
            "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
        ], environment: env)
        let id = try #require(UUID(uuidString: create.trimmedStdout)).uuidString
        let f = Fixture()
        defer { try? FileManager.default.removeItem(atPath: f.directory) }
        func removeFixture() async {
            _ = try? await CommandRunner.run("/usr/bin/xcrun", ["simctl", "delete", id], environment: env)
        }
        do {
            let host = try await f.start()
            do {
                let client = try await f.client()
                defer { client.close() }
                func target() async throws -> VPMobileDevice {
                    let list: VPMobileInventory = try await client.call(.mobileList)
                    return try #require(list.devices.first { $0.kind == .simulator && $0.name == name })
                }
                let initial = try await target()
                try #require(initial.state == "stopped" && !initial.owned)
                let viewer = UUID().uuidString
                func perform(_ op: VPMobileOperation, frame: String = "", argument: String = "") async throws {
                    let _: VPEmpty = try await client.call(.mobileAction, VPMobileAction.with {
                        $0.id = initial.id; $0.viewer = viewer; $0.operation = op; $0.frameID = frame; $0.argument = argument
                    })
                }
                try await perform(.boot)
                let boot = try await CommandRunner.run("/usr/bin/xcrun", ["simctl", "bootstatus", id],
                                                       environment: env, timeout: .seconds(120))
                try #require(boot.succeeded)
                let ready = try await target()
                try #require(ready.id == initial.id && ready.state == "ready" && ready.owned)
                let image: VPMobileFrame = try await client.call(.mobilePreview, VPMobileWatch.with {
                    $0.id = initial.id; $0.viewer = viewer
                })
                #expect(image.width > 0 && image.height > 0 && image.controller && !image.png.isEmpty)
                try await perform(.appearanceDark, frame: image.frameID)
                try await perform(.fontSize, frame: image.frameID, argument: "large")
                try await perform(.setLocation, frame: image.frameID, argument: "25.04,121.56")
                try await perform(.clearLocation, frame: image.frameID)
                try await checkAgentControl(client, host: host, viewer: viewer, id: initial.id, frame: image.frameID, android: false)
                try await perform(.shutdown)
                #expect(try await target().state == "stopped")
            } catch {
                await host.shutdown()
                throw error
            }
            await host.shutdown()
        } catch {
            await removeFixture()
            throw error
        }
        await removeFixture()
    }
}
