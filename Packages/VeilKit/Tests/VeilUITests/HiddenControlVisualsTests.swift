import Testing
@testable import VeilUI

@Test func bidiControlsBecomeVisible() {
    // Trojan-Source payload: looks like `x = 1` rendered, but the RLO reorders.
    let payload = "let x = \u{202E}1\u{202C} // comment"
    let visualized = HiddenControlVisuals.visualize(payload)
    #expect(visualized.contains("<RLO>"))
    #expect(visualized.contains("<PDF>"))
    #expect(!visualized.contains("\u{202E}"))
    #expect(!visualized.contains("\u{202C}"))
}

@Test func zeroWidthCharactersBecomeVisible() {
    #expect(HiddenControlVisuals.visualize("ab\u{200B}cd").contains("<ZWSP>"))
    #expect(HiddenControlVisuals.visualize("a\u{200E}b").contains("<LRM>"))
    #expect(HiddenControlVisuals.visualize("a\u{200F}b").contains("<RLM>"))
    #expect(HiddenControlVisuals.visualize("a\u{FEFF}b").contains("<BOM>"))
}

@Test func ordinaryTextPassesThroughUnchanged() {
    let plain = "func main() { print(\"héllo wörld → ✓\") }"
    #expect(HiddenControlVisuals.visualize(plain) == plain)
    #expect(HiddenControlVisuals.visualize("") == "")
    // CJK and RTL scripts without formatting controls must not be touched.
    let arabic = "طباعة(مرحبا)"
    #expect(HiddenControlVisuals.visualize(arabic) == arabic)
}

@Test func approvalCommandDisplayVisualizesHiddenControls() {
    // The approval card is the review boundary: a command carrying bidi/zero-width
    // characters must render them visibly rather than deceive the approver.
    let display = CommandPresentation.displayText("git push\u{200B} --force", workspaceRoot: nil)
    #expect(display.contains("<ZWSP>"))
    #expect(!display.contains("\u{200B}"))
    // Ordinary commands render unchanged.
    #expect(CommandPresentation.displayText("git status", workspaceRoot: nil) == "git status")
}
