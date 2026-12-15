import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilHostServices

/// Verifies end-to-end human keyboard input (`KeyInput`) through VP → CDP `Input.dispatchKeyEvent`.
/// Skipped when the built browser kernel is unavailable.
@Suite(.serialized) struct BrowserKeyInputTests {
    @Test func personPressesKeysOverVP() async throws {
        guard let app = BrowserEndToEndTests.kernel else { return }
        let env = Fixture()
        defer {
            try? FileManager.default.removeItem(atPath: env.directory)
            try? FileManager.default.removeItem(atPath: env.socket)
        }
        var configuration = env.configuration()
        configuration.browserApp = app
        let host = try await VeilHost.start(configuration)
        let client = try await env.client()

        let html = """
        <!doctype html><html><head><title>Ready</title></head><body style="margin:0">
        <input id="q" style="position:fixed;left:20px;top:20px;width:240px;height:40px"
               onfocus="if(document.title==='Ready')document.title='focused'"
               oninput="document.title='v:'+this.value"
               onkeydown="if(event.key==='Enter'){document.title='enter:'+this.value}else if(event.key==='x'&&event.code==='KeyX'&&!event.metaKey){document.title='keydown:'+event.key+':'+event.code+':'+event.repeat}else if(event.key==='1'&&event.code==='Numpad1'){document.title='numpad:'+event.keyCode+':'+event.code}">
        </body></html>
        """
        let opened: VPSurfaceOpenResponse = try await client.call(.surfaceOpen, VPSurfaceOpenRequest.with {
            $0.url = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
            $0.width = 640
            $0.height = 480
            $0.scale = 2
        })
        let (watchSID, events) = client.watch(.surfaceWatch, VPSurfaceWatchRequest.with {
            $0.surfaceID = opened.surfaceID
            $0.layer = true
        })
        let waitWatch = ContinuousClock.now + .seconds(10)
        for try await event in events {
            if case let .meta(meta) = event, meta.kind == "layer",
               let layer = try? VPSurfaceLayer(serializedBytes: meta.payload), layer.contextID != 0 {
                break
            }
            if ContinuousClock.now > waitWatch { break }
        }
        let drain = Task { for try await _ in events {} }
        defer {
            drain.cancel()
            client.cancel(stream: watchSID)
        }

        func waitTitle(_ expected: String, limit: Duration = .seconds(5)) async throws -> String {
            var current = ""
            let deadline = ContinuousClock.now + limit
            while ContinuousClock.now < deadline {
                let list: VPSurfaceListResponse = try await client.call(.surfaceList, VPSurfaceListRequest())
                current = list.userPages.first(where: { $0.surfaceID == opened.surfaceID })?.title ?? ""
                if current == expected { return current }
                try await Task.sleep(for: .milliseconds(15))
            }
            return current
        }

        #expect(try await waitTitle("Ready") == "Ready")

        let inputSID = client.openInput(.surfaceInput, VPSurfaceInputOpen.with { $0.surfaceID = opened.surfaceID })
        defer { client.closeInput(inputSID) }

        func sendKey(_ key: String, code: String, nativeKeyCode: UInt32, downText: String = "", modifiers: UInt32 = 0) {
            client.send(input: inputSID, VPSurfaceInputBatch.with {
                $0.events = [
                    .with { $0.key = .with { $0.phase = .down; $0.key = key; $0.code = code; $0.nativeKeyCode = nativeKeyCode; $0.text = downText; $0.modifiers = modifiers } },
                    .with { $0.key = .with { $0.phase = .up; $0.key = key; $0.code = code; $0.nativeKeyCode = nativeKeyCode; $0.text = ""; $0.modifiers = modifiers } },
                ]
            })
        }

        // 1. Click input to focus, then send TextInput "abc".
        let x: Float = 140.0 / 640.0
        let y: Float = 40.0 / 480.0
        client.send(input: inputSID, VPSurfaceInputBatch.with {
            $0.events = [
                .with { $0.pointer = .with { $0.phase = .move; $0.x = x; $0.y = y; $0.clicks = 1 } },
                .with { $0.pointer = .with { $0.phase = .down; $0.x = x; $0.y = y; $0.button = 0; $0.clicks = 1 } },
                .with { $0.pointer = .with { $0.phase = .up; $0.x = x; $0.y = y; $0.button = 0; $0.clicks = 1 } },
            ]
        })
        #expect(try await waitTitle("focused") == "focused")
        client.send(input: inputSID, VPSurfaceInputBatch.with {
            $0.events = [.with { $0.text = .with { $0.text = "abc" } }]
        })
        #expect(try await waitTitle("v:abc") == "v:abc")

        // 2. Backspace -> "ab"
        sendKey("Backspace", code: "Backspace", nativeKeyCode: 51)
        #expect(try await waitTitle("v:ab") == "v:ab")

        // 3. ArrowLeft + TextInput "X" -> "aXb"
        sendKey("ArrowLeft", code: "ArrowLeft", nativeKeyCode: 123)
        client.send(input: inputSID, VPSurfaceInputBatch.with {
            $0.events = [.with { $0.text = .with { $0.text = "X" } }]
        })
        #expect(try await waitTitle("v:aXb") == "v:aXb")

        // 4. Cmd+A (modifiers = 8) + Backspace -> ""
        sendKey("a", code: "KeyA", nativeKeyCode: 0, modifiers: 8)
        sendKey("Backspace", code: "Backspace", nativeKeyCode: 51)
        #expect(try await waitTitle("v:") == "v:")

        // 5. TextInput "ok" + Enter (down text "\r") -> "enter:ok"
        client.send(input: inputSID, VPSurfaceInputBatch.with {
            $0.events = [.with { $0.text = .with { $0.text = "ok" } }]
        })
        #expect(try await waitTitle("v:ok") == "v:ok")
        sendKey("Enter", code: "Enter", nativeKeyCode: 36, downText: "\r")
        #expect(try await waitTitle("enter:ok") == "enter:ok")

        sendKey("x", code: "KeyX", nativeKeyCode: 7)
        #expect(try await waitTitle("keydown:x:KeyX:false") == "keydown:x:KeyX:false")

        sendKey("1", code: "Numpad1", nativeKeyCode: 83)
        #expect(try await waitTitle("numpad:97:Numpad1") == "numpad:97:Numpad1")

        client.close()
        await host.shutdown()
    }
}
