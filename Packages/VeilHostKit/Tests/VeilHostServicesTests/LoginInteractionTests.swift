import Foundation
import Testing
import VeilProtocol
@testable import VeilHostServices

struct LoginInteractionTests {
    @Test(arguments: ["claude", "antigravity", "pi", "opencode", "zcode"])
    func splitPromptAndEcho(_ driver: String) {
        var parser = LoginInteraction()
        let domain = ["claude":"claude.ai", "antigravity":"accounts.google.com", "zcode":"z.ai"][driver] ?? "github.com"
        for part in ["Open https://\(domain)/auth?state=fixture\r\n", "Paste authori", "zation code: "] {
            parser.feed(Data(part.utf8), driver: driver, acceptsInput: true)
        }
        #expect(parser.challenge.kind == .secret)
        #expect(parser.challenge.authorizationURL.hasPrefix("https://\(domain)/"))
        parser.answered(Data("synthetic\r".utf8))
        parser.feed(Data("https://example.org/callback?code=fake\r\nDevice code: TEST-0000\n".utf8), driver: driver, acceptsInput: true)
        #expect(parser.challenge.authorizationURL.isEmpty && parser.challenge.deviceCode.isEmpty)
    }

    @Test(arguments: ["codex", "grok", "kiro", "kimi", "zcode", "pi", "opencode"])
    func browserDoesNotMeanVerified(_ driver: String) {
        var parser = LoginInteraction()
        let domain = ["codex":"auth.openai.com", "grok":"accounts.x.ai", "kiro":"view.awsapps.com", "kimi":"www.kimi.ai", "zcode":"bigmodel.cn"][driver] ?? "github.com"
        parser.feed(Data("Open https://\(domain)/devi".utf8), driver: driver, acceptsInput: driver != "kimi")
        #expect(parser.challenge.authorizationURL.isEmpty)
        parser.feed(Data("ce\r\nDevice code: TEST-0000\r\n".utf8), driver: driver, acceptsInput: driver != "kimi")
        #expect(parser.challenge.deviceCode == "TEST-0000")
        #expect(parser.challenge.kind == .browser)
        #expect(parser.challenge.authorizationURL == "https://\(domain)/device")
    }

    // Reproduce the synchronized frames and row order observed in the
    // offline 3000.17.20 menu. Upwards redraws paint the selected row FIRST.
    private func frame(_ rows: String) -> Data {
        Data(("\u{1b}[?2026h" + rows + "\u{1b}[?25l\u{1b}[?2026l").utf8)
    }

    private var initial: Data {
        frame("How would you like to log in?\r\n\u{1b}[1m❭\u{1b}[0m 1 Log in with browser\r\n   2 Paste a token manually\r\n   3 Log in with Windsurf for Enterprise\r\n↑↓ select · ↵ confirm · esc cancel")
    }

    @Test(arguments: [1, 7, 512])
    func devinRepaintBothDirections(_ chunk: Int) {
        var decoder = LoginInteraction()
        let options = ["Log in with browser", "Paste a token manually", "Log in with Windsurf for Enterprise"]
        func feed(_ bytes: Data) {
            for start in stride(from: 0, to: bytes.count, by: chunk) {
                decoder.feed(bytes[start..<min(bytes.count, start + chunk)], driver: "devin", acceptsInput: true)
            }
        }
        feed(initial)
        #expect(decoder.challenge.choices == options)
        #expect(decoder.challenge.selection == options[0])
        var old = 0
        for next in [1, 2, 1, 0, 2, 0] {
            decoder.answered(Data((next == (old + 1) % 3 ? "\u{1b}[B" : "\u{1b}[A").utf8))
            #expect(decoder.challenge.selection.isEmpty)
            let rows = [old, next].sorted().map { i in
                "\r\u{1b}[1C" + (i == next ? "❭ " : "  ") + "\(i + 1) \(options[i])\u{1b}[K"
            }.joined(separator: "\u{1b}[1B")
            feed(frame("\r\u{1b}[9A" + rows) + frame(""))
            #expect(decoder.challenge.choices == options)
            #expect(decoder.challenge.selection == options[next])
            #expect(decoder.challenge.kind == .choice)
            old = next
        }
        decoder.answered(Data("\r".utf8))
        #expect(decoder.challenge.kind == .submitted)
        #expect(decoder.challenge.choices.isEmpty)
    }

    @Test func unknownOrIncompleteMenuDoesNotClaimSelection() {
        var decoder = LoginInteraction()
        decoder.feed(initial, driver: "devin", acceptsInput: true)
        decoder.feed(frame("❭ 1 Log in with browser\r❭ 2 Paste a token manually"), driver: "devin", acceptsInput: true)
        #expect(decoder.challenge.selection.isEmpty)
        decoder.feed(frame("How would you like to log in?\r\n❭ 1 SYNTHETIC_SECRET\n"), driver: "devin", acceptsInput: true)
        #expect(decoder.challenge.selection.isEmpty && decoder.challenge.choices.isEmpty)
        #expect(!String(describing: decoder.challenge).contains("SYNTHETIC_SECRET"))
        decoder.feed(initial, driver: "devin", acceptsInput: true)
        decoder.feed(Data("\u{1b}[?2026h❭ 2".utf8), driver: "devin", acceptsInput: true)
        #expect(decoder.challenge.selection.isEmpty)
    }

    @Test func enterpriseAndTokenInputAreNotOrdinaryTerminalOutput() {
        for (prompt, label) in [("What domain do you use Devin on?", "domain"), ("Paste your token:", "token")] {
            var decoder = LoginInteraction()
            decoder.feed(Data(prompt.utf8), driver: "devin", acceptsInput: true)
            #expect(decoder.challenge.kind == .secret && decoder.challenge.selection == label)
            decoder.answered(Data("SYNTHETIC_ONLY\r".utf8))
            decoder.feed(Data("SYNTHETIC_ONLY\n".utf8), driver: "devin", acceptsInput: true)
            #expect(!String(describing: decoder.challenge).contains("SYNTHETIC_ONLY"))
        }
    }

    @Test func noInputForKimi() {
        var kimi = LoginInteraction()
        kimi.feed(Data("Choose a region:\nPaste code:".utf8), driver: "kimi", acceptsInput: false)
        #expect(kimi.challenge.kind == .preparing)
    }

    @Test func rejectsControlInjection() {
        for data in ["a\rb\r", "x\n\r", "\u{1b}[2J\r", String(repeating: "a", count: 8192) + "\r"] {
            #expect(!SetupFlows.validLoginInput(Data(data.utf8), kind: .secret))
        }
    }
}
