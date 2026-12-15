import Foundation
import Testing
import VeilClientRuntime

struct SetupAuthorizationTests {
    @Test func noLaunchFromReplayOrAfterManualOpen() {
        let bytes = Data("https://auth.openai.com/oauth/authorize?state=test\r\n".utf8)
        var login = SetupAuthorization()
        #expect(login.receive(driver: "codex", bytes: bytes, snapshot: false) != nil)
        login.suppress()
        #expect(login.receive(driver: "codex", bytes: bytes, snapshot: false) == nil)
        var resumed = SetupAuthorization()
        #expect(resumed.receive(driver: "codex", bytes: bytes, snapshot: true) == nil)
        #expect(resumed.receive(driver: "codex", bytes: bytes, snapshot: false) == nil)
    }

    @Test func onlyCompleteOfficialLinks() {
        let link = "https://auth.openai.com/oauth/authorize?client_id=test&state=a%2Bb"
        #expect(SetupAuthorization.candidate(driver: "codex", output: link + "\n")?.absoluteString == link)
        #expect(SetupAuthorization.candidate(driver: "codex", output: link) == nil)
        #expect(SetupAuthorization.candidate(driver: "claude", output: link + "\n") == nil)
        for bad in ["https://auth.openai.com.evil.test/oauth/authorize", "https://user@auth.openai.com/oauth/authorize",
                    "https://auth.openai.com:88/oauth/authorize", "https://auth.openai.com/docs",
                    "http://auth.openai.com/oauth/authorize", "Opening your browser\n" + link] {
            #expect(SetupAuthorization.candidate(driver: "codex", output: bad + "\n") == nil)
        }
        #expect(SetupAuthorization.candidate(driver: "codex", output: "Failed to open browser\n" + link + "\n") != nil)
    }
}
