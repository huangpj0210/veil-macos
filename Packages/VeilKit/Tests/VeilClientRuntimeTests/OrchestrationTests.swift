import Foundation
import Testing
@testable import VeilClientRuntime
import VeilProtocol

@Suite struct OrchestrationClientTests {
    @Test func fileCommentsUseUTF16LocationsAndLogicalLines() {
        let text = "🚀\r\n第一行\r\ntext\nend"
        let snippet = FileCommentSelection(text: text, range: (text as NSString).range(of: "一行\r\nte"))
        #expect(snippet?.number == 2)
        #expect(snippet?.snippet == "第一行\r\ntext")
        #expect(FileCommentSelection(text: text, range: NSRange(location: 4, length: 0))?.number == 2)
        #expect(FileCommentSelection(text: text, range: NSRange(location: NSNotFound, length: 1)) == nil)
    }

    @Test func recommendationOnlyUsesReadyCapabilitiesAndNoImplicitFallback() throws {
        let agent = VPProviderInstance.with {
            $0.id = "agent"
            $0.state = .ready
            $0.capabilities.mcp = .http
            $0.capabilities.permissionModes = [.supervised, .autoAcceptEdits]
            $0.models = [.with {
                $0.id = "model-a"
                $0.isDefault = true
                $0.efforts = ["low", "medium", "high"]
            }]
        }
        var reader = agent
        reader.id = "reader"
        reader.capabilities.supervisedReadOnly = true
        reader.capabilities.mcp = .none
        var unavailable = agent
        unavailable.id = "unavailable"
        unavailable.state = .notLoggedIn
        #expect(OrchestrationRecommendations.profile(.balanced, name: "x", providers: [unavailable, reader], roleNames: [:]) == nil)
        let profile = try #require(OrchestrationRecommendations.profile(.saving, name: "x",
                                         providers: [reader, unavailable, agent], roleNames: [:]))
        #expect(profile.primary.instanceID == agent.id)
        #expect(profile.primary.options["effort"] == "low")
        #expect(profile.roles.count == 7)
        #expect(profile.roles.allSatisfy { $0.fallbacks.isEmpty })
        #expect(profile.roles.first { $0.id == "explore" }?.selection.instanceID == reader.id)
        #expect(profile.roles.first { $0.id == "code" }?.workspace == .worktree)
        #expect(profile.roles.first { $0.id == "utility" }?.workspace == .toolFree)
        var value = profile
        value.roles[1].instructions = "extra"
        let state = VPOrchestratorState.with { $0.effective = profile }
        let changed = OrchestrationOverrides.changes(from: state, to: value)
        #expect(!changed.hasPrimary)
        #expect(!changed.hasMaxFanout)
        #expect(changed.roles == [value.roles[1]])
    }

    @MainActor @Test func draftRestoresOnlyOneRouteAndFreezesRetry() throws {
        let draft = ThreadDraftModel()
        draft.roleID = "plan"
        draft.text = "test"
        let wire = try #require(draft.contents.persisted)
        #expect(!wire.hasRoute)
        draft.clear()
        draft.contents = ComposerContents(wire)
        #expect(draft.roleID == "plan")
        #expect(draft.beginSend(threadID: "thread", delivery: .steer) == nil)
        draft.route = .with { $0.instanceID = "invalid" }
        #expect(draft.beginSend(threadID: "thread", delivery: .queue) == nil)
        draft.route = nil
        let pending = try #require(draft.beginSend(threadID: "thread", delivery: .queue))
        #expect(pending.request.roleID == "plan")
        #expect(!pending.request.hasRoute)
        #expect(draft.contents.isEmpty)
        draft.roleID = "code"
        #expect(pending.request.roleID == "plan")
    }
}
