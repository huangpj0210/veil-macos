import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct AgentUpdateProgressTests {
    private var flow: VPSetupFlow {
        .with { $0.action = .update; $0.phase = .running; $0.step = 1; $0.acceptsInput = true }
    }

    @Test func splitOutputAndVerification() {
        var progress = AgentSetupProgress(provider: .with { $0.version = "1.5.26" })
        var screen = TerminalScreen()
        screen.feed(Data("\u{1B}[32mFound new version 1.5.".utf8))
        progress.observe(screen.lines, command: "agy update")
        #expect(progress.target.isEmpty)
        screen.feed(Data("31.\u{1B}[0m\r\nDownloading update...".utf8))
        progress.observe(screen.lines, command: "agy update")
        #expect(progress.current == "1.5.26")
        #expect(progress.target == "1.5.31")
        var event = flow
        #expect(progress.stage(for: event) == .downloading)
        event.promptID = "test"
        progress.receive(.with { $0.flow = event; $0.output = Data("\r\nProceed?".utf8) }, screen: &screen)
        for interaction in [VPSetupInteraction.line, .confirm, .terminal] {
            event.interaction = interaction
            #expect(progress.stage(for: event) == .input)
        }
        event.phase = .verifying
        #expect(progress.stage(for: event) == .verifying)
        event.phase = .failed
        #expect(progress.stage(for: event) == .failed)
        event.phase = .cancelled
        #expect(progress.stage(for: event) == .cancelled)
        event.phase = .succeeded
        #expect(progress.stage(for: event) == .succeeded)
    }

    @Test func onlyHostEventsFinishAnUpdate() {
        var progress = AgentSetupProgress()
        var event = flow
        event.step = 0
        #expect(progress.stage(for: event) == .starting)
        event.step = 1
        progress.observe(["Checking for updates…", "download error 1.2.3"], command: "agy update")
        #expect(progress.stage(for: event) == .checking)
        #expect(progress.target.isEmpty)
        progress.observe(["Downloading update...", "Update complete. Press enter to exit"], command: "agy update")
        #expect(progress.stage(for: event) == .downloading)
        event.interaction = .confirm
        event.acceptsInput = false
        #expect(progress.stage(for: event) == .downloading)
        event.phase = .idle
        #expect(progress.stage(for: event) == nil)
    }

    @Test func redrawAndNewFlow() {
        var progress = AgentSetupProgress(provider: .with { $0.availableVersion = "1.5.29" })
        var screen = TerminalScreen()
        screen.feed(Data("Found new version 1.5.31.\r\nDownloading update...\r\u{1B}[KInstalling update...".utf8))
        progress.observe(screen.lastLines(3), command: "agy update")
        #expect(progress.target == "1.5.31")
        #expect(progress.stage(for: flow) == .installing)
        progress = AgentSetupProgress()
        #expect(progress.target.isEmpty)
        #expect(progress.stage(for: flow) == .running)
    }

    @Test func catalogAndFallbacks() {
        var progress = AgentSetupProgress(provider: .with {
            $0.version = "2.1.332"; $0.availableVersion = "2.1.340"; $0.availableVersionChecked = true
        })
        progress.observe(["Found new version 3.4.5.", "https://example.org/4.5.6", "100% done"], command: "claude update")
        #expect(progress.current == "2.1.332")
        #expect(progress.target == "2.1.340")
        #expect(progress.stage(for: flow) == .running)
        progress = AgentSetupProgress(provider: .with { $0.installedAppVersion = "4.2.0"; $0.version = "1.0" })
        #expect(progress.current == "4.2.0")
        progress.observe(["==> Downloading pkg", "==> Pouring pkg"], command: "brew upgrade pkg")
        #expect(progress.stage(for: flow) == .installing)
        #expect(progress.target.isEmpty)
        var other = flow
        other.action = .login
        #expect(progress.stage(for: other) == nil)
        #expect(AgentSetupProgress().current.isEmpty)
    }
}

extension AgentUpdateProgressTests {
    private var brewEvent: VPProviderSetupUpdate {
        var state = flow
        state.command = "brew upgrade --cask claude-code"
        state.startedAtMs = 1_760_000_000_000
        return .with { $0.flow = state }
    }

    @Test func minimumOrUnattributedRecommendationIsNotACheck() {
        var provider = VPProviderInstance.with {
            $0.state = .versionTooLow
            $0.version = "0.174.0"
            $0.error.args["minimum"] = "0.175.0"
        }
        #expect(AgentSetupProgress(provider: provider).checkedVersion.isEmpty)
        for hint in ["0.175.0", "0.179.0"] {
            provider.availableVersion = hint
            #expect(provider.checkedUpdateVersion.isEmpty)
            #expect(AgentSetupProgress(provider: provider).target.isEmpty)
        }
        provider.availableVersionChecked = true
        provider.availableVersion = "0.175.0"
        #expect(provider.checkedUpdateVersion == "0.175.0")
        #expect(AgentSetupProgress(provider: provider).reportedVersion == nil)
    }

    @Test func silentAutoUpdateUsesHostClock() {
        var event = brewEvent
        var progress = AgentSetupProgress()
        var screen = TerminalScreen()
        event.output = Data("==> Auto-updating Homebrew...\r\n".utf8)
        progress.receive(event, screen: &screen)
        event.output = Data()
        progress.receive(event, screen: &screen)
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        #expect(AgentSetupProgress.elapsed(for: event.flow, at: start.addingTimeInterval(1800)) == .seconds(1800))
        #expect(AgentSetupProgress.elapsed(for: event.flow, at: start.addingTimeInterval(-3)) == .zero)
        #expect(progress.stage(for: event.flow) == .homebrew)
        #expect(progress.transfer == nil)
        #expect(progress.target.isEmpty)
        event.flow.startedAtMs = 0
        #expect(AgentSetupProgress.elapsed(for: event.flow, at: start) == nil)
    }

    @Test func caskRedrawAndTruncatedBackgroundReplay() throws {
        var event = brewEvent
        var screen = TerminalScreen()
        var progress = AgentSetupProgress(provider: .with {
            $0.version = "2.1.332"; $0.availableVersion = "2.1.340"; $0.availableVersionChecked = true
        })
        let header = "==> Updated Homebrew from 7.0.20 to 7.0.21\r\n==> Fetching downloads for: claude-code\r\n"
        let frame = "\u{1B}[?2026h\r⠖ Cask claude-code (2.1.345) ###    Downloading 130.0MB/317.7MB\u{1B}[K\u{1B}[0G\u{1B}[?2026l"
        let stream = Data((header + frame).utf8)
        for byte in stream {
            event.output = Data([byte])
            progress.receive(event, screen: &screen)
        }
        #expect(progress.checkedVersion == "2.1.340")
        #expect(progress.reportedVersion == "2.1.345")
        #expect(progress.stage(for: event.flow) == .downloading)
        let transfer = try #require(progress.transfer)
        #expect(transfer.received == "130.0 MB")
        #expect(transfer.total == "317.7 MB")
        #expect(abs(transfer.fraction - 130.0 / 317.7) < 0.000001)
        event.output = Data("\r⠖ Cask claude-code (2.1.345) ###    Downloading 15".utf8)
        progress.receive(event, screen: &screen)
        #expect(progress.transfer == transfer)
        var restored = AgentSetupProgress()
        event.reset = true
        event.output = Data(("7MB\u{1B}[K" + frame).utf8)
        restored.receive(event, screen: &screen)
        #expect(restored.reportedVersion == progress.reportedVersion)
        #expect(restored.transfer == transfer)
        #expect(restored.checkedVersion.isEmpty)
        #expect(AgentSetupProgress.elapsed(for: event.flow, at: Date(timeIntervalSince1970: 1_760_000_123)) == .seconds(123))
    }

    @Test func commandScopeAndInvalidSizes() {
        var progress = AgentSetupProgress()
        let command = brewEvent.flow.command
        progress.observe(["Warning: claude-code 2.1.999", "==> Downloading https://example.org/7.2.1",
                          "Cask claude-code-beta (5.4.3) Downloading 10MB/20MB",
                          "Bottle claude-code (6.6.6) Downloading 10MB/20MB"], command: command)
        #expect(progress.reportedVersion == nil)
        #expect(progress.transfer == nil)
        for size in ["12MB/0B", "999MB/317MB", "60%", "10MB/?", "-1MB/10MB"] {
            progress.observe(["Cask claude-code (2.1.345) Downloading \(size)"], command: command)
            #expect(progress.transfer == nil)
        }
        progress.observe(["Bottle opencode (1.2.3) Downloading 500KB/1MB"], command: "brew upgrade opencode")
        #expect(progress.transfer?.fraction == 0.5)
    }

    @Test func warningsAndBrewBannersDoNotDecideExitStatus() {
        var event = brewEvent
        var progress = AgentSetupProgress()
        var screen = TerminalScreen()
        event.reset = true
        event.output = Data("""
        ✔︎ Cask claude-code (2.1.345)   Downloaded  317.7MB/317.7MB
        ==> Upgrading claude-code
        ==> Purging files for version 2.1.332 of Cask claude-code
        🍺  claude-code was successfully upgraded!
        Warning: cleanup failed
        """.utf8)
        progress.receive(event, screen: &screen)
        #expect(progress.reportedVersion == "2.1.345")
        #expect(progress.transfer == nil)
        #expect(progress.stage(for: event.flow) == .installing)
        event.flow.phase = .verifying
        #expect(progress.stage(for: event.flow) == .verifying)
        event.flow.phase = .succeeded
        #expect(progress.stage(for: event.flow) == .succeeded)
        #expect(AgentSetupProgress.elapsed(for: event.flow, at: .now) == nil)
        event.flow.phase = .failed
        event.flow.error.code = VPErrorCode.setupStepFailed
        event.flow.error.args["code"] = "1"
        #expect(progress.stage(for: event.flow) == .failed)
    }
}

extension AgentUpdateProgressTests {
    @Test func installAndAuthorizationAreSeparate() {
        var event = brewEvent
        event.flow.action = .install
        event.flow.stepAction = .install
        event.flow.command = "brew install --cask zcode"
        event.flow.steps = 2
        event.reset = true
        event.output = Data("⠖ Cask zcode (4.2.1) ### Downloading 1MB/2MB".utf8)
        var progress = AgentSetupProgress()
        var screen = TerminalScreen()
        progress.receive(event, screen: &screen)
        #expect(progress.stage(for: event.flow) == .downloading)
        #expect(progress.transfer?.fraction == 0.5)
        #expect(progress.reportedVersion == "4.2.1")
        #expect(AgentSetupProgress.elapsed(for: event.flow, at: Date(timeIntervalSince1970: 1_760_000_072)) == .seconds(72))
        event.flow.stepAction = .login
        event.flow.step = 2
        event.flow.command = "zcode login zai"
        event.output = Data("\r\nDownloading profile 9.9.9".utf8)
        progress.receive(event, screen: &screen)
        #expect(screen.text.isEmpty)
        #expect(progress.stage(for: event.flow) == .authorizing)
        #expect(progress.reportedVersion == "4.2.1")
        event.flow.promptID = "test"
        event.flow.interaction = .confirm
        #expect(progress.stage(for: event.flow) == .input)
        event.flow.phase = .cancelled
        #expect(progress.stage(for: event.flow) == .cancelled)
    }

    @Test func noVersionInferredFromInstallerOrNpmDiagnostics() {
        var state = flow
        state.action = .install
        var progress = AgentSetupProgress()
        progress.observe(["Installing Pi", "Warning: npm 11.0.0", "Successfully installed 1.7.5"], command: "curl -fsSL https://pi.dev/install.sh | sh")
        #expect(progress.reportedVersion == nil)
        #expect(progress.stage(for: state) == .installing)
        state.action = .update
        progress.observe(["npm http fetch GET 200 https://registry.npmjs.org/@openai%2fcodex 307ms"], command: "/local/bin/npm install -g @openai/codex@latest")
        #expect(progress.stage(for: state) == .checking)
        #expect(progress.transfer == nil && progress.reportedVersion == nil)
    }
}

extension AgentUpdateProgressTests {
    @Test func cursorTrafficAndEmptyPromptsNeverRequestInput() {
        var progress = AgentSetupProgress()
        var screen = TerminalScreen()
        var event = brewEvent
        event.flow.command = "devin update"
        for chunk in ["", "\u{1b}[?25l", "\r\u{1b}[2K", "\u{1b}[?25h", "  "] {
            event.output = Data(chunk.utf8)
            for kind in [VPSetupInteraction.none, .terminal, .line, .confirm] {
                event.flow.interaction = kind
                event.flow.promptID = "stale"
                progress.receive(event, screen: &screen)
                #expect(progress.stage(for: event.flow) == .running)
            }
        }
        event.flow.promptID = ""
        event.output = Data("Overwrite settings? [Y/n]".utf8)
        progress.receive(event, screen: &screen)
        #expect(progress.stage(for: event.flow) == .running)
        event.flow.promptID = "real"
        #expect(progress.stage(for: event.flow) == .input)
        event.reset = true
        event.output = Data()
        progress.receive(event, screen: &screen)
        #expect(progress.stage(for: event.flow) == .running)
    }

    @Test func devinFramesReplayWithoutGuessing() {
        var event = brewEvent
        event.flow.command = "devin update"
        let first = "50.1MB/83.7MB - Downloading v3000.17.20 (19s)"
        let second = "\r\u{1b}[2K55.8MB/83.7MB - Downloading v3000.17.20 (21s)"
        var screen = TerminalScreen()
        var progress = AgentSetupProgress()
        for chunk in [first, second] {
            for byte in chunk.utf8 {
                event.output = Data([byte])
                progress.receive(event, screen: &screen)
            }
            #expect(progress.stage(for: event.flow) == .downloading)
            #expect(progress.transfer?.received == (chunk == first ? "50.1 MB" : "55.8 MB"))
            #expect(progress.transfer?.total == "83.7 MB")
            #expect(progress.reportedVersion == "3000.17.20")
        }
        var replay = AgentSetupProgress()
        event.reset = true
        event.output = Data((first + second + "\r56.").utf8)
        replay.receive(event, screen: &screen)
        #expect(replay.transfer == progress.transfer)
        #expect(replay.reportedVersion == progress.reportedVersion)
        replay.observe(["Updated to version 3000.17.20"], command: event.flow.command)
        #expect(replay.stage(for: event.flow) == .running)
        #expect(replay.transfer == nil)
        var invalid = AgentSetupProgress()
        invalid.observe([first], command: "other update")
        invalid.observe(["Warning: " + first, "91MB/83MB - Downloading v3.4.5 (5s)"], command: event.flow.command)
        #expect(invalid.reportedVersion == nil && invalid.transfer == nil)
    }

    @Test func kiroAndOpenCodePercentages() {
        for install in [false, true] {
            var event = brewEvent
            event.flow.action = install ? .install : .update
            event.flow.command = install ? "curl -fsSL https://opencode.ai/install | bash" : "kiro-cli update"
            let header = install ? "Installing opencode version: 1.19.6" : "Update available: 3.9.0 → 3.10.3"
            var screen = TerminalScreen()
            var progress = AgentSetupProgress()
            var transcript = ""
            for n in [0, 1, 2, 14, 75, 76, 100] {
                let bar = String(repeating: "■", count: n / 2) + String(repeating: "･", count: 50 - n / 2)
                let chunk = (n == 0 ? header + "\r\n" : "") + "\r\u{1B}[33m" + (install ? bar : "Downloading:") + " \(n)%\u{1B}[0m"
                transcript += chunk
                for byte in chunk.utf8 {
                    event.output = Data([byte])
                    progress.receive(event, screen: &screen)
                }
                #expect(progress.reportedVersion == (install ? "1.19.6" : "3.10.3"))
                #expect(progress.downloadPercent == n)
                #expect(progress.stage(for: event.flow) == .downloading)
                var restored = AgentSetupProgress()
                var copy = event
                copy.output = Data(transcript.utf8)
                copy.reset = true
                restored.receive(copy, screen: &screen)
                #expect(restored.downloadPercent == n && restored.reportedVersion == progress.reportedVersion)
            }
            var invalid = AgentSetupProgress()
            invalid.observe(["Warning: " + header, "100%", "Downloading: 101%", "CPU 13%"], command: event.flow.command)
            #expect(invalid.downloadPercent == nil && invalid.reportedVersion == nil)
            invalid.observe([header, "Downloading: 50%"], command: "other")
            #expect(invalid.downloadPercent == nil && invalid.reportedVersion == nil)
        }
    }
}

extension AgentUpdateProgressTests {
    @Test func kimiReportedPercentAndBytesAreIndependent() {
        var event = brewEvent
        event.flow.command = "kimi upgrade --yes"
        var progress = AgentSetupProgress()
        var screen = TerminalScreen()
        event.output = Data("Current 0.37.2\r\nTarget 2.10.0\r\nSource native\r\n".utf8)
        progress.receive(event, screen: &screen)
        #expect(progress.reportedVersion == "2.10.0")
        for (percent, amount) in [(2, 4), (76, 141), (100, 184)] {
            event.output = Data("\rDownloading Kimi Code 2.10.0 (darwin-arm64)… \(percent)% (\(amount)/184 MB)".utf8)
            progress.receive(event, screen: &screen)
            #expect(progress.stage(for: event.flow) == .downloading)
            #expect(progress.transfer?.received == "\(amount) MB")
            #expect(progress.transfer?.total == "184 MB")
            #expect(progress.downloadPercent == percent)
        }
        event.output = Data("\r\nUpdated @moonshot-ai/kimi-code to 2.10.0\r\n".utf8)
        progress.receive(event, screen: &screen)
        #expect(progress.stage(for: event.flow) != .succeeded)
        event.flow.phase = .verifying
        #expect(progress.stage(for: event.flow) == .verifying)
    }

    @Test func earlyBinaryDiscoveryIsNotCompletion() {
        let discovered = VPProviderInstance.with {
            $0.driver = "opencode"; $0.state = .ready; $0.version = "1.19.6"; $0.executablePath = "/test/opencode"
        }
        let pending = discovered.presentingInstallation(true)
        #expect(pending.state == .installing && pending.version.isEmpty)
        #expect(!AgentEngineGroup(driver: "opencode", accounts: [pending]).isInstalled)
        #expect(discovered.presentingInstallation(false) == discovered)
        var event = flow
        event.action = .install
        event.phase = .cancelled
        #expect(AgentSetupProgress().stage(for: event) == .cancelled)
    }
}

extension AgentUpdateProgressTests {
    private var codexEvent: VPProviderSetupUpdate {
        var event = brewEvent
        event.flow.driver = "codex"
        event.flow.instanceID = "codex"
        event.flow.stepAction = .update
        event.flow.command = "brew upgrade --cask codex"
        return event
    }

    @Test func codexStartsBeforeAnyCommandOutput() {
        var event = codexEvent
        event.reset = true
        event.flow.step = 0
        event.flow.command = ""
        event.flow.acceptsInput = false
        var screen = TerminalScreen()
        var progress = AgentSetupProgress(provider: .with {
            $0.version = "0.174.0"
            $0.availableVersion = "0.175.0"
            $0.error.args["minimum"] = "0.175.0"
        })
        progress.receive(event, screen: &screen)
        #expect(progress.stage(for: event.flow) == .starting)
        #expect(progress.current == "0.174.0" && progress.target.isEmpty)
        event = codexEvent
        progress.receive(event, screen: &screen)
        #expect(screen.text.isEmpty)
        #expect(progress.stage(for: event.flow) == .running)
        #expect(progress.transfer == nil && progress.reportedVersion == nil)
    }

    @Test func codexCaskDownloadReplayAndInstallUntilHostVerification() throws {
        var event = codexEvent
        var screen = TerminalScreen()
        var progress = AgentSetupProgress(provider: .with { $0.version = "0.174.0" })
        let prefix = "==> Auto-updating Homebrew...\r\n==> Fetching downloads for: codex\r\n"
        let redraw = "\r\u{1B}[2K⠖ Cask codex (0.177.4) "
        let bytes = prefix + redraw + "## Downloading 42.7MB/170.8MB"
            + redraw + "#### Downloading 85.4 MB/170.8 MB\u{1B}[K\u{1B}[0G"
        for byte in bytes.utf8 {
            event.output = Data([byte])
            progress.receive(event, screen: &screen)
        }
        let transfer = try #require(progress.transfer)
        #expect(transfer.received == "85.4 MB" && transfer.total == "170.8 MB")
        #expect(transfer.fraction == 0.5)
        #expect(progress.current == "0.174.0" && progress.checkedVersion.isEmpty)
        #expect(progress.reportedVersion == "0.177.4")
        #expect(progress.stage(for: event.flow) == .downloading)

        // A new subscription replays the PTY, without the confirmation sheet's metadata.
        var resumed = AgentSetupProgress()
        var restoredScreen = TerminalScreen()
        event.reset = true
        event.output = Data(bytes.utf8)
        resumed.receive(event, screen: &restoredScreen)
        #expect(resumed.transfer == transfer && resumed.reportedVersion == progress.reportedVersion)
        #expect(resumed.stage(for: event.flow) == .downloading)
        event.reset = false
        for status in ["Verifying", "Extracting", "Downloaded"] {
            event.output = Data((redraw + status + " 170.8MB/170.8MB").utf8)
            resumed.receive(event, screen: &restoredScreen)
            #expect(resumed.reportedVersion == "0.177.4")
            #expect(resumed.stage(for: event.flow) != .verifying)
            #expect(resumed.stage(for: event.flow) != .succeeded)
        }
        #expect(resumed.transfer == nil)
        for line in ["==> Upgrading codex", "==> Unlinking Binary 'codex'",
                     "==> Linking Binary 'codex'", "🍺  codex was successfully upgraded!"] {
            event.output = Data(("\r\n" + line + "\r\n").utf8)
            resumed.receive(event, screen: &restoredScreen)
            #expect(resumed.stage(for: event.flow) == .installing)
            #expect(resumed.transfer == nil && resumed.reportedVersion == "0.177.4")
        }
        event.output = Data()
        event.flow.phase = .verifying
        resumed.receive(event, screen: &restoredScreen)
        #expect(resumed.stage(for: event.flow) == .verifying)
        event.flow.phase = .succeeded
        #expect(resumed.stage(for: event.flow) == .succeeded)
        event.flow.phase = .failed
        #expect(resumed.stage(for: event.flow) == .failed)
    }
}
