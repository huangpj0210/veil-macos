import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilHostServices

@Suite struct DiagnosticTests {
    @Test func startsDisabled() async throws {
        #expect(VPOperation.traceCapture.requiresCommandID)
        let fixture = Fixture()
        let host = try await VeilHost.start(fixture.configuration())
        let client = try await fixture.client()
        defer { Task { client.close(); await host.shutdown() } }
        let before: VPTraceReport = try await client.call(.traceReport, VPTraceQuery())
        #expect(!before.enabled && before.streams.isEmpty)
        let _: VPEmpty = try await client.call(.traceCapture, VPTraceCapture.with { $0.enabled = true })
        let active: VPTraceReport = try await client.call(.traceReport, VPTraceQuery())
        #expect(active.enabled && (1...900).contains(active.secondsRemaining))
        let _: VPEmpty = try await client.call(.traceCapture, VPTraceCapture.with { $0.clear = true })
        let stopped: VPTraceReport = try await client.call(.traceReport, VPTraceQuery())
        #expect(!stopped.enabled && stopped.secondsRemaining == 0)
    }

    @Test func doctorReportsXcodeAndroidAndBrowserChecks() async throws {
        let fixture = Fixture()
        let host = try await VeilHost.start(fixture.configuration())
        let client = try await fixture.client()
        defer { Task { client.close(); await host.shutdown() } }

        let report: VPDoctorRunResponse = try await client.call(.doctorRun)
        let ids = Set(report.checks.map(\.id))
        #expect(ids.contains("base.git"))
        #expect(ids.contains("base.shell_environment"))
        #expect(ids.contains("base.guardrails"))
        #expect(ids.contains("base.xcode"))
        #expect(ids.contains("base.android_sdk"))
        #expect(ids.contains("base.browser_kernel"))
        if let missingBrowser = report.checks.first(where: { $0.id == "base.browser_kernel" && $0.status != .ok }) {
            #expect(missingBrowser.problem.code == "doctor.browser_kernel_missing")
            #expect(!missingBrowser.problem.recovery.isEmpty)
        }
    }
}
