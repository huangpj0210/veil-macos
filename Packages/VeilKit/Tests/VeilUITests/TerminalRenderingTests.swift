#if os(macOS)
import AppKit
import Metal
import SwiftProtobuf
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilTransport
@testable import VeilUI

@MainActor
@Suite struct TerminalRenderingTests {
    @Test func glyphAtlasRasterizesMonochromeASCIIAndCJKWithNonZeroCoverage() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = TerminalGlyphAtlas(device: device, fontSize: 13, scale: 2)

        for (scalar, span) in [(UInt32(0x41), 1), (UInt32(0x25), 1), (UInt32(0x4E2D), 2)] {
            let entry = try #require(atlas.entry(
                forScalar: scalar,
                grapheme: nil,
                bold: false,
                italic: false,
                cellSpan: span
            ))
            #expect(!entry.isColor)
            let w = Int(entry.pixelW)
            let h = Int(entry.pixelH)
            #expect(w > 0 && h > 0)

            var pixels = [UInt8](repeating: 0, count: w * h)
            atlas.monoTexture.getBytes(
                &pixels,
                bytesPerRow: w,
                from: MTLRegionMake2D(Int(entry.uvX), Int(entry.uvY), w, h),
                mipmapLevel: 0
            )
            let maxCoverage = pixels.max() ?? 0
            #expect(maxCoverage > 128, "Expected visible glyph coverage for scalar \(scalar), got \(maxCoverage)")
        }
    }

    @Test func glyphAtlasRasterizesColorEmoji() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = TerminalGlyphAtlas(device: device, fontSize: 13, scale: 2)
        let emoji = "🚀"
        let scalar = try #require(emoji.unicodeScalars.first).value
        let entry = try #require(atlas.entry(
            forScalar: scalar,
            grapheme: nil,
            bold: false,
            italic: false,
            cellSpan: 2
        ))
        #expect(entry.isColor)
        let w = Int(entry.pixelW)
        let h = Int(entry.pixelH)
        #expect(w > 0 && h > 0)

        var bgra = [UInt8](repeating: 0, count: w * h * 4)
        atlas.colorTexture.getBytes(
            &bgra,
            bytesPerRow: w * 4,
            from: MTLRegionMake2D(Int(entry.uvX), Int(entry.uvY), w, h),
            mipmapLevel: 0
        )
        let maxByte = bgra.max() ?? 0
        #expect(maxByte > 0)
    }

    @Test func terminalViewTracksActiveResponderAndDeliversPrintableKeyDown() async throws {
        _ = NSApplication.shared
        let (endpoint, peer) = InMemoryTransport.pair()
        let client = VPClient(transport: endpoint)
        defer { client.close(); peer.close() }

        let received = LockedBox<[Data]>([])
        let peerTask = Task {
            for try await frame in peer.inbound {
                if case let .streamItem(item) = frame.kind,
                   let input = try? VPTerminalInput(serializedBytes: item.payload),
                   !input.data.isEmpty {
                    received.withLock { $0.append(input.data) }
                }
            }
        }
        defer { peerTask.cancel() }

        let session = TerminalSession(info: .with {
            $0.terminalID = "trm_test"
            $0.running = true
            $0.rows = 24
            $0.cols = 80
        })
        session.attach(client: client)
        defer { session.detach() }

        let view = TerminalNSView(session: session, fontSize: 13)
        defer { view.teardown() }

        #expect(view.acceptsFirstResponder == true)
        view.configure(
            session: session,
            fontSize: 13,
            isActive: false,
            focusToken: 1,
            searchMatches: [],
            currentSearchIndex: -1,
            scrollToMatchToken: 0
        )
        #expect(view.acceptsFirstResponder == false)
        #expect(view.isHidden == true)

        view.configure(
            session: session,
            fontSize: 13,
            isActive: true,
            focusToken: 2,
            searchMatches: [],
            currentSearchIndex: -1,
            scrollToMatchToken: 0
        )
        #expect(view.acceptsFirstResponder == true)
        #expect(view.isHidden == false)

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        #expect(window.makeFirstResponder(view) == true)

        // Ensure doCommand(by:) is safely handled without throwing/beeping.
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))

        let event = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        ))
        view.keyDown(with: event)

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if received.withLock({ $0.contains(Data("a".utf8)) }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(received.withLock { $0.contains(Data("a".utf8)) })
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
#endif
