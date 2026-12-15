import Foundation
import Testing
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
