import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilSurfaces
@testable import VeilHostServices

@Suite struct MobileTests {
    @Test func simulatorToolsRejectUnsafeOrPhysicalTargets() throws {
        var sim = MobileTarget(kind: .simulator, name: "Test", address: "ID", state: "ready")
        let avd = MobileTarget(kind: .emulator, name: "AVD", address: "emulator-5554", state: "ready", transport: "2")
        let physical = MobileTarget(kind: .android, name: "Phone", address: "phone", state: "ready")
        func args(_ target: MobileTarget, _ op: VPMobileOperation, _ value: String,
                  bundle: String = "com.example.test", service: String = "photos") throws -> [String] {
            let input = VPMobileAction.with {
                $0.operation = op; $0.argument = value; $0.bundleID = bundle; $0.permissionService = service
            }
            return try MobileCommands.arguments(input, target: target, width: 600, height: 900)
        }
        #expect(try args(sim, .fontSize, "normal").last == "large")
        #expect(try args(sim, .setLocation, "25, 121").last == "25.0,121.0")
        for value in ["nan,0", "-91,2", "0,-200", "3,4,5", "0,0;exit"] {
            #expect(throws: DomainError.self) { try args(sim, .setLocation, value) }
        }
        #expect(throws: DomainError.self) { try args(sim, .appPermission, "grant") }
        sim.info.owned = true
        #expect(try args(sim, .appPermission, "reset").last == "com.example.test")
        #expect(throws: DomainError.self) { try args(sim, .appPermission, "grant", service: "all") }
        #expect(throws: DomainError.self) { try args(sim, .appPermission, "reset", bundle: "") }
        #expect(throws: DomainError.self) { try args(sim, .testPush, #"{"aps":{},"Simulator Target Bundle":"other"}"#) }
        #expect(throws: DomainError.self) { try args(sim, .testPush, "[]") }
        let push = try args(sim, .testPush, #"{"aps":{"alert":"sample"}}"#)
        #expect(push == ["simctl", "push", "ID", "com.example.test", "-"])
        #expect(try args(avd, .rotation, "1") == ["-t", "2", "shell", "wm", "user-rotation", "lock", "1"])
        #expect(try args(avd, .network, "wifiOff").last == "disable")
        #expect(throws: DomainError.self) { try args(avd, .rotation, "0;exit") }
        #expect(throws: DomainError.self) { try args(avd, .network, "wifi enable") }
        #expect(throws: DomainError.self) { try args(physical, .fontSize, "large") }
        #expect(throws: DomainError.self) { try args(physical, .rotation, "1") }
        #expect(throws: DomainError.self) { try args(physical, .network, "dataOff") }
    }

    @Test func filtersUnavailableSimulatorsAndDoesNotLeakIdentifiers() throws {
        let id = UUID().uuidString
        let valid: [String: Any] = ["name": "iPad", "udid": id, "isAvailable": true, "state": "Booted"]
        let disabled = valid.merging(["isAvailable": false]) { _, new in new }
        let payload = try JSONSerialization.data(withJSONObject: ["devices": [
            "com.apple.CoreSimulator.SimRuntime.iOS-26-3": [valid, disabled],
            "com.apple.CoreSimulator.SimRuntime.tvOS-27-0": [valid]
        ]])
        let rows = try #require(MobileInventory.simulators(payload))
        #expect(rows.count == 1 && rows[0].info.state == "ready" && rows[0].info.version == "26.3")
        #expect(try !rows[0].info.jsonString().contains(id))
        let phone: [String: Any] = ["identifier": id, "properties": [
            "hardware": ["reality": "physical", "platform": "iOS"],
            "connection": ["state": "connected", "pairingState": "paired"],
            "state": ["name": "Phone", "developerModeStatus": "disabled", "locked": true],
            "software": ["osVersionNumber": "26.3"]
        ] as [String: Any]]
        let data = try JSONSerialization.data(withJSONObject: ["result": ["devices": [phone, ["identifier": id]]]])
        let phones = try #require(MobileInventory.phones(data))
        #expect(phones.count == 1 && phones[0].info.state == "unavailable")
        #expect(phones[0].info.issues == ["developer", "locked"])
    }

    @Test func transportAndCommandsStayWithinViewerCapabilities() throws {
        let rows = MobileInventory.android("""
        List of devices attached
        emulator-5554 device product:sdk model:Test_AVD transport_id:12
        SERIAL unauthorized transport_id:15
        -a device
        """)
        #expect(rows.count == 2 && rows[0].adbSelector == ["-t", "12"] && rows[0].info.kind == .emulator)
        #expect(rows[1].info.kind == .android && rows[1].info.issues == ["unauthorized"])
        #expect(MobileInventory.virtualDevices("a\n../outside\n-args\nbad name\n").map(\.address) == ["a"])
        func args(_ operation: VPMobileOperation, _ text: String, _ index: Int = 0) throws -> [String] {
            let request = VPMobileAction.with { $0.operation = operation; $0.argument = text; $0.x = 600 }
            return try MobileCommands.arguments(request, target: rows[index], width: 600, height: 800)
        }
        #expect(try args(.text, "A B").last == "A%sB")
        #expect(try args(.openURL, "http://localhost:8080/?a=1&b=2").last == "'http://localhost:8080/?a=1&b=2'")
        #expect(throws: DomainError.self) { try args(.launch, "app.example;exit") }
        #expect(throws: DomainError.self) { try args(.text, "$(echo)") }
        #expect(throws: DomainError.self) { try args(.openURL, "https://test/?q='bad") }
        #expect(throws: DomainError.self) { try args(.openURL, "file:///test") }
        #expect(throws: DomainError.self) { try args(.tap, "") }
        #expect(throws: DomainError.self) { try args(.appearanceDark, "", 1) }
        #expect(throws: DomainError.self) { try args(.install, "/test.apk", 1) }
        #expect(throws: DomainError.self) { try args(.shutdown, "", 1) }
    }

    @Test func capturesAreBinaryAndControllerExpiresOrChangesOnRotation() async throws {
        let bytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
        let output = try await CommandRunner.runBytes("/bin/cat", [], environment: [:], standardInput: bytes)
        #expect(output.stdout == bytes)
        #expect(throws: DomainError.self) { try MobileFrames.decode(Data("bad".utf8)) }
        var frame = try MobileFrames.decode(output.stdout)
        #expect(frame.width == 1 && frame.height == 1)
        let now = ContinuousClock.now
        let first = MobileLease.claim(nil, viewer: "A", image: &frame, now: now)
        let action = VPMobileAction.with { $0.viewer = "A"; $0.frameID = frame.frameID }
        #expect(frame.controller && first.authorizes(action, now: now))
        let watch = MobileLease.claim(first, viewer: "B", image: &frame, now: now)
        #expect(watch.viewer == "A" && !frame.controller && frame.frameID.isEmpty)
        frame.width = 2
        let rotate = MobileLease.claim(first, viewer: "A", image: &frame, now: now)
        #expect(!rotate.authorizes(action, now: now))
        #expect(!first.authorizes(action, now: now + .seconds(13)))
        let second = MobileLease.claim(first, viewer: "B", image: &frame, now: now + .seconds(13))
        #expect(second.viewer == "B" && frame.controller && !second.authorizes(action, now: now))
    }

    @Test func hierarchyExcludesPasswordTreesAndUnsupportedDeviceOperations() throws {
        let dump = """
        <?xml version='1.0'?><hierarchy>
        <node password="true" text="hidden"><node text="secret"/></node>
        <node password="false" text="visible" content-desc="label" bad="skip"/>
        </hierarchy>UI hierarchy dumped
        """
        let nodes = try MobileHierarchy.parse(Data(dump.utf8))
        #expect(nodes.count == 1 && nodes[0]["text"]?.string == "visible" && nodes[0]["bad"] == nil)
        #expect(throws: DomainError.self) { try MobileHierarchy.parse(Data("<!DOCTYPE hi><hierarchy></hierarchy>".utf8)) }
        let caller = MobilePermission(thread: .make(), instance: .make())
        var grant = MobileGrant(permission: caller)
        var frame = VPMobileFrame.with { $0.width = 10; $0.height = 20 }
        grant.lastFrame = MobileLease.claim(nil, viewer: "t", image: &frame)
        #expect(!grant.allows(caller, now: .now + .seconds(901)))
        #expect(!grant.allows(.init(thread: .make(), instance: caller.instance)))
        let token = JSON(frame.frameID)
        #expect(throws: DomainError.self) { try MobileInput.parse(["action": "install", "frame_id": token], grant: grant) }
        #expect(throws: DomainError.self) { try MobileInput.parse(["action": "tap", "frame_id": token, "x": 0.3, "y": 0], grant: grant) }
        #expect(throws: DomainError.self) { try MobileInput.parse(["action": "home", "frame_id": "other"], grant: grant) }
    }

    @Test func hostRejectsInventedTargetsBeforeRunningAnyCommand() async throws {
        #expect(VPOperation.mobileAction.requiresCommandID)
        let f = Fixture()
        defer { try? FileManager.default.removeItem(atPath: f.directory) }
        let host = try await f.start()
        let client = try await f.client()
        let input = VPMobileWatch.with { $0.id = "emulator-5554"; $0.viewer = UUID().uuidString }
        do {
            let _: VPMobileFrame = try await client.call(.mobilePreview, input)
            Issue.record("unexpected preview")
        } catch let failure as VPRemoteError {
            #expect(failure.error.code == VPErrorCode.mobileUnavailable)
        }
        client.close()
        await host.shutdown()
    }

    @Test func phase2TerminateHardwareKeyPasteTextAndPhysicalDeviceCommands() throws {
        let sim = MobileTarget(kind: .simulator, name: "Sim", address: "SIM-1", state: "ready")
        let avd = MobileTarget(kind: .emulator, name: "AVD", address: "emulator-5554", state: "ready", transport: "2")
        let android = MobileTarget(kind: .android, name: "Pixel", address: "SER123", state: "ready", transport: "9")
        let ios = MobileTarget(kind: .ios, name: "iPhone", address: "IOS-1", state: "ready")

        func cmd(_ target: MobileTarget, _ op: VPMobileOperation, _ arg: String) throws -> [String] {
            try MobileCommands.arguments(VPMobileAction.with { $0.operation = op; $0.argument = arg }, target: target, width: 400, height: 800)
        }

        #expect(try cmd(sim, .terminate, "com.example.app") == ["simctl", "terminate", "SIM-1", "com.example.app"])
        #expect(try cmd(avd, .terminate, "com.example.app") == ["-t", "2", "shell", "am", "force-stop", "com.example.app"])
        #expect(try cmd(android, .hardwareKey, "power") == ["-t", "9", "shell", "input", "keyevent", "26"])
        #expect(throws: DomainError.self) { try cmd(android, .hardwareKey, "invalid") }
        #expect(try cmd(sim, .pasteText, "你好世界") == ["simctl", "pbcopy", "SIM-1"])
        #expect(try cmd(ios, .launch, "com.example.app") == ["devicectl", "device", "process", "launch", "--device", "IOS-1", "com.example.app"])
        #expect(throws: DomainError.self) { try cmd(ios, .terminate, "com.example.app") }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-mobile-cmd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let apk = dir.appendingPathComponent("sample.apk")
        let ipa = dir.appendingPathComponent("sample.ipa")
        let png = dir.appendingPathComponent("photo.png")
        try Data("apk".utf8).write(to: apk)
        try Data("ipa".utf8).write(to: ipa)
        try Data("png".utf8).write(to: png)

        #expect(try cmd(android, .install, apk.path) == ["-t", "9", "install", apk.path])
        #expect(try cmd(android, .media, png.path) == ["-t", "9", "push", png.path, "/sdcard/Download/"])
        #expect(try cmd(ios, .install, ipa.path) == ["devicectl", "device", "install", "app", "--device", "IOS-1", ipa.path])

        let caller = MobilePermission(thread: .make(), instance: .make())
        var grant = MobileGrant(permission: caller, isPhysical: true)
        var frame = VPMobileFrame.with { $0.width = 10; $0.height = 20 }
        grant.lastFrame = MobileLease.claim(nil, viewer: "t", image: &frame)
        let term = try MobileInput.parse(["action": "terminate", "frame_id": JSON(frame.frameID), "argument": "com.example.app"], grant: grant)
        #expect(term.operation == .terminate && term.argument == "com.example.app")
    }
}
