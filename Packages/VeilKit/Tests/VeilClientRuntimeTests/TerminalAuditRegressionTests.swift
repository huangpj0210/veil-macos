import Foundation
import os
import Testing
import VeilProtocol
import VeilTransport
@testable import VeilClientRuntime

@Suite struct TerminalAuditRegressionTests {
    @Test func terminalSessionRespondsToQueriesWithoutDeadlocking() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let receivedInputs = OSAllocatedUnfairLock(initialState: [Data]())
        let server = Task {
            for try await frame in peer.inbound {
                switch frame.kind {
                case let .streamOpen(open) where open.op == VPOperation.terminalAttach.rawValue:
                    let out = VPTerminalOutput.with {
                        $0.chunk = Data("\u{1B}[6n\u{1B}[c\u{1B}]10;?\u{07}".utf8)
                    }
                    let payload = try out.serializedData()
                    peer.send(.with { $0.streamItem = .with { $0.sid = open.sid; $0.seq = 1; $0.payload = payload } })
                case let .streamItem(item):
                    let input = try VPTerminalInput(serializedBytes: item.payload)
                    receivedInputs.withLock { $0.append(input.data) }
                default:
                    break
                }
            }
        }
        defer {
            client.close()
            peer.close()
            server.cancel()
        }

        let info = VPTerminalSessionInfo.with {
            $0.terminalID = "trm_test"
            $0.rows = 24
            $0.cols = 80
            $0.running = true
            $0.shell = "/bin/zsh"
        }
        let session = TerminalSession(info: info)
        defer { session.detach() }
        session.attach(client: client, rows: 24, cols: 80)

        let deadline = ContinuousClock.now + .seconds(2)
        while receivedInputs.withLock({ $0.count < 3 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let replies = receivedInputs.withLock { $0.map { String(decoding: $0, as: UTF8.self) } }
        #expect(replies.contains(where: { $0.hasPrefix("\u{1B}[") && $0.hasSuffix("R") }))
        #expect(replies.contains("\u{1B}[?62;22c"))
        #expect(replies.contains(where: { $0.hasPrefix("\u{1B}]10;rgb:") }))

        // Calling withEmulator / snapshot must not deadlock after query replies.
        let snap = session.snapshot()
        #expect(snap.rows == 24)
    }

    @Test func terminalGridScrollUpAndResizeAndWordRangeAndCSIParamsDoNotCrash() {
        // 1. Alternate screen & DECSTBM scrollUp with count >= regionRows
        var alt = TerminalGrid(rows: 5, cols: 10, maxScrollback: 0)
        alt.scrollUp(top: 0, bottom: 4, count: 5, blank: .blank)
        alt.scrollUp(top: 4, bottom: 4, count: 1, blank: .blank)
        alt.scrollUp(top: 1, bottom: 3, count: 99, blank: .blank)
        #expect(alt.totalLines == 5)

        // 2. Resize grow -> shrink + widen -> scrollUp ring buffer consistency
        var grid = TerminalGrid(rows: 30, cols: 80, maxScrollback: 100)
        for i in 0..<130 {
            grid.withMutableScreenLine(29) { line in
                line.cells[0] = TerminalCell(codepoint: UInt32(65 + (i % 26)))
            }
            grid.scrollUp(top: 0, bottom: 29, count: 1, blank: .blank)
        }
        var cRow = 29
        var cCol = 0
        grid.resize(newRows: 40, newCols: 80, cursorRow: &cRow, cursorCol: &cCol, blank: .blank)
        cRow = 39
        grid.resize(newRows: 20, newCols: 120, cursorRow: &cRow, cursorCol: &cCol, blank: .blank)
        #expect(grid.totalLines <= grid.rows + grid.maxScrollback)
        grid.scrollUp(top: 0, bottom: 19, count: 1, blank: .blank)
        #expect(grid.line(atScreenRow: 19).cells.count == 120)

        // 3. Orphaned wideContinuation at column 0 via CSI P + wordRange
        let emu = TerminalEmulator(rows: 4, cols: 20)
        emu.feed("中abc\u{1B}[1G\u{1B}[1P")
        let word = emu.activeGrid.wordRange(at: TerminalPoint(row: 0, col: 0))
        #expect(word != nil)

        // 4. Huge CSI parameters must clamp without arithmetic overflow
        emu.feed("\u{1B}[9223372036854775807C\u{1B}[9223372036854775807B\u{1B}[9223372036854775807X")
        #expect(emu.cursorCol < emu.cols)
        #expect(emu.cursorRow < emu.rows)
    }

    @Test func modelsResetCursorOnZeroSeqSnapshot() {
        var shell = ShellModel()
        shell.apply(.with { $0.snapshot = .with { $0.counts = .with { $0.running = 1 } } }, seq: 50)
        #expect(shell.cursor == 50)

        shell.apply(.with { $0.snapshot = .with { $0.counts = .with { $0.running = 0 } } }, seq: 0)
        #expect(shell.cursor == 0)

        let p = VPProject.with { $0.id = "prj_1"; $0.name = "Repo" }
        shell.apply(.with { $0.delta = .with { $0.projects = [p] } }, seq: 1)
        #expect(shell.projects["prj_1"]?.name == "Repo")
        #expect(shell.cursor == 1)

        var thread = ThreadModel()
        thread.apply(.with { $0.snapshot = .with { $0.thread = .with { $0.id = "thr_1" } } }, seq: 50)
        #expect(thread.cursor == 50)

        thread.apply(.with { $0.snapshot = .with { $0.thread = .with { $0.id = "thr_1"; $0.title = "Fresh" } } }, seq: 0)
        #expect(thread.cursor == 0)

        thread.apply(.with { $0.delta = .with { $0.thread = .with { $0.id = "thr_1"; $0.title = "Updated" } } }, seq: 1)
        #expect(thread.thread?.title == "Updated")
        #expect(thread.cursor == 1)
    }

    @Test func oversizedTerminalPasteDoesNotCloseVPClient() async throws {
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        let openHandled = OSAllocatedUnfairLock(initialState: false)
        let server = Task {
            for try await frame in peer.inbound {
                switch frame.kind {
                case .streamOpen:
                    openHandled.withLock { $0 = true }
                case let .request(req):
                    peer.send(.with { $0.response = .with { $0.id = req.id; $0.ok = Data() } })
                default:
                    break
                }
            }
        }
        defer {
            client.close()
            peer.close()
            server.cancel()
        }

        let sid = client.openInput(.surfaceInput, VPSurfaceInputOpen.with { $0.surfaceID = "s" })
        let huge = Data(repeating: 0x41, count: FrameCodec.defaultMaxFrameBytes + 4096)
        client.send(input: sid, VPTerminalInput.with { $0.data = huge })

        let _: VPHostInfo = try await client.call(.hostInfo, VPEmpty(), as: VPHostInfo.self)
        #expect(!client.isClosed)
    }
}
