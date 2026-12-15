import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite struct ThreadToolsTests {
    @Test func generatedTextMustBeBoundedAndWellFormed() {
        #expect(ThreadSummaryText.parse("one line") == nil)
        #expect(ThreadSummaryText.parse("Title\nSummary\nOther") == nil)
        #expect(ThreadSummaryText.parse("Title\nSummary")?.0 == "Title")
        #expect(ThreadSummaryText.clean(" a   b\nc ", limit: 5) == "a b c")
    }

    @Test func searchAndSideChatKeepTheOriginalConversationIntact() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let script = ReplayScript(turns: [[
            .reasoning(id: "r", text: "NOT-INDEXED"),
            .message(id: "m", text: "The answer is 42. 这是验收结果。「a\"b」")
        ]])
        let host = try await fixture.start(script: script)
        let client = try await fixture.client()
        let list: VPProviderListResponse = try await client.call(.providerList)
        let lead = try #require(list.providers.first { $0.driver == "replay" })
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
            $0.name = "Project name"
        })
        let parent: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.selection.instanceID = lead.id
            $0.title = "Question"
            $0.initialMessage.text = "Find a short solution"
        })
        let id = try #require(ThreadID(validating: parent.threadID))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(8))
        while clock.now < deadline {
            if try host.context.store.turns(in: id).first?.status.isTerminal == true { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let turn = try #require(TurnID(validating: parent.turnID))
        let text = try host.context.store.summaryInput(turn)
        #expect(text.prompt == "Find a short solution")
        #expect(text.reply.contains("42") && !text.reply.contains("NOT-INDEXED"))
        try host.context.store.indexPullRequest(thread: id, label: "#305 Fix auth")
        for term in ["Question", "Project name", "#305", "验收", "验收结果", "ANSWER is 42", "a\"b", "short solution"] {
            let matches: VPThreadSearchResponse = try await client.call(.threadSearch, VPThreadSearchRequest.with { $0.query = term })
            #expect(matches.matches.map(\.thread.id) == [parent.threadID], "Missing \(term)")
        }
        for term in ["NOT-INDEXED", "\" OR text:*"] {
            let response: VPThreadSearchResponse = try await client.call(.threadSearch, VPThreadSearchRequest.with { $0.query = term })
            #expect(response.matches.isEmpty)
        }
        let side: VPThreadCreateResponse = try await client.call(.threadSideChat, VPSideChatRequest.with {
            $0.threadID = parent.threadID
            $0.question = "Why?"
        })
        let sideID = try #require(ThreadID(validating: side.threadID))
        let child = try #require(try host.context.store.thread(sideID))
        #expect(child.parentThreadID == id)
        #expect(child.workspaceMode == .scratch)
        #expect(child.runtimeMode == .supervised)
        #expect(child.delegation == nil)
        let (items, _) = try host.context.store.items(in: sideID, before: nil, limit: 20, maxTextBytes: 1000)
        #expect(items.first?.item.threadRefs == [id])
        #expect(try host.context.store.turns(in: id).count == 1)
        client.close()
        await host.shutdown()
    }
}
