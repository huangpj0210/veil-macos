import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

/// End-to-end against the installed official Claude Code CLI, gated so CI and
/// machines without a Claude login skip it. Uses the user's real CLI login and
/// therefore performs a small paid/free-tier model round trip.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CLAUDE_LIVE"] == "1"))
struct ClaudeLiveTests {
    private func open(_ driver: ClaudeDriver, workspace: String, resume: String? = nil) async throws -> any ProviderSession {
        let selection = ModelSelection(instance: InstanceID("pin_claude_live"), model: "sonnet")
        return try await driver.openSession(SessionRequest(threadID: ThreadID("thr_claude_live"), sessionID: SessionID(UUID().uuidString), instanceID: InstanceID("pin_claude_live"),
                                                            workspacePath: workspace, selection: selection, runtimeMode: .supervised,
                                                            resumeNativeSessionID: resume, systemInstructions: "Follow the user's exact output instruction.",
                                                            environment: ProcessInfo.processInfo.environment, traceDirectory: "/tmp/claude-veil-traces"))
    }

    @Test func probeAndRealTurn() async throws {
        let environment = ProcessInfo.processInfo.environment
        let probe = await ClaudeDriver().probe(ProbeContext(instanceID: InstanceID("pin_claude_live"), environment: environment))
        #expect(probe.state == .ready)
        // Probes stay strictly passive (PRV-06): no catalog in the probe result.
        #expect(probe.models.isEmpty)

        // The harvest reads the same catalog the session handshake publishes,
        // without running a turn, so the picker is filled before first use.
        let harvestWorkspace = FileManager.default.temporaryDirectory.appendingPathComponent("claude-harvest-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: harvestWorkspace, withIntermediateDirectories: true)
        let harvest = await ClaudeDriver().harvestCatalog(HarvestContext(instanceID: InstanceID("pin_claude_live"), environment: environment,
                                                                         workspacePath: harvestWorkspace))
        #expect(harvest.error == nil)
        #expect(!harvest.models.isEmpty)
        #expect(harvest.models.contains { $0.isDefault })

        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("claude-live-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: "/tmp/claude-veil-traces", withIntermediateDirectories: true)
        let driver = ClaudeDriver()
        let session = try await open(driver, workspace: workspace)
        var iterator = session.events.makeAsyncIterator()
        guard let ready = await iterator.next(), case .sessionReady = ready.event else { Issue.record("no sessionReady"); return }

        let selection = ModelSelection(instance: InstanceID("pin_claude_live"), model: "sonnet")
        try await session.startTurn(TurnStart(turnID: TurnID("tun_claude_live"), input: [TurnInput(itemID: ItemID("itm_claude_live"), text: "Reply with exactly: VEIL_CLAUDE_OK")], selection: selection, runtimeMode: .supervised))
        var delta = false, completed = false
        let deadline = Date().addingTimeInterval(90)
        while !completed, Date() < deadline {
            guard let event = await iterator.next() else { break }
            switch event.event {
            case .textDelta(_, let kind, _) where kind == .assistantMessage: delta = true
            case .turnCompleted(let outcome):
                completed = true
                if case .completed = outcome {} else { Issue.record("turn outcome: \(outcome)") }
            case .requestOpened(let request):
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept))
            default: break
            }
        }
        #expect(delta)
        #expect(completed)
        await session.close()
    }

    @Test func permissionAndResume() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("claude-live-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: "/tmp/claude-veil-traces", withIntermediateDirectories: true)
        let driver = ClaudeDriver()
        let session = try await open(driver, workspace: workspace)
        var iterator = session.events.makeAsyncIterator()
        guard let ready = await iterator.next(), case let .sessionReady(nativeID) = ready.event else { Issue.record("no sessionReady"); return }
        let selection = ModelSelection(instance: InstanceID("pin_claude_live"), model: "sonnet")
        try await session.startTurn(TurnStart(turnID: TurnID("tun_claude_perm"), input: [TurnInput(itemID: ItemID("itm_claude_perm"), text: "Use the Write tool to create hello.txt with the exact content hi. Then stop.")], selection: selection, runtimeMode: .supervised))
        var permission = false, completed = false
        let deadline = Date().addingTimeInterval(120)
        while !completed, Date() < deadline {
            guard let event = await iterator.next() else { break }
            switch event.event {
            case .requestOpened(let request):
                permission = true
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept))
            case .turnCompleted: completed = true
            default: break
            }
        }
        #expect(permission)
        #expect(completed)
        #expect(FileManager.default.fileExists(atPath: workspace + "/hello.txt"))
        await session.close()

        let resumed = try await open(driver, workspace: workspace, resume: nativeID)
        var iterator2 = resumed.events.makeAsyncIterator()
        guard let ready2 = await iterator2.next(), case let .sessionReady(id) = ready2.event else { Issue.record("no resume ready"); return }
        #expect(id == nativeID)
        await resumed.close()
    }
    @Test func interruptAbortsARunningCommand() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("claude-live-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: "/tmp/claude-veil-traces", withIntermediateDirectories: true)
        let session = try await open(ClaudeDriver(), workspace: workspace)
        var iterator = session.events.makeAsyncIterator()
        guard let ready = await iterator.next(), case .sessionReady = ready.event else { Issue.record("no sessionReady"); return }
        let selection = ModelSelection(instance: InstanceID("pin_claude_live"), model: "sonnet")
        try await session.startTurn(TurnStart(turnID: TurnID("tun_claude_interrupt"), input: [TurnInput(itemID: ItemID("itm_claude_interrupt"), text: "Use the Bash tool to run exactly: sleep 30. Then stop.")], selection: selection, runtimeMode: .supervised))
        var interrupted = false, started = false
        let deadline = Date().addingTimeInterval(90)
        while !interrupted, Date() < deadline {
            guard let event = await iterator.next() else { break }
            switch event.event {
            case .requestOpened(let request):
                try await session.respond(nativeRequestID: request.nativeID, kind: request.kind, decision: RequestDecision(kind: .accept))
            case .itemStarted(let item) where item.kind == .command && !started:
                started = true
                try await session.interrupt()
            case .turnCompleted(let outcome):
                if case .interrupted = outcome { interrupted = true }
                else { Issue.record("unexpected outcome \(outcome)"); interrupted = true }
            default: break
            }
        }
        #expect(started)
        #expect(interrupted)
        await session.close()
    }

}
