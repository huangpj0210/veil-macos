import Foundation
import os
import Testing
import VeilEngine
@testable import VeilSurfaces
import VeilSystem

/// Drives the browser tools against the real kernel (`make browser` builds it).
/// Skipped when the kernel has not been built on this machine.
enum Kernel {
    static var appPath: String? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let path = ProcessInfo.processInfo.environment["VEIL_BROWSER_APP"] ?? root.appendingPathComponent(".build/browser/veil-browser.app").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }
}

struct Fixture {
    static let index = """
    <!doctype html><html><head><title>Veil fixture</title></head><body>
    <h1>Veil fixture</h1>
    <nav aria-label="Primary"><a href="/second.html">Second page</a> <a href="/popup.html" target="_blank">Open popup</a></nav>
    <form aria-label="Sign in form" onsubmit="event.preventDefault(); document.getElementById('status').textContent = 'saved ' + this.email.value">
      <label>Email <input name="email" placeholder="you@example.com"></label>
      <label>Password <input name="pw" type="password" value="hunter2"></label>
      <label><input type="checkbox" name="remember"> Remember me</label>
      <select name="month" aria-label="Month"><option>--</option><option>October</option></select>
      <button>Save changes</button>
      <button type="button" disabled>Disabled action</button>
      <button type="button" onclick="alert('hello from page')">Show alert</button>
      <button type="button" data-testid="count" onclick="this.textContent = 'Clicked ' + (++window.n || (window.n = 1))">Count clicks</button>
    </form>
    <div role="status" id="status">idle</div>
    <div style="height:1500px"></div>
    <button type="button" onclick="document.getElementById('status').textContent='bottom'">Bottom button</button>
    </body></html>
    """

    let server: LoopbackHTTPServer
    var base: String { "http://127.0.0.1:\(server.port)" }

    init() throws {
        server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/", "/index.html": .text(200, Fixture.index, type: "text/html")
            case "/second.html": .text(200, "<!doctype html><title>Second</title><p>Second page</p>", type: "text/html")
            case "/popup.html": .text(200, "<!doctype html><title>Popup page</title><p>Popup</p>", type: "text/html")
            default: .text(404, "missing")
            }
        }
    }
}

final class Harness: Sendable {
    let directory: String
    let processor: CommandProcessor
    let service: BrowserService
    let thread: ThreadID
    let access: SurfaceAccessStore

    init(app: String, runtimeMode: RuntimeMode = .autoAcceptEdits) async throws {
        directory = NSTemporaryDirectory() + "veil-browser-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory + "/project", withIntermediateDirectories: true)
        let store = try EngineStore(path: directory + "/host.sqlite")
        access = SurfaceAccessStore(store: store)
        try access.setModes(SurfaceAccessModes(browser: .allow, device: .ask))
        processor = try CommandProcessor(store: store, config: EngineConfig(worktreesRoot: directory + "/wt", scratchRoot: directory + "/scratch"),
                                         bootID: "test", effects: nil)
        let instance = InstanceID.make()
        let modes: Set<RuntimeMode> = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
        try await processor.submit(.upsertInstances([InstanceRecord(id: instance, driver: "replay", authMode: .vendorCLI, state: .ready,
                                                                   capabilities: Capabilities(permissionModes: modes), models: [])]))
        let project = try await processor.submit(.addProject(rootPath: directory + "/project", name: "fixture", git: GitInfo(isRepository: false)))
        guard case let .project(projectID, _) = project.result else { throw CancellationError() }
        let created = try await processor.submit(.createThread(NewThread(projectID: projectID, workspaceMode: .main,
                                                                         selection: ModelSelection(instance: instance), runtimeMode: runtimeMode)))
        guard case let .thread(threadID, _) = created.result else { throw CancellationError() }
        thread = threadID
        service = BrowserService(configuration: BrowserKernelConfiguration(appPath: app, rootDirectory: directory + "/browser",
                                                                           downloadsDirectory: directory + "/downloads"),
                                 processor: processor, environment: { ProcessInfo.processInfo.environment }, humanQuiet: .milliseconds(300),
                                 handoffWait: .seconds(3), accessStore: SurfaceAccessStore(store: store))
    }

    func call(_ tool: String, _ arguments: JSON = [:]) async -> BrowserToolResult { await service.callTool(tool, arguments: arguments, thread: thread) }

    func shutdown() async {
        await service.shutdown()
        try? FileManager.default.removeItem(atPath: directory)
    }
}

@Suite(.serialized) struct BrowserToolTests {
    @Test func lateViewerUpdatesAfterKernelShutdownAreIgnored() async throws {
        guard let app = Kernel.appPath else { return }
        let harness = try await Harness(app: app)
        let kernel = try await harness.service.kernel()
        await kernel.shutdown()
        // A coalesced resize or watch cancellation can outlive the kernel.
        kernel.control(["op": "resize", "page": 1, "width": 600, "height": 480])
        kernel.control(["op": "stream", "page": 1, "on": false])
        await kernel.shutdown() // Drain any late writes before the test exits.
        #expect(kernel.process.exitStatus != nil)
        await harness.shutdown()
    }


    @Test func kernelExitDoesNotWaitForGrandchildrenHoldingStdout() async throws {
        let directory = NSTemporaryDirectory() + "veil-fake-kernel-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let executable = directory + "/fake-browser.app/Contents/MacOS/veil-browser"
        try FileManager.default.createDirectory(atPath: executable.replacingOccurrences(of: "/veil-browser", with: ""), withIntermediateDirectories: true)
        let script = """
        #!/usr/bin/env python3
        import json, struct, subprocess, sys

        payload = json.dumps({"ev": "ready", "layer": False}).encode()
        body = bytes([0x81]) + payload
        sys.stdout.buffer.write(struct.pack(">I", len(body)) + body)
        sys.stdout.buffer.flush()
        subprocess.Popen(["/bin/sleep", "2"], stdout=sys.stdout, stderr=subprocess.DEVNULL)
        """
        try script.write(toFile: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)

        let exited = OSAllocatedUnfairLock(initialState: Int32?.none)
        let kernel = try await BrowserKernel.launch(
            BrowserKernelConfiguration(appPath: directory + "/fake-browser.app", rootDirectory: directory + "/root", downloadsDirectory: directory + "/downloads"),
            handlers: KernelHandlers(
                event: { _, _ in },
                devtools: { _, _, _ in },
                video: { _, _ in },
                exited: { status, _ in exited.withLock { $0 = status } }
            ),
            environment: ProcessInfo.processInfo.environment
        )
        let deadline = ContinuousClock.now + .seconds(1)
        while exited.withLock({ $0 == nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(exited.withLock { $0 } != nil)
        _ = kernel
    }


    @Test func materializeJoinsInFlightEvenAfterThePageIsRegistered() async throws {
        let harness = try await Harness(app: "/nonexistent-veil-browser.app")
        defer { Task { await harness.shutdown() } }
        let surface = SurfaceID.make()
        let channel = DevToolsChannel(page: 1) { _ in }
        let partial = LivePage(surface: surface, kernelPage: 1, driver: PageDriver(page: 1, channel: channel))
        harness.service.state.withLock {
            $0.pages[surface] = partial
            $0.materializing[surface] = Task<LivePage, any Error> {
                try await Task.sleep(for: .milliseconds(150))
                return partial
            }
        }

        let started = ContinuousClock.now
        let page = try await harness.service.materialize(surface, url: "about:blank", consoleCapture: false, policy: [:])
        #expect(page === partial)
        let elapsed = started.duration(to: .now)
        let elapsedMs = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        #expect(elapsedMs >= 100)
        await harness.shutdown()
    }


    @Test func failedInitialMaterializeClosesThePageRecord() async throws {
        let harness = try await Harness(app: "/nonexistent-veil-browser.app")
        defer { Task { await harness.shutdown() } }

        await #expect(throws: KernelError.self) {
            _ = try await harness.service.openForPerson(thread: nil, url: "about:blank")
        }
        var openPages = await harness.processor.read { $0.browserPages.values.filter { $0.status == .open } }
        #expect(openPages.isEmpty)

        let opened = await harness.call("veil_browser_open", ["url": JSON("about:blank"), "show": false])
        #expect(opened.isError)
        openPages = await harness.processor.read { $0.browserPages.values.filter { $0.status == .open } }
        #expect(openPages.isEmpty)
        await harness.shutdown()
    }


    @Test func ensureLiveDiscardsZombiePageWhoseKernelIsGone() async throws {
        let harness = try await Harness(app: "/nonexistent-veil-browser.app")
        defer { Task { await harness.shutdown() } }
        let surface = SurfaceID.make()
        _ = try await harness.processor.submit(.browser(.pageOpened(BrowserPageSeed(id: surface, threadID: nil, origin: .user, url: "about:blank"))))
        let channel = DevToolsChannel(page: 1) { _ in }
        let zombie = LivePage(surface: surface, kernelPage: 1, driver: PageDriver(page: 1, channel: channel),
                              kernelStamp: ProcessStamp(pid: 900_003, startSeconds: 3, startMicros: 3))
        harness.service.state.withLock {
            $0.pages[surface] = zombie
            $0.byKernel[BrowserService.State.KernelPageKey(stamp: zombie.kernelStamp, page: 1)] = zombie
        }

        do {
            _ = try await harness.service.ensureLive(surface)
            Issue.record("ensureLive should fail because the test browser is not installed")
        } catch {}
        #expect(harness.service.live(surface) == nil)
        let record = await harness.processor.read { $0.browserPages[surface] }
        #expect(record?.status == .open)
        await harness.shutdown()
    }

    @Test func kernelExitOnlyDetachesPagesFromThatKernelGeneration() async throws {
        let harness = try await Harness(app: "/nonexistent-veil-browser.app")
        defer { Task { await harness.shutdown() } }

        let oldStamp = ProcessStamp(pid: 900_001, startSeconds: 1, startMicros: 1)
        let newStamp = ProcessStamp(pid: 900_002, startSeconds: 2, startMicros: 2)
        let oldSurface = SurfaceID.make()
        let newSurface = SurfaceID.make()
        let oldChannel = DevToolsChannel(page: 1) { _ in }
        let newChannel = DevToolsChannel(page: 1) { _ in }
        let oldPage = LivePage(surface: oldSurface, kernelPage: 1, driver: PageDriver(page: 1, channel: oldChannel), kernelStamp: oldStamp)
        let newPage = LivePage(surface: newSurface, kernelPage: 1, driver: PageDriver(page: 1, channel: newChannel), kernelStamp: newStamp)
        harness.service.state.withLock {
            $0.pages[oldSurface] = oldPage
            $0.pages[newSurface] = newPage
            $0.byKernel[BrowserService.State.KernelPageKey(stamp: oldStamp, page: 1)] = oldPage
            $0.byKernel[BrowserService.State.KernelPageKey(stamp: newStamp, page: 1)] = newPage
        }

        harness.service.kernelExited(0, kernelStamp: oldStamp)
        #expect(harness.service.live(oldSurface) == nil)
        #expect(harness.service.live(newSurface) === newPage)
        let mappedNewPage = harness.service.state.withLock { $0.byKernel[BrowserService.State.KernelPageKey(stamp: newStamp, page: 1)] }
        #expect(mappedNewPage === newPage)

        harness.service.kernelExited(0, kernelStamp: newStamp)
        #expect(harness.service.live(newSurface) == nil)
        await harness.shutdown()
    }

    @Test func snapshotActAndFinish() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        let harness = try await Harness(app: app)
        defer { fixture.server.stop() }

        let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
        #expect(opened.isError == false, "\(opened.json)")
        let snapshot = opened.text ?? ""
        #expect(snapshot.hasPrefix("[p1 \"Veil fixture\" | pages: p1* | epoch "))
        #expect(snapshot.contains("heading \"Veil fixture\" [level=1]"))
        #expect(snapshot.contains("textbox \"Email\" [@"))
        #expect(snapshot.contains("placeholder=\"you@example.com\""))
        #expect(snapshot.contains("password, value=•••"))
        #expect(!snapshot.contains("hunter2"))
        #expect(snapshot.contains("button \"Disabled action\" [@") && snapshot.contains("disabled"))
        #expect(snapshot.contains("link \"Open popup\"") && snapshot.contains("newtab"))
        #expect(snapshot.contains("more below"))
        let epoch = opened.json["epoch"]?.int ?? 0

        // A batch: fill, tick, select, submit, then wait for the result.
        let acted = await harness.call("veil_browser_act", ["page": "p1", "epoch": JSON(epoch), "steps": [
            ["fill": ["target": "role=textbox[name=\"Email\"]", "text": "user@example.com"]],
            ["click": ["target": "role=checkbox[name=\"Remember me\"]", "label": "Tick remember me"]],
            ["select": ["target": "role=combobox[name=\"Month\"]", "values": ["October"]]],
            ["click": ["target": "role=button[name=\"Save changes\"]"]],
            ["wait": ["for": "text=\"saved user@example.com\""]],
        ]])
        #expect(acted.isError == false, "\(acted.json)")
        #expect(acted.json["receipts"]?.array?.count == 5)
        #expect(acted.text?.contains("checkbox \"Remember me\" [@") == true && acted.text?.contains("checked") == true)
        #expect(acted.text?.contains("value=\"user@example.com\"") == true)

        // A viewer resizing the page keeps its state.
        let surface = await harness.processor.read { state in state.browserPages.values.first { $0.label == "p1" }?.id }
        try await harness.service.configure(surface!, width: 600, height: 700, scale: 2, zoom: nil)
        try await Task.sleep(for: .milliseconds(500))
        let resized = await harness.call("veil_browser_snapshot")
        #expect(resized.text?.contains("value=\"user@example.com\"") == true, "\(resized.text ?? "")")

        // Errors carry what the agent needs next.
        let ambiguous = await harness.call("veil_browser_act", ["epoch": JSON(epoch), "steps": [["click": ["target": "css=button"]]]])
        #expect(ambiguous.json["failed"]?["code"]?.string == "ambiguous_match")
        #expect((ambiguous.json["failed"]?["candidates"]?.array?.count ?? 0) == 3)
        let disabled = await harness.call("veil_browser_act", ["epoch": JSON(epoch), "steps": [["click": ["target": "role=button[name=\"Disabled action\"]", "timeoutMs": 400]]]])
        #expect(disabled.json["failed"]?["code"]?.string == "not_actionable")
        #expect(disabled.json["failed"]?["reason"]?.string == "disabled")
        let missing = await harness.call("veil_browser_act", ["epoch": JSON(epoch), "steps": [["click": ["target": "css=#nope"]]]])
        #expect(missing.json["failed"]?["code"]?.string == "no_match")
        let stale = await harness.call("veil_browser_act", ["epoch": JSON(epoch + 5), "steps": [["click": ["target": "testid=count"]]]])
        #expect(stale.json["error"]?["code"]?.string == "stale_snapshot")

        // Scrolling to an element below the viewport uses real wheel input.
        let bottom = await harness.call("veil_browser_act", ["epoch": JSON(epoch), "steps": [
            ["click": ["target": "role=button[name=\"Bottom button\"]"]], ["wait": ["for": "text=\"bottom\""]],
        ]])
        #expect(bottom.isError == false, "\(bottom.json)")

        // A dialog is a receipt; the next step answers it.
        let dialog = await harness.call("veil_browser_act", ["epoch": JSON(epoch), "steps": [["click": ["target": "role=button[name=\"Show alert\"]"]]]])
        #expect(dialog.json["receipts"]?[0]?["dialog"]?["message"]?.string == "hello from page", "\(dialog.json)")
        let blocked = await harness.call("veil_browser_snapshot")
        #expect(blocked.json["error"]?["code"]?.string == "dialog_open")
        let answered = await harness.call("veil_browser_act", ["epoch": JSON(epoch), "steps": [["dialog": ["accept": true]]]])
        #expect(answered.isError == false, "\(answered.json)")

        // A popup opened by an action joins the task space with a label.
        let popup = await harness.call("veil_browser_act", ["epoch": JSON(epoch), "steps": [["click": ["target": "role=link[name=\"Open popup\"]"]]], "snapshot": "none"])
        #expect(popup.json["receipts"]?[0]?["popups"]?[0]?["page"]?.string == "p2", "\(popup.json)")
        let pages = await harness.call("veil_browser_pages")
        #expect(pages.json["pages"]?.array?.count == 2)

        // Finish keeps p2 and closes p1.
        let finished = await harness.call("veil_browser_finish", ["keep": ["p2"]])
        #expect(finished.json["closed"] == ["p1"], "\(finished.json)")
        #expect(finished.json["kept"] == ["p2"])
        await harness.shutdown()
    }

    @Test func takeoverIsAHardStopAndHandBackResumes() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        let harness = try await Harness(app: app)
        defer { fixture.server.stop() }
        let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
        #expect(opened.isError == false)

        try await harness.service.control(thread: harness.thread, action: "takeover", activePage: nil)
        let refused = await harness.call("veil_browser_snapshot")
        #expect(refused.json["error"]?["code"]?.string == "control_taken")
        #expect(refused.json["snapshot"] == nil)
        #expect(refused.text?.contains("hard stop") == true)
        let space = await harness.processor.read { $0.browserSpaces[harness.thread] }
        #expect(space?.waitingHandback == true)

        try await harness.service.control(thread: harness.thread, action: "return", activePage: nil)
        let after = await harness.call("veil_browser_snapshot")
        #expect(after.isError == false)
        #expect((after.json["epoch"]?.int ?? 0) > (opened.json["epoch"]?.int ?? 0))
        await harness.shutdown()
    }

    @Test func locatorUnescapesBackslashesAndQuotes() throws {
        let role = try Locator.parse(#"role=button[name="Save \\ \"Draft\""]"#)
        #expect(role == .role("button", name: #"Save \ "Draft""#, exact: true))
        let text = try Locator.parse(#"text="Path \\ \"OK\"""#)
        #expect(text == .text(#"Path \ "OK""#, exact: true))
    }

    @Test func uploadRejectsSymlinkEscapingWorkspace() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        let harness = try await Harness(app: app)
        defer { fixture.server.stop() }

        let outside = harness.directory + "/secret.txt"
        FileManager.default.createFile(atPath: outside, contents: Data("secret".utf8))
        let link = harness.directory + "/project/escape.txt"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: outside)

        let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
        #expect(opened.isError == false)
        let epoch = opened.json["epoch"]?.int ?? 0
        let upload = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "steps": [["upload": ["target": "role=textbox[name=\"Email\"]", "files": ["escape.txt"]]]],
        ])
        #expect(upload.json["failed"]?["code"]?.string == "invalid_argument", "\(upload.json)")
        #expect(upload.json["failed"]?["field"]?.string == "files")
        await harness.shutdown()
    }

    @Test func waitExprAwaitsPromisesAndReportsExceptions() async throws {
        guard let app = Kernel.appPath else { return }
        let fixture = try Fixture()
        let harness = try await Harness(app: app, runtimeMode: .fullAccess)
        defer { fixture.server.stop() }

        let opened = await harness.call("veil_browser_open", ["url": JSON(fixture.base + "/index.html")])
        #expect(opened.isError == false)
        let epoch = opened.json["epoch"]?.int ?? 0

        // 1. Promise resolving to false must NOT satisfy wait.expr synchronously; it waits until the Promise resolves truthy.
        let arm = await harness.call("veil_browser_eval", [
            "script": "window.__asyncReady = false; setTimeout(() => { window.__asyncReady = true; }, 260); return true;",
        ])
        #expect(arm.isError == false, "\(arm.json)")

        let awaited = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "snapshot": "none",
            "steps": [[
                "wait": [
                    "expr": "new Promise(r => setTimeout(() => r(window.__asyncReady === true), 30));",
                    "timeoutMs": 3000,
                ],
            ]],
        ])
        #expect(awaited.isError == false, "\(awaited.json)")
        #expect((awaited.json["receipts"]?[0]?["ms"]?.int ?? 0) >= 200, "\(awaited.json)")

        // 2. SyntaxError fails immediately with invalid_argument instead of polling until timeout.
        let badSyntax = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "snapshot": "none",
            "steps": [["wait": ["expr": "function(", "timeoutMs": 5000]]],
        ])
        #expect(badSyntax.isError == true)
        #expect(badSyntax.json["failed"]?["code"]?.string == "invalid_argument", "\(badSyntax.json)")
        #expect(badSyntax.json["failed"]?["field"]?.string == "expr")
        #expect(badSyntax.json["failed"]?["exception"]?.string?.contains("SyntaxError") == true)

        // 3. Runtime TypeError that persists until deadline attaches `exception` to the timeout details.
        let missingVideo = await harness.call("veil_browser_act", [
            "epoch": JSON(epoch),
            "snapshot": "none",
            "steps": [[
                "wait": [
                    "expr": "document.querySelectorAll('video')[99].currentTime > 25",
                    "timeoutMs": 350,
                ],
            ]],
        ])
        #expect(missingVideo.isError == true)
        #expect(missingVideo.json["failed"]?["code"]?.string == "timeout", "\(missingVideo.json)")
        #expect(missingVideo.json["failed"]?["exception"]?.string?.contains("TypeError") == true, "\(missingVideo.json)")

        await harness.shutdown()
    }

    @Test func embeddedKernelStaysBackgroundOnlyInsideForegroundBundle() async throws {
        guard let app = Kernel.appPath else { return }
        let root = NSTemporaryDirectory() + "veil-foreground-host-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: root) }

        let bundle = root + "/ForegroundHost.app"
        let contents = bundle + "/Contents"
        let macOS = contents + "/MacOS"
        try FileManager.default.createDirectory(atPath: macOS, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key>
            <string>ForegroundHost</string>
            <key>CFBundleIdentifier</key>
            <string>com.veildawn.veil.test.foreground</string>
            <key>CFBundleInfoDictionaryVersion</key>
            <string>6.0</string>
            <key>CFBundlePackageType</key>
            <string>APPL</string>
        </dict>
        </plist>
        """
        try plist.write(toFile: contents + "/Info.plist", atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(atPath: app + "/Contents/MacOS/veil-browser", toPath: macOS + "/veil-browser")
        try FileManager.default.copyItem(atPath: app + "/Contents/Frameworks", toPath: contents + "/Frameworks")

        let created = OSAllocatedUnfairLock(initialState: false)
        let configuration = BrowserKernelConfiguration(
            appPath: bundle,
            rootDirectory: root + "/profiles",
            downloadsDirectory: root + "/downloads"
        )
        let kernel = try await BrowserKernel.launch(
            configuration,
            handlers: KernelHandlers(
                event: { event, _ in
                    if event["ev"]?.string == "created" { created.withLock { $0 = true } }
                },
                devtools: { _, _, _ in },
                video: { _, _ in },
                exited: { _, _ in }
            ),
            environment: ProcessInfo.processInfo.environment
        )
        do {
            kernel.control(["op": "create", "page": 1, "url": "about:blank"])
            let deadline = ContinuousClock.now + .seconds(15)
            while !created.withLock({ $0 }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(created.withLock { $0 })

            let lsappinfo = Process()
            lsappinfo.executableURL = URL(fileURLWithPath: "/usr/bin/lsappinfo")
            lsappinfo.arguments = ["info", "-only", "ApplicationType", "-app", String(kernel.process.pid)]
            let stdout = Pipe()
            lsappinfo.standardOutput = stdout
            try lsappinfo.run()
            lsappinfo.waitUntilExit()
            let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(lsappinfo.terminationStatus == 0, "lsappinfo failed: \(output)")
            #expect(output.contains("\"BackgroundOnly\""), "unexpected lsappinfo output: \(output)")
            #expect(!output.contains("Foreground"), "kernel registered as foreground app: \(output)")
            await kernel.shutdown()
        } catch {
            await kernel.shutdown()
            throw error
        }
    }
}
