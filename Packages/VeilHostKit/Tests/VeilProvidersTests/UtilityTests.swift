import Foundation
import Testing
import VeilEngine
import VeilSystem
@testable import VeilProviders

@Suite struct UtilityTests {
    @Test func utilityIsNonInteractiveAndContentStaysOutOfArguments() async throws {
        let selection = ModelSelection(instance: .make(), model: "test", options: ["effort": "low"])
        let args = ClaudeDriver.utilityArguments(selection)
        let tools = try #require(args.firstIndex(of: "--tools"))
        #expect(args[tools + 1] == "")
        #expect(args.contains("--strict-mcp-config"))
        #expect(args.contains("--no-session-persistence"))
        #expect(args.contains("--disable-slash-commands"))
        let test = try await CommandRunner.run("/bin/cat", [], environment: [:], standardInput: Data("上下文\n".utf8))
        #expect(test.succeeded && test.stdout == "上下文\n")
    }

    @Test func nativeCompactWindowOnlyChangesWhenConfigured() {
        let instance = InstanceID.make()
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: instance, workspacePath: "/tmp",
                                     selection: .init(instance: instance), runtimeMode: .supervised, environment: [:])
        #expect(ClaudeDriver.sessionEnvironment(request).isEmpty)
        request.compactWindow = 200_000
        #expect(ClaudeDriver.sessionEnvironment(request)["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] == "200000")
        #expect(request.environment.isEmpty)
    }
}
