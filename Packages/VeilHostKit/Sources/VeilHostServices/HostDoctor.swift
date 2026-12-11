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

    func run() async -> [VPDiagnosticCheck] {
        var checks: [VPDiagnosticCheck] = []
        let environment = host.environment.current

        let git = GitClient(environment: environment)
        if let output = try? await CommandRunner.run(git.executable, ["--version"], environment: environment, timeout: .seconds(10)), output.succeeded {
            checks.append(check("base.git", .ok, ["version": SemanticVersion(output.stdout)?.description ?? "", "path": git.executable]))
        } else {
            checks.append(check("base.git", .failed, [:], problem: "doctor.git_missing"))
        }

        checks.append(host.environment.resolvedFromLoginShell
            ? check("base.shell_environment", .ok, ["shell": LoginShellEnvironment.userShell()])
            : check("base.shell_environment", .warning, ["shell": LoginShellEnvironment.userShell()], problem: "doctor.shell_environment_fallback"))

        let values = try? URL(fileURLWithPath: host.dataDirectory).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage {
            let gigabytes = String(free / 1_000_000_000)
            checks.append(free < 5_000_000_000
                ? check("base.disk", .warning, ["free_gb": gigabytes], problem: "doctor.low_disk")
                : check("base.disk", .ok, ["free_gb": gigabytes]))
        }

        let guardrailsPath = GuardrailLoader.globalPath(dataDirectory: host.dataDirectory)
        let guardrailsLoad = GuardrailLoader.load(fileAt: guardrailsPath)
        if guardrailsLoad.invalid {
            checks.append(check("base.guardrails", .warning, ["path": guardrailsPath], problem: "doctor.guardrails_invalid"))
        } else {
            let count = CommandGuardrails.effectiveRules(global: guardrailsLoad.policy, project: nil).count
            checks.append(check("base.guardrails", .ok, ["rules": String(count)]))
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

    private func check(_ id: String, _ status: VPCheckStatus, _ details: [String: String], problem: String? = nil) -> VPDiagnosticCheck {
        .with {
            $0.id = id
            $0.status = status
            $0.details = details
            if let problem { $0.problem = VPVeilError(code: problem) }
        }
    }
}
