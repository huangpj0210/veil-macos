import Testing
@testable import VeilUI

@MainActor
@Suite struct AgentLogoTests {
    @Test func everySupportedAgentHasAMark() {
        for driver in ["claude", "codex", "antigravity", "kiro", "grok", "zcode", "kimi", "pi", "opencode", "devin"] {
            #expect(AgentLogo.hasMark(driver), "missing asset agent.\(driver)")
        }
    }

    @Test func replayAndUnknownAgentsFallBackToRobotSymbol() {
        #expect(!AgentLogo.hasMark("replay"))
        #expect(!AgentLogo.hasMark("nonexistent"))
    }
}
