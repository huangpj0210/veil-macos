import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem
import VeilToolchain
import VeilWorkspace

extension VPDoctorRunResponse {
    func with(checks: [VPDiagnosticCheck]) -> VPDoctorRunResponse {
        var copy = self
        copy.checks = checks
        return copy
    }
}

/// `doctor.run` (ONB-08, §18.4): each check has a stable id, a status, detail
/// arguments and, when something is wrong, an actionable error code.
struct Doctor {
    let host: HostContext

    func run(includeNetwork: Bool = true) async -> [VPDiagnosticCheck] {
        var checks: [VPDiagnosticCheck] = []
        let environment = host.environment.current

        let git = GitClient(environment: environment)
        if let output = try? await CommandRunner.run(git.executable, ["--version"], environment: environment, timeout: .seconds(10)), output.succeeded {
            checks.append(check("base.git", .ok, ["version": SemanticVersion(output.stdout)?.description ?? "", "path": git.executable]))
        } else {
            checks.append(check("base.git", .failed, [:], problem: "doctor.git_missing", recovery: [.doctorFix("base.git")]))
        }

        checks.append(host.environment.resolvedFromLoginShell
            ? check("base.shell_environment", .ok, ["shell": LoginShellEnvironment.userShell()])
            : check("base.shell_environment", .warning, ["shell": LoginShellEnvironment.userShell()],
                    problem: "doctor.shell_environment_fallback", recovery: [.doctorFix("base.shell_environment")]))

        let values = try? URL(fileURLWithPath: host.dataDirectory).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage {
            let gigabytes = String(free / 1_000_000_000)
            checks.append(free < 5_000_000_000
                ? check("base.disk", .warning, ["free_gb": gigabytes], problem: "doctor.low_disk", recovery: [.doctorFix("base.disk")])
                : check("base.disk", .ok, ["free_gb": gigabytes]))
        }

        let guardrailsPath = GuardrailLoader.globalPath(dataDirectory: host.dataDirectory)
        let guardrailsLoad = GuardrailLoader.load(fileAt: guardrailsPath)
        if guardrailsLoad.invalid {
            checks.append(check("base.guardrails", .warning, ["path": guardrailsPath],
                                problem: "doctor.guardrails_invalid", recovery: [.doctorFix("base.guardrails")]))
        } else {
            let count = CommandGuardrails.effectiveRules(global: guardrailsLoad.policy, project: nil).count
            checks.append(check("base.guardrails", .ok, ["rules": String(count)]))
        }

        checks.append(await xcodeCheck(environment: environment))
        checks.append(androidSDKCheck(environment: environment))
        checks.append(browserKernelCheck())
        let runningTests = ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["VEIL_OFFLINE_DOCTOR"] == "1"
        if includeNetwork && !runningTests {
            checks.append(await networkCheck())
        }

        for record in await host.processor.read({
            $0.instances.values.sorted { ($0.driver, $0.isDefault ? 0 : 1, $0.displayName ?? "", $0.id) < ($1.driver, $1.isDefault ? 0 : 1, $1.displayName ?? "", $1.id) }
        }) {
            let status: VPCheckStatus = switch record.state {
            case .ready, .updateAvailable: .ok
            case .notInstalled, .notLoggedIn, .versionTooLow, .cannotAutoUpdate, .checking, .installing, .loggingIn: .warning
            case .error: .failed
            case .unsupported: .skipped
            }
            var details = ["state": record.state.rawValue, "instance": record.id.rawValue, "driver": record.driver]
            if let name = record.displayName, !name.isEmpty { details["name"] = name }
            if let version = record.version { details["version"] = version }
            if let path = record.executablePath { details["path"] = path }
            if let entry = ProviderManifest.entry(for: record.driver) { details["minimum"] = entry.minimumVersion }
            let checkID = record.isDefault ? "provider.\(record.driver)" : "provider.\(record.driver).\(record.id.rawValue)"
            var item = check(checkID, status, details)
            if let error = record.error { item.problem = VPMap.error(error) }
            checks.append(item)
        }
        return checks
    }

    private func xcodeCheck(environment: [String: String]) async -> VPDiagnosticCheck {
        guard let select = try? await CommandRunner.run("/usr/bin/xcode-select", ["-p"], environment: environment, timeout: .seconds(5)),
              select.succeeded else {
            return check("base.xcode", .warning, [:], problem: "doctor.xcode_missing", recovery: [.doctorFix("base.xcode")])
        }
        let devPath = select.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let runtimesOut = try? await CommandRunner.run(MobileTools.xcrun, ["simctl", "list", "runtimes", "--json"], environment: environment, timeout: .seconds(8)),
              runtimesOut.succeeded,
              let json = try? JSONSerialization.jsonObject(with: Data(runtimesOut.stdout.utf8)) as? [String: Any],
              let runtimes = json["runtimes"] as? [[String: Any]] else {
            return check("base.xcode", .warning, ["path": devPath], problem: "doctor.ios_runtime_missing", recovery: [.doctorFix("base.xcode")])
        }
        let available = runtimes.filter { ($0["isAvailable"] as? Bool) == true && (($0["identifier"] as? String)?.contains("iOS") == true) }
        guard !available.isEmpty else {
            return check("base.xcode", .warning, ["path": devPath, "runtimes": "0"], problem: "doctor.ios_runtime_missing", recovery: [.doctorFix("base.xcode")])
        }
        return check("base.xcode", .ok, ["path": devPath, "runtimes": String(available.count)])
    }

    private func androidSDKCheck(environment: [String: String]) -> VPDiagnosticCheck {
        let candidates = [
            environment["ANDROID_HOME"],
            environment["ANDROID_SDK_ROOT"],
            (NSHomeDirectory() as NSString).appendingPathComponent("Library/Android/sdk"),
        ].compactMap { $0 }.filter { !$0.isEmpty }
        let fm = FileManager.default
        for root in candidates {
            let adb = (root as NSString).appendingPathComponent("platform-tools/adb")
            if fm.isExecutableFile(atPath: adb) {
                let emulator = (root as NSString).appendingPathComponent("emulator/emulator")
                let hasEmulator = fm.isExecutableFile(atPath: emulator)
                return check("base.android_sdk", .ok, ["path": root, "emulator": hasEmulator ? "yes" : "no"])
            }
        }
        return check("base.android_sdk", .warning, [:], problem: "doctor.android_sdk_missing", recovery: [.doctorFix("base.android_sdk")])
    }

    private func browserKernelCheck() -> VPDiagnosticCheck {
        if host.browser?.isAvailable == true {
            return check("base.browser_kernel", .ok, ["status": "ready"])
        }
        return check("base.browser_kernel", .warning, [:], problem: "doctor.browser_kernel_missing", recovery: [.doctorFix("base.browser_kernel")])
    }

    private func networkCheck() async -> VPDiagnosticCheck {
        var seen: Set<String> = []
        let domains = host.manifest
            .flatMap { $0.installDomains + $0.updateDomains }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !domains.isEmpty else {
            return check("base.network", .ok, ["domains": "0"])
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let unreachable = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for domain in domains {
                group.addTask {
                    guard let url = URL(string: "https://\(domain)/") else { return domain }
                    var request = URLRequest(url: url)
                    request.httpMethod = "HEAD"
                    request.timeoutInterval = 3
                    do {
                        _ = try await session.data(for: request)
                        return nil
                    } catch {
                        return domain
                    }
                }
            }
            var failed: [String] = []
            for await item in group {
                if let item { failed.append(item) }
            }
            return failed.sorted()
        }
        if unreachable.isEmpty {
            return check("base.network", .ok, ["domains": String(domains.count)])
        }
        return check("base.network", .warning,
                     ["domains": String(domains.count), "unreachable": unreachable.joined(separator: ", ")],
                     problem: "doctor.network_unreachable",
                     recovery: [.doctorFix("base.network")])
    }

    private func check(
        _ id: String,
        _ status: VPCheckStatus,
        _ details: [String: String],
        problem: String? = nil,
        recovery: [VPRecoveryAction] = []
    ) -> VPDiagnosticCheck {
        .with {
            $0.id = id
            $0.status = status
            $0.details = details
            if let problem {
                $0.problem = VPVeilError(code: problem, recovery: recovery)
            }
        }
    }
}
