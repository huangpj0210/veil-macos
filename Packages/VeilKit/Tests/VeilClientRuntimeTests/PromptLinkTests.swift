import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct PromptLinkTests {
    @Test func parsesNewThreadAndOpenThreadDeepLinks() throws {
        let newURL = try #require(URL(string: "veil://new?project=veil-macos&driver=codex&model=gpt-5.6-luna&mode=auto_edits&worktree=true&prompt=Fix%20the%20bug"))
        let parsed = PromptLink.parse(newURL)
        #expect(parsed == .newThread(
            project: "veil-macos",
            prompt: "Fix the bug",
            driver: "codex",
            model: "gpt-5.6-luna",
            mode: .autoAcceptEdits,
            worktree: true
        ))

        let threadURL = try #require(URL(string: "veil://thread/thr_01abc"))
        #expect(PromptLink.parse(threadURL) == .openThread(threadID: "thr_01abc"))

        #expect(PromptLink.parse(URL(string: "https://veildawn.com/new")!) == nil)
        #expect(PromptLink.parse(URL(string: "veil://unknown/foo")!) == nil)
        #expect(PromptLink.parse(URL(string: "veil://thread/")!) == nil)
    }
}
