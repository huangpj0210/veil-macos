import Foundation
import Testing
import VeilProtocol
import VeilSystem
@testable import VeilHostServices

struct SetupInteractionTests {
    @Test func onlyApprovedUpdatePromptsOnce() {
        var engine = SetupInteractionEngine()
        engine.feed(Data("\u{1b}[32mProceed with up".utf8))
        #expect(engine.decide(update: true) == .show(.none))
        engine.feed(Data("date? [Y/n]\u{1b}[0m ".utf8))
        #expect(engine.decide(update: false) == .show(.confirm))
        #expect(engine.decide(update: true) == .reply("y\r"))
        #expect(engine.decide(update: true) == .show(.confirm))
        engine.feed(Data("\r\nOverwrite config? [Y/n]".utf8))
        #expect(engine.decide(update: true) == .show(.confirm))
        engine.feed(Data("\r\nPress Enter to continue".utf8))
        #expect(engine.decide(update: true) == .show(.terminal))
        engine.feed(Data("\r\nUpdate complete. Press Enter to exit".utf8))
        #expect(engine.decide(update: true) == .reply("\r"))
    }

    @Test func manualAndSensitiveInput() {
        var engine = SetupInteractionEngine()
        engine.manual = true
        engine.feed(Data("Update now? [Y/n]".utf8))
        #expect(engine.decide(update: true) == .show(.confirm))
        engine.feed(Data("\nEnter profile name: ".utf8))
        #expect(engine.decide(update: false) == .show(.line))
        engine.feed(Data("\nPassword: ".utf8))
        #expect(engine.decide(update: false) == .show(.terminal))
        engine.feed(Data("\nUpdate now? [Y/n]\r\n".utf8))
        #expect(engine.decide(update: true) == .show(.none))
    }
}

extension SetupInteractionTests {
    @Test func cursorModesAndRedrawsAreNotQuestions() {
        var engine = SetupInteractionEngine()
        for row in ["\u{1b}[?", "25l", "\r\u{1b}[2K", "\u{1b}[?25h", "50.1MB/83.7MB - Downloading v3000.17.20 (19s)", "\r\u{1b}[?2026h"] {
            engine.feed(Data(row.utf8))
            #expect(engine.decide(update: true) == .show(.none))
        }
        engine.feed(Data("\n\u{1b}[?25lContinue with update? (Y/n)\u{1b}[?25h".utf8))
        #expect(engine.decide(update: true) == .reply("y\r"))
        engine.feed(Data("\nOverwrite existing files? [Y/n]".utf8))
        #expect(engine.decide(update: true) == .show(.confirm))
    }

    private var pi: VPSetupFlow {
        .with {
            $0.driver = "pi"; $0.action = .install; $0.stepAction = .install
            $0.command = "curl -fsSL https://pi.dev/install.sh | sh"
        }
    }

    private var menu: String {
        "\u{1b}[1mChoose an action:\u{1b}[0m\r\n\r\n  \u{1b}[36my   \u{1b}[0m Install Pi (default)\r\n  n    Do nothing\r\n"
    }

    @Test func piConsumesOneRawKeyThenDeclinesLaunchAsALine() {
        var engine = SetupInteractionEngine(flow: pi)
        for byte in menu.utf8 { engine.feed(Data([byte])) }
        #expect(engine.decide(update: false) == .reply("y"))
        #expect(engine.decide(update: false) == .show(.terminal))
        engine.feed(Data("Will install Pi.\r\nPi was installed successfully.\r\n\r\nStart pi now? [Y/n] ".utf8))
        #expect(engine.decide(update: false) == .reply("n\r"))
        #expect(engine.decide(update: false) == .show(.confirm))
    }

    @Test func piMustNotApproveOtherChoicesOrCommands() {
        for choice in ["Reinstall Pi", "Install Pi alongside it", "Migrate Pi", "Uninstall Pi", "Accept terms", "Overwrite configuration"] {
            var engine = SetupInteractionEngine(flow: pi)
            engine.feed(Data(menu.replacingOccurrences(of: "Install Pi", with: choice).utf8))
            #expect(engine.decide(update: false) == .show(.terminal))
        }
        for prompt in ["Log in now?", "Install Node.js?", "Accept terms?", "Grant access?", "Overwrite?"] {
            var engine = SetupInteractionEngine(flow: pi)
            engine.feed(Data((menu + prompt + " [Y/n]").utf8))
            #expect(engine.decide(update: false) == .show(.confirm))
        }
        for mode in 0...3 {
            var state = pi
            if mode == 0 { state.command += " --other" }
            if mode == 1 { state.stepAction = .login }
            if mode == 2 { state.driver = "other" }
            var engine = SetupInteractionEngine(flow: state)
            engine.manual = mode == 3
            engine.feed(Data(menu.utf8))
            if case .reply = engine.decide(update: false) { Issue.record("Unexpected install approval") }
            engine.feed(Data("Start pi now? [Y/n] ".utf8))
            #expect(engine.decide(update: false) == .show(.confirm))
        }
    }

    @Test func kimiRequiresExactSelectedNativeUpdate() {
        let state = VPSetupFlow.with {
            $0.driver = "kimi"; $0.action = .update; $0.stepAction = .update; $0.command = "kimi upgrade --yes"
        }
        let text = """
        Current  0.37.2
        Target  2.10.0
        Source  native
        Command  curl -fsSL https://code.kimi.com/kimi-code/install.sh | bash
        ↑↓ choose · Enter confirm · Esc continue
        \u{1b}[32m> Install update now (2.10.0)\u{1b}[0m
          Continue with current version
        """
        var engine = SetupInteractionEngine(flow: state)
        for part in text.split(separator: "\n") {
            engine.feed(Data((part + "\r\n").utf8))
        }
        #expect(engine.decide(update: true) == .reply("\r"))
        #expect(engine.decide(update: true) == .show(.terminal))
        for (a, b) in [("native","npm"), ("code.kimi.com","other.test"), ("Target  2.10.0","Target 2.11.0"),
                       ("> Install","  Install"), ("  Continue","> Continue"), ("| bash","| bash --other")] {
            var other = SetupInteractionEngine(flow: state)
            other.feed(Data(text.replacingOccurrences(of: a, with: b).utf8))
            #expect(other.decide(update: true) == .show(.terminal))
        }
        var extra = SetupInteractionEngine(flow: state)
        extra.feed(Data((text + "\nAccept terms? [Y/n]").utf8))
        #expect(extra.decide(update: true) == .show(.confirm))
    }
}

extension SetupInteractionTests {
    /// Local fixture only. An extra CR after the raw choice would accept the
    /// default launch and make the second read return an empty string.
    @Test func rawInstallThenLinePromptOnIsolatedPTY() async throws {
        let script = #"""
        stty -icanon -echo min 1 time 0
        printf 'Choose an action:\n\n  y    Install Pi (default)\n  n    Do nothing\n'
        choice=$(dd bs=1 count=1 2>/dev/null)
        stty icanon
        [ "$choice" = y ] || exit 21
        printf 'Pi was installed successfully.\n\nStart pi now? [Y/n] '
        IFS= read -r launch || exit 22
        [ "$launch" = n ] || exit 23
        """#
        let process = try PseudoTerminalProcess(executable: "/bin/sh", arguments: ["-c", script],
                                                environment: ["PATH": "/usr/bin:/bin"], directory: nil)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await process.terminate()
        }
        defer { timeout.cancel() }
        var engine = SetupInteractionEngine(flow: pi)
        var replies: [String] = []
        for await chunk in process.output {
            engine.feed(chunk)
            if case .reply(let bytes) = engine.decide(update: false) {
                replies.append(bytes)
                process.write(Data(bytes.utf8))
            }
        }
        let code = await process.wait()
        #expect(code == 0)
        #expect(replies == ["y", "n\r"])
    }
}
