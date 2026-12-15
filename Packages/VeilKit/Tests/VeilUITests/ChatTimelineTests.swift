import Observation
import os
import Testing
import VeilProtocol
@testable import VeilUI

/// MA-50/51. A team chat shows the conversation between the user and its
/// members; the bookkeeping of catching a member up stays out of it.
@Suite @MainActor struct ChatTimelineTests {
    private func item(_ id: String, _ kind: VPItemKind, ordinal: UInt64, turn: String = "t1", notice: String = "") -> VPItem {
        .with {
            $0.id = id
            $0.ordinal = ordinal
            $0.turnID = turn
            $0.kind = kind
            if !notice.isEmpty { $0.notice = .with { $0.code = notice } }
        }
    }

    @Test func aChatHidesTheCatchUpRowsAndKeepsTheConversation() {
        let items = [
            item("u1", .userMessage, ordinal: 1),
            item("sync1", .agentSwitch, ordinal: 2, notice: "context.sync"),
            item("m1", .assistantMessage, ordinal: 3),
            item("u2", .userMessage, ordinal: 4, turn: "t2"),
            item("sync2", .agentSwitch, ordinal: 5, turn: "t2", notice: "context.sync"),
            item("m2", .assistantMessage, ordinal: 6, turn: "t2"),
        ]
        // An ordinary thread shows the row ahead of the message it caught up on.
        #expect(TimelinePresentation(items).rows.map(\.id) == ["sync1", "u1", "m1", "sync2", "u2", "m2"])
        let chat = TimelinePresentation(items, chat: ChatTimelineRules())
        #expect(chat.rows.map(\.id) == ["u1", "m1", "u2", "m2"])
        #expect(!chat.sessionBoundaryTurnIDs.contains("t2"))
        #expect(chat.userMessages.map(\.id) == ["u1", "u2"])
    }

    @Test func afterStartFreshTheTimelineContinuesWhereTheMembersBeganAgain() {
        let items = [
            item("u1", .userMessage, ordinal: 1),
            item("m1", .assistantMessage, ordinal: 2),
            item("marker", .notice, ordinal: 3, notice: "chat.reset"),
            item("u2", .userMessage, ordinal: 4, turn: "t3"),
            item("m2", .assistantMessage, ordinal: 5, turn: "t3"),
        ]
        let chat = TimelinePresentation(items, chat: ChatTimelineRules(resetOrdinal: 3))
        #expect(chat.rows.map(\.id) == ["u2", "m2"])
        #expect(chat.userMessages.map(\.id) == ["u2"])
        // Without a reset nothing is cut.
        #expect(TimelinePresentation(items, chat: ChatTimelineRules()).rows.count == 5)
    }

    @Test func aChangeToSomethingTheChatLeavesOutDoesNotRebuildTheRows() {
        let items = [item("u1", .userMessage, ordinal: 1), item("sync", .agentSwitch, ordinal: 2, notice: "context.sync")]
        let chat = TimelinePresentation(items, chat: ChatTimelineRules())
        var current = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        current["sync"]?.status = .completed
        let delta = VPThreadDelta.with { $0.items = [current["sync"]!] }
        // In an ordinary thread the row is there, so the change forces the rows to be built again.
        #expect(TimelinePresentation(items).patchRows(delta, items: current) == nil)
        // In the chat it is nothing: the rows stay as they are.
        #expect(chat.patch(delta, items: current))
        #expect(chat.rows.map(\.id) == ["u1"])
    }

    @Test func eventDetectionIgnoresStreamingRepliesAndActivityButObservesUserChanges() {
        var user = item("u", .userMessage, ordinal: 1)
        user.text = "A scheduled prompt"
        var command = item("c", .command, ordinal: 2)
        command.status = .inProgress
        var reply = item("a", .assistantMessage, ordinal: 3)
        reply.status = .inProgress
        reply.text = "First"
        let notice = item("n", .notice, ordinal: 4, notice: "role.returned")
        let chat = TimelinePresentation([user, command, reply, notice], activeTurnID: "t1", chat: ChatTimelineRules())
        #expect(Set(chat.rows.compactMap(\.chatEventCandidate).map(\.id)) == ["u", "n"])

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            for row in chat.rows { _ = row.chatEventCandidate }
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        command.text = "more output"
        reply.text = "First streamed reply"
        let streamed = VPThreadDelta.with { $0.items = [command, reply] }
        #expect(chat.patch(streamed, items: ["c": command, "a": reply]))
        #expect(!invalidated.withLock { $0 })

        user.text = "An updated scheduled prompt"
        #expect(chat.patch(.with { $0.items = [user] }, items: ["u": user]))
        #expect(invalidated.withLock { $0 })
        if case let .user(updated)? = chat.rows.first(where: { $0.id == "u" })?.chatEventCandidate {
            #expect(updated.text == user.text)
        } else {
            Issue.record("Updated user message must remain available to the chat event renderer")
        }
    }

    @Test func reusedRowPublishesNewChatEventsAndUpdatedNotices() throws {
        let reply = item("same", .assistantMessage, ordinal: 1)
        var notice = item("same", .notice, ordinal: 1, notice: "role.returned")
        let original = TimelinePresentation([reply], chat: ChatTimelineRules())
        let row = try #require(original.rows.first)
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        func observeCandidate() {
            withObservationTracking {
                _ = row.chatEventCandidate
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
        }

        observeCandidate()
        let changed = TimelinePresentation([notice], reusing: original, chat: ChatTimelineRules())
        #expect(changed.rows.first === row)
        #expect(invalidations.withLock { $0 } == 1)

        observeCandidate()
        notice.notice.code = "rule.proposed"
        let updated = TimelinePresentation([notice], reusing: changed, chat: ChatTimelineRules())
        #expect(updated.rows.first === row)
        #expect(invalidations.withLock { $0 } == 2)
        #expect(row.chatEventCandidate == .notice(notice))
    }

    @Test func everyAvatarConfigurationFitsTheExistingMemberRecord() {
        #expect(MemberAvatarStyle.Form.allCases.count == 20)
        var ids = Set<String>()
        for form in MemberAvatarStyle.Form.allCases {
            for eyes in MemberAvatarStyle.Eyes.allCases {
                for animated in [true, false] {
                    let look = MemberAvatarStyle(form: form, eyes: eyes, animated: animated)
                    #expect(look.token.utf8.count <= 32)
                    #expect(ids.insert(look.token).inserted)
                    #expect(MemberAvatarStyle(token: look.token) == look)
                }
            }
        }
    }

    @Test func oldAndUnknownAvatarSymbolsRenderWithoutRewritingProfiles() {
        #expect(MemberAvatarStyle(token: "cat").form == .cat)
        #expect(MemberAvatarStyle(token: "hare").form == .bunny)
        #expect(MemberAvatarStyle(token: "bird").form == .drop)
        // An existing SF Symbol called "fish" must keep its old look.
        #expect(MemberAvatarStyle(token: "fish") == MemberAvatarStyle(form: .drop, eyes: .focus))
        #expect(MemberAvatarStyle(token: "v1.fish.round.1") == MemberAvatarStyle(form: .fish, eyes: .round))
        #expect(MemberAvatarStyle(token: "v1.cat.focus.0").animated == false)
        for bad in ["", "missing", "v1.cat..1", "v1.bean.round.2", "v2.bird.glance.1"] {
            #expect(MemberAvatarStyle(token: bad) == MemberAvatarStyle(form: .bean))
        }
    }
}
