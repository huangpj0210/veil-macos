import Testing
@testable import veil

@Suite struct TaskOptionTests {
    @Test(arguments: ["--workspace", "--mode"])
    func rejectsUnknownValues(option: String) {
        #expect(throws: (any Error).self) {
            _ = try TaskCommand.Create.parse([option, "typo", "Export orders"])
        }
    }

    @Test(arguments: [
        ["--model", "demo"],
        ["--agent", " ", "--model", "demo"],
        ["--agent", "replay", "--member", "member-1"]
    ])
    func rejectsIgnoredAssigneeOptions(options: [String]) {
        #expect(throws: (any Error).self) {
            _ = try TaskCommand.Create.parse(options + ["Export orders"])
        }
    }

    @Test func explicitModelWithAgent() throws {
        let command = try TaskCommand.Create.parse(["--agent", "replay", "--model", "demo", "Export orders"])
        #expect(command.model == "demo")
    }

    @Test func keepsLegacySpellings() throws {
        let command = try TaskCommand.Create.parse(["--workspace", "MAIN", "--mode", "auto_accept_edits", "Export orders"])
        #expect(command.workspace == .main)
        #expect(command.mode == .autoAcceptEdits)
    }
}
