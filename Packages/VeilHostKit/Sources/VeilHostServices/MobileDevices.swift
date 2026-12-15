import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilSurfaces

/// The only owner of mobile SDK processes. One instance per daemon, shared by
/// all windows. No device handles, screenshots or gestures go to the database.
actor MobileDevices {
    private enum Boot {
        case ios(String)
        case android(ChildProcess)
    }
    private struct Owned {
        let target: MobileTarget
        let boot: Boot
        var touched: ContinuousClock.Instant
    }

    private var targets = [String: MobileTarget]()
    private var leases = [String: MobileLease]()
    private var owned = [String: Owned]()
    private var busy = Set<String>()
    private var agents = [String: MobileGrant]()
    private var reversing = [String: Set<UInt32>]()
    private var refreshing: Task<VPMobileInventory, Never>?
    private var stopped = false
    private let tools: @Sendable () -> MobileTools

    init(tools: @escaping @Sendable () -> MobileTools) {
        self.tools = tools
    }

    private static func resource(_ target: MobileTarget) -> String {
        switch target.info.kind {
        case .avd: "avd/" + target.address
        case .emulator: target.avd.map { "avd/" + $0 } ?? target.key
        default: target.key
        }
    }

    func inventory() async -> VPMobileInventory {
        if let refreshing { return await refreshing.value }
        let task = Task { await self.collect() }
        refreshing = task
        defer { refreshing = nil }
        return await task.value
    }

    private func collect() async -> VPMobileInventory {
        let sdk = tools()
        async let apple = sdk.apple()
        async let android = sdk.android()
        let (a, b) = await (apple, android)
        var result = VPMobileInventory()
        result.issues = a.1 + b.1
        let ids = Dictionary(uniqueKeysWithValues: targets.values.map { ($0.key, $0.info.id) })
        var current = [String: MobileTarget]()
        for var target in MobileInventory.ordered(a.0 + b.0).prefix(512) {
            if let existing = ids[target.key] { target.info.id = existing }
            let key = Self.resource(target)
            if let item = owned[key] {
                switch item.boot {
                case .ios:
                    target.info.owned = target.info.state == "ready"
                case let .android(child):
                    target.info.owned = child.exitStatus == nil && child.stamp.isAlive
                    if target.info.owned {
                        target.info.memoryBytes = Self.resident(child.stamp)
                        if target.info.kind == .avd { target.info.state = "starting" }
                    }
                }
            }
            current[target.info.id] = target
            result.devices.append(target.info)
        }
        targets = current
        leases = leases.filter { current[$0.key]?.info.state == "ready" && $0.value.expires > .now }
        agents = agents.filter { current[$0.key]?.info.state == "ready" && $0.value.expires > .now }
        reversing = reversing.filter { current[$0.key] != nil }
        return result
    }

    private static func resident(_ stamp: ProcessStamp) -> UInt64 {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(stamp.pid, PROC_PIDTASKINFO, 0, &info, size) == size, stamp.isAlive else { return 0 }
        return info.pti_resident_size
    }

    func preview(_ input: VPMobileWatch) async throws -> VPMobileFrame {
        guard !stopped, UUID(uuidString: input.viewer) != nil,
              let target = targets[input.id], target.info.state == "ready" else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        let key = Self.resource(target)
        owned[key]?.touched = .now
        let data = try await tools().capture(target)
        guard !stopped, targets[input.id]?.info.state == "ready" else { throw DomainError(VPErrorCode.mobileUnavailable) }
        var image = try MobileFrames.decode(data)
        leases[input.id] = MobileLease.claim(leases[input.id], viewer: input.viewer, image: &image)
        if let grant = agents[input.id], grant.expires > .now {
            image.agentThreadID = grant.permission.thread.rawValue
        }
        return image
    }

    struct ControlTransition: Sendable {
        let threadID: ThreadID?
        let previous: String
        let outcome: String
    }

    @discardableResult
    func perform(_ input: VPMobileAction, allowedPorts: Set<UInt32> = [], grant: MobilePermission? = nil) async throws -> ControlTransition? {
        guard !stopped, UUID(uuidString: input.viewer) != nil, let target = targets[input.id] else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        let key = Self.resource(target)
        if input.operation == .release {
            if leases[input.id]?.viewer == input.viewer {
                leases[input.id] = nil
                let outcome = (agents[input.id].map { $0.expires > .now } ?? false) ? "agent" : "none"
                return ControlTransition(threadID: agents[input.id]?.permission.thread, previous: "human", outcome: outcome)
            }
            return nil
        }
        // Takeover is synchronous, even during a capture. The in-flight
        // operation keeps its lock until it has discarded any result.
        if input.operation == .takeover {
            let priorAgent = agents[input.id]
            let hadHuman = leases[input.id] != nil
            agents[input.id] = nil
            leases[input.id] = nil
            if let priorAgent, priorAgent.expires > .now {
                return ControlTransition(threadID: priorAgent.permission.thread, previous: "agent", outcome: "takeover")
            }
            if hadHuman {
                return ControlTransition(threadID: nil, previous: "human", outcome: "takeover")
            }
            return nil
        }
        guard busy.insert(key).inserted else { throw DomainError(VPErrorCode.threadBusy) }
        defer { busy.remove(key) }
        if input.operation == .boot {
            try await boot(target, key: key)
            return nil
        }
        if let current = agents[input.id], current.expires > .now { throw DomainError(VPErrorCode.notAuthorized) }
        if input.operation == .shutdown {
            guard let entry = owned[key], leases[input.id].map({ $0.viewer == input.viewer || $0.expires <= .now }) ?? true
            else { throw DomainError(VPErrorCode.notAuthorized) }
            try await close(entry, key: key)
            leases[input.id] = nil
            return nil
        }
        guard let lease = leases[input.id], lease.authorizes(input), target.info.state == "ready" else {
            throw DomainError(VPErrorCode.notAuthorized)
        }
        if input.operation == .grant {
            guard let grant, grant.thread.rawValue == input.threadID else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
            let physical = [.android, .ios].contains(target.info.kind)
            if physical {
                // DEV-14: physical devices require explicit per-device high-risk confirmation.
                guard input.argument == "physical_confirmed" else {
                    throw DomainError(VPErrorCode.notAuthorized)
                }
            } else {
                guard target.info.owned, [.simulator, .emulator].contains(target.info.kind), owned[key] != nil else {
                    throw DomainError(VPErrorCode.notAuthorized)
                }
                // A new grant cannot reuse a previous gesture or be inherited by
                // another thread or account. Confirm the original boot first.
                try await verifyBoot(target)
            }
            guard leases[input.id]?.authorizes(input) == true else { throw DomainError(VPErrorCode.notAuthorized) }
            let previous = (agents[input.id].map { $0.expires > .now } ?? false) ? "agent" : "human"
            agents[input.id] = MobileGrant(permission: grant, isPhysical: physical)
            return ControlTransition(threadID: grant.thread, previous: previous, outcome: "agent")
        }
        let args = try MobileCommands.arguments(input, target: target, width: lease.width, height: lease.height)
        if input.operation == .appPermission || input.operation == .testPush {
            try await verifyBoot(target)
            guard leases[input.id]?.authorizes(input) == true else { throw DomainError(VPErrorCode.notAuthorized) }
        }
        if input.operation == .reverse && !allowedPorts.contains(input.port) { throw DomainError(VPErrorCode.notAuthorized) }
        if input.operation == .reverseRemove && reversing[input.id]?.contains(input.port) != true {
            throw DomainError(VPErrorCode.notAuthorized)
        }
        owned[key]?.touched = .now
        let sdk = tools()
        let executable = [.simulator, .ios].contains(target.info.kind) ? MobileTools.xcrun : sdk.adb
        let needsStdin = input.operation == .testPush || input.operation == .pasteText
        _ = try await sdk.run(executable, args, timeout: input.operation == .install ? .seconds(90) : .seconds(10),
                              standardInput: needsStdin ? Data(input.argument.utf8) : nil)
        if input.operation == .reverse { reversing[input.id, default: []].insert(input.port) }
        if input.operation == .reverseRemove { reversing[input.id]?.remove(input.port) }
        return nil
    }

    private func verifyBoot(_ target: MobileTarget) async throws {
        guard let entry = owned[Self.resource(target)] else { throw DomainError(VPErrorCode.notAuthorized) }
        let sdk = tools()
        switch entry.boot {
        case let .ios(token):
            let result = try await sdk.run(MobileTools.xcrun, ["simctl", "getenv", target.address, "VEIL_BOOT_ID"])
            guard String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == token else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
        case let .android(child):
            guard target.info.kind == .emulator, target.transport != nil, target.avd == entry.target.address,
                  child.exitStatus == nil, child.stamp.isAlive else { throw DomainError(VPErrorCode.notAuthorized) }
            let result = try await sdk.run(sdk.adb, target.adbSelector + ["emu", "avd", "name"])
            guard String(decoding: result, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init) == target.avd else {
                throw DomainError(VPErrorCode.notAuthorized)
            }
        }
    }

    func current(id: String, token: UUID, caller: MobilePermission) -> Bool {
        guard !stopped, let grant = agents[id], grant.id == token, grant.allows(caller),
              let target = targets[id], target.info.state == "ready" else { return false }
        if grant.isPhysical {
            return [.android, .ios].contains(target.info.kind)
        }
        return owned[Self.resource(target)] != nil
    }

    private func descriptor(_ target: MobileTarget) -> JSON {
        let android = [.android, .emulator].contains(target.info.kind)
        let isPhysical = [.android, .ios].contains(target.info.kind)
        let canLogsAndTerminate = target.info.kind != .ios
        return ["id": JSON(target.info.id), "platform": JSON(android ? "android" : "ios"),
                "physical": JSON(isPhysical), "screenshot": true, "gesture": JSON(android),
                "hierarchy": JSON(android), "launch": true,
                "terminate": JSON(canLogsAndTerminate), "logs": JSON(canLogsAndTerminate)]
    }

    func accessible(_ caller: MobilePermission) -> [JSON] {
        agents.compactMap { id, grant in
            guard current(id: id, token: grant.id, caller: caller), let target = targets[id] else { return nil }
            return descriptor(target)
        }
    }

    func agentCall(_ caller: MobilePermission, id: String, tool: String, arguments: JSON) async throws -> (UUID, HostToolResult) {
        let denied = DomainError(VPErrorCode.notAuthorized)
        guard let grant = agents[id], current(id: id, token: grant.id, caller: caller), let target = targets[id] else { throw denied }
        let key = Self.resource(target)
        guard busy.insert(key).inserted else { throw DomainError(VPErrorCode.threadBusy) }
        defer { busy.remove(key) }
        if !grant.isPhysical {
            try await verifyBoot(target)
        }
        guard current(id: id, token: grant.id, caller: caller) else { throw denied }
        let sdk = tools()
        if !grant.isPhysical {
            owned[key]?.touched = .now
        }
        var result = HostToolResult(json: ["ok": true], isError: false)
        switch tool {
        case "veil_device_open":
            result.json = ["ok": true, "device": descriptor(target)]
        case "veil_device_screenshot":
            var image = try MobileFrames.decode(try await sdk.capture(target))
            guard current(id: id, token: grant.id, caller: caller) else { throw denied }
            let lease = MobileLease.claim(nil, viewer: grant.id.uuidString, image: &image)
            agents[id]?.lastFrame = lease
            result.json = ["ok": true, "frame_id": JSON(lease.frame), "width": JSON(Int(lease.width)),
                           "height": JSON(Int(lease.height)), "untrusted": true]
            result.image = image.png
        case "veil_device_snapshot":
            guard [.emulator, .android].contains(target.info.kind) else { throw DomainError(VPErrorCode.mobileUnavailable) }
            let xml = try await sdk.run(sdk.adb, target.adbSelector + ["exec-out", "uiautomator", "dump", "/dev/tty"], limit: 2 << 20)
            guard current(id: id, token: grant.id, caller: caller) else { throw denied }
            result.json = ["ok": true, "untrusted_nodes": .array(try MobileHierarchy.parse(xml))]
        case "veil_device_logs":
            guard target.info.kind != .ios else { throw DomainError(VPErrorCode.mobileUnavailable) }
            let maxLines = max(1, min(300, arguments["max_lines"]?.int ?? 100))
            let rawData: Data
            if target.info.kind == .simulator {
                rawData = try await sdk.run(MobileTools.xcrun, ["simctl", "spawn", target.address, "log", "show", "--last", "2m", "--style", "compact"], limit: 512 << 10)
            } else {
                rawData = try await sdk.run(sdk.adb, target.adbSelector + ["logcat", "-d", "-t", String(maxLines)], limit: 256 << 10)
            }
            guard current(id: id, token: grant.id, caller: caller) else { throw denied }
            let text = String(decoding: rawData, as: UTF8.self)
            let tail = text.split(whereSeparator: \.isNewline).suffix(maxLines).map { JSON(String($0.prefix(400))) }
            result.json = ["ok": true, "lines": .array(Array(tail)), "untrusted": true]
        case "veil_device_input":
            let input = try MobileInput.parse(arguments, grant: grant)
            guard let lease = grant.lastFrame else { throw denied }
            let args = try MobileCommands.arguments(input, target: target, width: lease.width, height: lease.height)
            agents[id]?.lastFrame = nil
            let executable = [.simulator, .ios].contains(target.info.kind) ? MobileTools.xcrun : sdk.adb
            _ = try await sdk.run(executable, args)
        default: throw denied
        }
        guard current(id: id, token: grant.id, caller: caller) else { throw denied }
        return (grant.id, result)
    }

    private func boot(_ target: MobileTarget, key: String) async throws {
        guard target.info.state == "stopped", owned[key] == nil, busy.union(owned.keys).count <= 4 else {
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
        let sdk = tools()
        switch target.info.kind {
        case .simulator:
            // A fresh boot marker lets us distinguish the same UDID rebooted
            // elsewhere. Missing or mismatched markers always fail closed.
            let token = UUID().uuidString
            _ = try await sdk.run(MobileTools.xcrun, ["simctl", "boot", target.address],
                                  timeout: .seconds(45), extra: ["SIMCTL_CHILD_VEIL_BOOT_ID": token])
            let item = Owned(target: target, boot: .ios(token), touched: .now)
            owned[key] = item
            if stopped { try? await close(item, key: key) }
        case .avd:
            guard let executable = sdk.emulator, sdk.adb != nil, MobileInventory.validName(target.address) else {
                throw DomainError(VPErrorCode.mobileUnavailable)
            }
            let child = try ChildProcess(executable: executable,
                arguments: ["-avd", target.address, "-no-window", "-no-audio"], environment: sdk.environment,
                directory: "/", pipeStdin: false)
            sdk.observer.started(child.stamp, kind: "mobile.emulator", owner: target.info.id)
            owned[key] = Owned(target: target, boot: .android(child), touched: .now)
            Task { [weak self] in
                let out = Task { for await _ in child.stdout {} }
                let err = Task { for await _ in child.stderr {} }
                _ = await child.wait()
                sdk.observer.exited(child.stamp)
                await self?.exited(key, stamp: child.stamp)
                await out.value
                await err.value
            }
        default:
            throw DomainError(VPErrorCode.notAuthorized)
        }
    }

    private func exited(_ key: String, stamp: ProcessStamp) {
        if case let .android(child) = owned[key]?.boot, child.stamp == stamp { owned[key] = nil }
    }

    private func close(_ entry: Owned, key: String) async throws {
        switch entry.boot {
        case let .android(child):
            if child.exitStatus == nil && child.stamp.isAlive { await child.terminate(grace: .seconds(5)) }
        case let .ios(token):
            let sdk = tools()
            let id = entry.target.address
            let value = try? await sdk.run(MobileTools.xcrun, ["simctl", "getenv", id, "VEIL_BOOT_ID"])
            guard let value, String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == token else {
                owned[key] = nil
                throw DomainError(VPErrorCode.notAuthorized)
            }
            _ = try await sdk.run(MobileTools.xcrun, ["simctl", "shutdown", id], timeout: .seconds(30))
        }
        owned[key] = nil
    }

    func reap(stop: Bool = false) async {
        if stop { stopped = true; agents.removeAll() }
        guard !owned.isEmpty else { return }
        for key in Array(owned.keys) {
            guard let item = owned[key], stop || item.touched.duration(to: .now) >= .seconds(15 * 60),
                  busy.insert(key).inserted else { continue }
            defer { busy.remove(key) }
            try? await close(item, key: key)
        }
    }
}
