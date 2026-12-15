import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

struct MobileTools: Sendable {
    let environment: [String: String]
    let adb: String?
    let emulator: String?
    let observer: any ProcessObserver

    init(environment source: [String: String], observer: any ProcessObserver) {
        // Do not forward API keys, preconfigured remote adb endpoints, injected
        // SIMCTL_CHILD_* variables, or the working directory of an agent.
        let names: Set<String> = ["HOME", "TMPDIR", "USER", "LANG", "DEVELOPER_DIR", "ANDROID_HOME",
                                  "ANDROID_SDK_ROOT", "ANDROID_AVD_HOME", "ANDROID_USER_HOME"]
        var env = source.filter { names.contains($0.key) }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        self.environment = env
        self.observer = observer
        let roots = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"], env["HOME"].map { $0 + "/Library/Android/sdk" }]
            .compactMap { $0 }.filter { $0.hasPrefix("/") }
        self.adb = ExecutableLocator.find("adb", path: nil, extraDirectories: roots.map { $0 + "/platform-tools" })
        self.emulator = ExecutableLocator.find("emulator", path: nil, extraDirectories: roots.map { $0 + "/emulator" })
    }

    static let xcrun = "/usr/bin/xcrun"

    func run(_ binary: String?, _ args: [String], timeout: Duration = .seconds(10),
             extra: [String: String] = [:], limit: Int = 4 << 20, standardInput: Data? = nil) async throws -> Data {
        guard let binary else { throw DomainError(VPErrorCode.mobileUnavailable) }
        let output = try await CommandRunner.runBytes(binary, args, environment: environment.merging(extra) { _, value in value },
            directory: "/", timeout: timeout, maxOutputBytes: limit + 1, standardInput: standardInput,
            onStart: { observer.started($0, kind: "mobile.tool", owner: "viewer") }, onExit: { observer.exited($0) })
        guard output.exitCode == 0, !output.timedOut, output.stdout.count <= limit else {
            throw DomainError(VPErrorCode.mobileActionFailed)
        }
        return output.stdout
    }

    /// devicectl requires a file. Xcode 27's simctl may also treat "-" as a
    /// literal filename. Always use a fresh owner-only directory outside the workspace.
    func deviceFile(_ args: [String], option: String? = nil, ext: String) async throws -> Data {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("veil-mobile-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("output." + ext)
        if let option {
            _ = try await run(Self.xcrun, ["devicectl"] + args + ["--timeout", "5", option, file.path])
        } else {
            _ = try await run(Self.xcrun, ["simctl"] + args + [file.path])
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: (16 << 20) + 1), data.count <= 16 << 20 else {
            throw DomainError(VPErrorCode.mobileActionFailed)
        }
        return data
    }

    func apple() async -> ([MobileTarget], [String]) {
        var rows = [MobileTarget](), issues = [String]()
        if let data = try? await run(Self.xcrun, ["simctl", "list", "devices", "available", "--json"]),
           let sims = MobileInventory.simulators(data) {
            if sims.isEmpty { issues.append("runtime") }
            rows += sims
        } else { issues.append("xcode") }
        if let data = try? await deviceFile(["list", "devices"], option: "--json-output", ext: "json"),
           let phones = MobileInventory.phones(data) {
            rows += phones
        } else { issues.append("devicectl") }
        return (rows, issues)
    }

    func android() async -> ([MobileTarget], [String]) {
        var rows = [MobileTarget](), issues = [String]()
        if let data = try? await run(adb, ["devices", "-l"]) {
            rows = MobileInventory.android(String(decoding: data, as: UTF8.self))
            for i in rows.indices where rows[i].info.kind == .emulator && rows[i].info.state == "ready" {
                if let response = try? await run(adb, rows[i].adbSelector + ["emu", "avd", "name"], timeout: .seconds(2)),
                   let name = String(decoding: response, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init),
                   MobileInventory.validName(name) {
                    rows[i].avd = name
                    rows[i].info.name = name
                    let ready = try? await run(adb, rows[i].adbSelector + ["shell", "getprop", "sys.boot_completed"],
                                               timeout: .seconds(3))
                    if ready.map({ String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }) != "1" {
                        rows[i].info.state = "starting"
                    }
                }
            }
        } else { issues.append("adb") }
        if let data = try? await run(emulator, ["-list-avds"]) {
            let avds = MobileInventory.virtualDevices(String(decoding: data, as: UTF8.self))
            if avds.isEmpty { issues.append("avd") }
            let open = Set(rows.compactMap(\.avd))
            rows += avds.filter { !open.contains($0.address) }
        } else { issues.append("emulator") }
        return (rows, issues)
    }

    func capture(_ target: MobileTarget) async throws -> Data {
        switch target.info.kind {
        case .simulator:
            try await deviceFile(["io", target.address, "screenshot", "--type=png"], ext: "png")
        case .ios:
            try await deviceFile(["device", "capture", "screenshot", "--device", target.address], option: "--destination", ext: "png")
        case .android, .emulator:
            try await run(adb, target.adbSelector + ["exec-out", "screencap", "-p"], limit: 16 << 20)
        default:
            throw DomainError(VPErrorCode.mobileUnavailable)
        }
    }
}
