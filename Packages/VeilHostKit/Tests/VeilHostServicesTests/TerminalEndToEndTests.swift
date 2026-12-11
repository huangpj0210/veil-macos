import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilHostServices

@Suite struct TerminalEndToEndTests {
    @Test func ringBufferEnforcesByteAndLineBoundsWithHighThroughput() {
        var ring = TerminalRingBuffer(maxBytes: 64 * 1024, maxLines: 500)
        let line = Data("0123456789abcdef0123456789abcdef0123456789abcdef\n".utf8)
        let start = ContinuousClock.now
        for _ in 0..<20_000 {
            ring.append(line)
        }
        let elapsed = start.duration(to: ContinuousClock.now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let mb = Double(20_000 * line.count) / (1024 * 1024)
        print(String(format: "BENCHMARK TerminalRingBuffer: %.2f ms (%.1f MB/s)", seconds * 1000.0, mb / max(seconds, 0.0001)))

        let snap = ring.snapshot()
        #expect(snap.truncated)
        #expect(snap.data.count <= 64 * 1024)
        #expect(ring.lineCount <= 500)
    }

    @Test func hostTerminalOpenResizeFlowControlAndReconnectScrollback() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }

        let client = try await fixture.client()
        defer { client.close() }

        let workspace = try await fixture.repository()
        let opened: VPTerminalOpenResponse = try await client.call(.terminalOpen, VPTerminalOpenRequest.with {
            $0.cwd = workspace
            $0.rows = 24
            $0.cols = 80
            $0.shell = "/bin/sh"
        })
        let terminalID = opened.terminal.terminalID
        #expect(terminalID.hasPrefix("trm_"))
        #expect(opened.terminal.running)

        let listed: VPTerminalListResponse = try await client.call(.terminalList, VPTerminalListRequest())
        #expect(listed.terminals.contains { $0.terminalID == terminalID })

        // Attach with small initial credit to test credit replenishment flow control.
        let session = TerminalSession(info: opened.terminal)
        session.attach(client: client)
        try await waitUntil(timeout: .seconds(5), label: "initial_attach") {
            session.snapshot().attached && session.snapshot().totalBytes > 0
        }

        // Resize to 40x132 and verify PTY reports exact dimensions.
        let _: VPEmpty = try await client.call(.terminalResize, VPTerminalResizeRequest.with {
            $0.terminalID = terminalID
            $0.rows = 40
            $0.cols = 132
        })
        session.resize(rows: 40, cols: 132)

        let echoStart = ContinuousClock.now
        session.sendText("stty size; echo VEIL_E2E_READY\n")
        try await waitUntil(timeout: .seconds(5), label: "echo") {
            session.withEmulator { emu in
                let text = (0..<emu.rows).map { emu.activeGrid.line(atScreenRow: $0).renderedText() }.joined(separator: "\n")
                return text.contains("40 132") && text.contains("VEIL_E2E_READY")
            }
        } onTimeout: {
            let dump = session.withEmulator { emu in
                (0..<emu.rows).map { emu.activeGrid.line(atScreenRow: $0).renderedText() }.joined(separator: "\n")
            }
            print("ECHO TIMEOUT SCREEN:\n\(dump)\n--- snapshot: \(session.snapshot())")
        }
        let echoMs = echoStart.duration(to: ContinuousClock.now)
        print(String(format: "BENCHMARK PTY command round-trip: %.2f ms", Double(echoMs.components.seconds) * 1000 + Double(echoMs.components.attoseconds) / 1e15))

        // Burst 3,000 numbered lines to exercise credit-controlled streaming without loss.
        session.sendText("awk 'BEGIN{for(i=1;i<=3000;i++) printf \"BURST_%04d\\n\", i}'; echo BURST_DONE\n")
        try await waitUntil(timeout: .seconds(8), label: "burst") {
            session.withEmulator { emu in
                let grid = emu.activeGrid
                let recent = (max(0, grid.totalLines - 10)..<grid.totalLines).map { grid.line(atAbsoluteRow: $0).renderedText() }.joined(separator: "\n")
                return recent.contains("BURST_DONE")
            }
        }

        // Detach and reconnect: host ring buffer must restore earlier scrollback (WS-06).
        session.detach()
        let reconnected = TerminalSession(info: opened.terminal)
        reconnected.attach(client: client, rows: 40, cols: 132)
        try await waitUntil(timeout: .seconds(5), label: "reconnect") {
            reconnected.withEmulator { emu in
                let grid = emu.activeGrid
                let all = (0..<grid.totalLines).map { grid.line(atAbsoluteRow: $0).renderedText() }.joined(separator: "\n")
                return all.contains("BURST_DONE") && all.contains("BURST_3000")
            }
        }
        reconnected.detach()

        let _: VPEmpty = try await client.call(.terminalClose, VPTerminalCloseRequest.with {
            $0.terminalID = terminalID
        })
        let afterClose: VPTerminalListResponse = try await client.call(.terminalList, VPTerminalListRequest())
        #expect(!afterClose.terminals.contains { $0.terminalID == terminalID })
    }

    private func waitUntil(timeout: Duration, label: String = "", condition: @escaping @Sendable () -> Bool, onTimeout: @Sendable () -> Void = {}) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        onTimeout()
        Issue.record("Timed out waiting for terminal condition: \(label)")
        throw CancellationError()
    }
}
